//! USB mass storage class driver (`docs/usb.md`): a memory stick or a disk
//! enclosure speaking the bulk-only transport with SCSI commands (class 8,
//! subclass 6, protocol 0x50), as `/dev/sdX/` through
//! `KernelApi::blk_register`. One request at a time per disk: a command
//! block (CBW) out, the data, a status block (CSW) in; a stall is cleared
//! with the host's `clear_halt`, and a transfer lost on the way resets the
//! transport (`reset_recovery`) before the retry. The disk goes away with its device
//! (`blk_unregister`), unless a filesystem is mounted from it: then it stays
//! in `/dev`, failing its I/O, until the mount is gone.
//!
//! Each disk is behind a `SleepLock`, held for a request (which waits in
//! the host for its transfers) and by the USB thread's `probe` and
//! `disconnect`: a disk pulled out while a request is on it has the host
//! fail the request first (`USB_EGONE`), so `disconnect` gets the lock as
//! soon as that returns.

#![no_std]
#![no_main]
#![deny(unsafe_op_in_unsafe_fn)]

use core::fmt::Write;
use core::sync::atomic::{AtomicPtr, Ordering};

use myos_abi::{
    ABI_VERSION, ApiCell, DiskInfo, KernelApi, ModuleBlkOps, SleepLock, StrRef, USB_EGONE, USB_EIO, USB_ESTALL,
    USB_ETIMEDOUT, USB_HOST_VERSION, USB_SERVICE, UsbDeviceInfo, UsbDriverOps, UsbHostOps, UsbInterfaceInfo, status_fail,
    status_ok, status_warn,
};

const MAX_DISKS: usize = 8;
const SECTOR: usize = 512;
const CLASS_MASS_STORAGE: u8 = 8;
const SUBCLASS_SCSI: u8 = 6;
const PROTOCOL_BULK_ONLY: u8 = 0x50;
/// Bulk transfers wait this long (a slow stick spinning up).
const TIMEOUT_MS: u32 = 10_000;

struct Disk {
    dev: u32,
    intf: u8,
    ep_in: u8,
    ep_out: u8,
    /// The `blk_register` id, negative while unregistered.
    blk: i32,
    capacity: u64,
    tag: u32,
    gone: bool,
}

static API: ApiCell = ApiCell::new();
/// The host's table, kept by `module_init`.
static HOST: AtomicPtr<UsbHostOps> = AtomicPtr::new(core::ptr::null_mut());
/// The disks, a lock per slot; a slot's index is the block device's
/// context. The USB thread alone fills and empties slots.
static DISKS: [SleepLock<Option<Disk>>; MAX_DISKS] = [const { SleepLock::new(&API, None) }; MAX_DISKS];

static DRIVER: UsbDriverOps = UsbDriverOps {
    name: StrRef { ptr: b"usb_storage".as_ptr(), len: 11 },
    probe,
    disconnect,
};

static OPS: ModuleBlkOps = ModuleBlkOps {
    read: blk_read,
    write: blk_write,
    capacity_sectors: blk_capacity,
};

fn api() -> &'static KernelApi {
    API.get()
}

fn host() -> &'static UsbHostOps {
    // SAFETY: the host's service table, which outlives this module.
    unsafe { HOST.load(Ordering::Acquire).as_ref() }.expect("usb_storage: host")
}

/// Run `f` on the disk in slot `i` with its lock held; `None` for an
/// empty slot.
fn with_disk<R>(i: usize, f: impl FnOnce(&mut Disk) -> R) -> Option<R> {
    DISKS.get(i)?.lock().as_mut().map(f)
}

fn sleep_ms(ms: u64) {
    let until = api().monotonic_ns() + ms * 1_000_000;
    api().task_sleep_until(until);
}

fn bulk(dev: u32, ep: u8, data: &mut [u8]) -> i32 {
    host().bulk(dev, ep, data, TIMEOUT_MS)
}

/// The data stage of a SCSI command.
enum Data<'a> {
    None,
    In(&'a mut [u8]),
    Out(&'a [u8]),
}

impl Data<'_> {
    fn len(&self) -> usize {
        match self {
            Data::None => 0,
            Data::In(b) => b.len(),
            Data::Out(b) => b.len(),
        }
    }

    /// The same buffer again, for a retry.
    fn reborrow(&mut self) -> Data<'_> {
        match self {
            Data::None => Data::None,
            Data::In(b) => Data::In(b),
            Data::Out(b) => Data::Out(b),
        }
    }
}

/// What [`transport`] returns for a command the disk took and failed
/// (REQUEST SENSE says why): no `USB_E*` error, the two are in step.
const FAILED: i32 = -1;

/// One SCSI command: the bytes moved, or negative (a failed command, a
/// transport error). After a transport error the disk may be anywhere in
/// the command (its data or its status still to be fetched, or lost), and
/// takes the next CBW only once it is reset: without that, one transfer
/// that timed out failed every command after it.
fn scsi(d: &mut Disk, cb: &[u8], data: Data<'_>) -> i32 {
    let r = transport(d, cb, data);
    if r < 0 && r != FAILED && r != USB_EGONE {
        reset_recovery(d, r);
    }
    r
}

/// The CBW, `data` and the CSW of one command: the bytes moved, [`FAILED`],
/// or the `USB_E*` error of the transport.
fn transport(d: &mut Disk, cb: &[u8], data: Data<'_>) -> i32 {
    let len = data.len();
    let to_host = matches!(data, Data::In(_));
    d.tag = d.tag.wrapping_add(1);
    let mut cbw = [0u8; 31];
    cbw[..4].copy_from_slice(b"USBC");
    cbw[4..8].copy_from_slice(&d.tag.to_le_bytes());
    cbw[8..12].copy_from_slice(&(len as u32).to_le_bytes());
    cbw[12] = if to_host { 0x80 } else { 0 };
    cbw[13] = 0; // LUN
    cbw[14] = cb.len() as u8;
    cbw[15..15 + cb.len()].copy_from_slice(cb);
    let r = bulk(d.dev, d.ep_out, &mut cbw);
    if r < 0 {
        return r;
    }
    let mut moved = 0usize;
    if len > 0 {
        let (ep, r) = match data {
            Data::None => (d.ep_out, 0),
            Data::In(buf) => (d.ep_in, bulk(d.dev, d.ep_in, buf)),
            Data::Out(buf) => (d.ep_out, host().bulk_out(d.dev, d.ep_out, buf, TIMEOUT_MS)),
        };
        if r == USB_ESTALL {
            let _ = host().clear_halt(d.dev, ep);
        } else if r < 0 {
            return r;
        } else {
            moved = r as usize;
        }
    }
    let mut csw = [0u8; 13];
    let mut r = bulk(d.dev, d.ep_in, &mut csw);
    if r == USB_ESTALL {
        let _ = host().clear_halt(d.dev, d.ep_in);
        r = bulk(d.dev, d.ep_in, &mut csw);
    }
    if r < 0 {
        return r;
    }
    // Not a status, or that of an earlier command (its tag): out of step.
    if r != 13 || &csw[..4] != b"USBS" || csw[4..8] != d.tag.to_le_bytes() {
        return USB_EIO;
    }
    match csw[12] {
        0 => moved as i32,
        1 => FAILED,
        _ => USB_EIO, // a phase error: the disk asks for the reset
    }
}

/// Bulk-only mass storage reset, then both endpoints cleared: the disk
/// waits for a CBW again. Said on the console with what it is for, since
/// the retry hides it from whoever reads or writes the disk.
fn reset_recovery(d: &Disk, error: i32) {
    status_warn(
        api(),
        match error {
            USB_ETIMEDOUT => "usb_storage: transfer timed out, disk reset",
            USB_ESTALL => "usb_storage: command refused, disk reset",
            _ => "usb_storage: transport error, disk reset",
        },
    );
    host().control(d.dev, 0x21, 0xFF, 0, u16::from(d.intf), &mut []);
    host().clear_halt(d.dev, d.ep_in);
    host().clear_halt(d.dev, d.ep_out);
}

fn request_sense(d: &mut Disk) {
    let mut sense = [0u8; 18];
    let cb = [0x03u8, 0, 0, 0, 18, 0];
    let _ = scsi(d, &cb, Data::In(&mut sense));
}

/// Wait for the unit (a stick needs a moment after power): true when ready.
fn unit_ready(d: &mut Disk) -> bool {
    for _ in 0..10 {
        let cb = [0u8; 6];
        if scsi(d, &cb, Data::None) >= 0 {
            return true;
        }
        request_sense(d);
        sleep_ms(200);
    }
    false
}

/// READ CAPACITY(10): the sector count, if the sector is 512 bytes.
fn read_capacity(d: &mut Disk) -> Option<u64> {
    let mut cap = [0u8; 8];
    let cb = [0x25u8, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    for _ in 0..3 {
        if scsi(d, &cb, Data::In(&mut cap)) == 8 {
            let last = u32::from_be_bytes([cap[0], cap[1], cap[2], cap[3]]);
            let block = u32::from_be_bytes([cap[4], cap[5], cap[6], cap[7]]);
            if block as usize != SECTOR {
                return None;
            }
            return Some(u64::from(last) + 1);
        }
        request_sense(d);
    }
    None
}

/// READ(10) (`Data::In`) / WRITE(10) (`Data::Out`) of `buf`, whole
/// sectors, at `lba`.
fn rw(d: &mut Disk, lba: u64, mut buf: Data<'_>) -> i32 {
    let len = buf.len();
    let write = matches!(buf, Data::Out(_));
    if lba > u64::from(u32::MAX) || len / SECTOR > 0xFFFF {
        return -1;
    }
    let sectors = (len / SECTOR) as u16;
    let lba = lba as u32;
    let mut cb = [0u8; 10];
    cb[0] = if write { 0x2A } else { 0x28 };
    cb[2..6].copy_from_slice(&lba.to_be_bytes());
    cb[7..9].copy_from_slice(&sectors.to_be_bytes());
    for attempt in 0..2 {
        let r = scsi(d, &cb, buf.reborrow());
        if r == len as i32 {
            return 0;
        }
        if d.gone {
            return -1;
        }
        if attempt == 0 {
            request_sense(d);
        }
    }
    -1
}

unsafe extern "C" fn blk_read(ctx: usize, lba: u64, buf: *mut u8, len: usize) -> i32 {
    if buf.is_null() || len % SECTOR != 0 {
        return -1;
    }
    // SAFETY: the kernel hands `len` bytes at `buf` for the call.
    let buf = unsafe { core::slice::from_raw_parts_mut(buf, len) };
    with_disk(ctx, |d| if d.gone { -1 } else { rw(d, lba, Data::In(buf)) }).unwrap_or(-1)
}

unsafe extern "C" fn blk_write(ctx: usize, lba: u64, buf: *const u8, len: usize) -> i32 {
    if buf.is_null() || len % SECTOR != 0 {
        return -1;
    }
    // SAFETY: the kernel hands `len` bytes at `buf` for the call.
    let buf = unsafe { core::slice::from_raw_parts(buf, len) };
    with_disk(ctx, |d| if d.gone { -1 } else { rw(d, lba, Data::Out(buf)) }).unwrap_or(-1)
}

unsafe extern "C" fn blk_capacity(ctx: usize) -> u64 {
    with_disk(ctx, |d| d.capacity).unwrap_or(0)
}

unsafe extern "C" fn probe(dev: *const UsbDeviceInfo, intf: *const UsbInterfaceInfo) -> i32 {
    let (dev, intf) = unsafe { (&*dev, &*intf) };
    if intf.class != CLASS_MASS_STORAGE || intf.subclass != SUBCLASS_SCSI || intf.protocol != PROTOCOL_BULK_ONLY {
        return -1;
    }
    let eps = &intf.endpoints[..usize::from(intf.n_endpoints)];
    let ep_in = eps.iter().find(|e| e.attributes & 3 == 2 && e.address & 0x80 != 0).map(|e| e.address);
    let ep_out = eps.iter().find(|e| e.attributes & 3 == 2 && e.address & 0x80 == 0).map(|e| e.address);
    let (Some(ep_in), Some(ep_out)) = (ep_in, ep_out) else {
        return -1;
    };
    // Free any slot still held by a disk unplugged while busy and since
    // released, so a fresh plug reuses it instead of running the table out.
    reclaim_gone();
    let Some((slot, mut free)) = DISKS.iter().enumerate().find_map(|(i, s)| {
        let s = s.lock();
        s.is_none().then_some((i, s))
    }) else {
        return -1;
    };
    let d = free.insert(Disk {
        dev: dev.id,
        intf: intf.number,
        ep_in,
        ep_out,
        blk: -1,
        capacity: 0,
        tag: 0,
        gone: false,
    });
    // INQUIRY (what it is, for `/dev/<disk>/info`), ready, capacity.
    let mut inquiry = [0u8; 36];
    let cb = [0x12u8, 0, 0, 0, 36, 0];
    if scsi(d, &cb, Data::In(&mut inquiry)) < 0 {
        inquiry = [0; 36];
    }
    if !unit_ready(d) {
        status_fail(api(), "usb_storage: unit not ready");
        *free = None;
        return -1;
    }
    let Some(capacity) = read_capacity(d) else {
        status_fail(api(), "usb_storage: no capacity, or a sector not 512 bytes");
        *free = None;
        return -1;
    };
    d.capacity = capacity;
    // `/dev/<disk>/info`: the device as `/proc/usb` lists it, and what it says
    // it is.
    let mut info = DiskInfo::new();
    let _ = write!(info, "usb_storage usb {:#05x} {:04x}:{:04x}", dev.id, dev.vendor, dev.product);
    info.quoted("vendor", &inquiry[8..16]);
    info.quoted("model", &inquiry[16..32]);
    // `sd?`: the kernel picks the letter (SCSI disks are `sd*` too).
    let id = api().blk_register("sd?", &OPS, slot, &info);
    if id < 0 {
        status_fail(api(), "usb_storage: blk_register");
        *free = None;
        return -1;
    }
    d.blk = id;
    let mut name = [0u8; 3];
    if api().blk_name(id as u32, &mut name) != 3 {
        name = *b"sd?";
    }
    // `/proc/usb` names the disk on its interface's line.
    let _ = host().interface_label(dev.id, intf.number, &name);
    0
}

/// Reclaim disks that were unplugged while busy. `blk_unregister` refuses a
/// disk that is mounted or held open, so such a disk stays as a `gone` entry
/// failing its I/O — but nothing calls back when the mount or the last fd
/// finally goes, so the entry (and its `/dev` name and table slot) would leak
/// forever. Sweep here instead, retrying the unregister: on every disconnect
/// and before a probe takes a slot, so repeated unplug-while-busy cannot leak
/// the table empty and stop hot-plug working.
fn reclaim_gone() {
    for slot in &DISKS {
        let mut slot = slot.lock();
        let Some(d) = slot.as_ref() else {
            continue;
        };
        if d.gone && d.blk >= 0 && api().blk_unregister(d.blk as u32) == 0 {
            *slot = None;
        }
    }
}

unsafe extern "C" fn disconnect(dev: u32, intf: u8) {
    // First reclaim any earlier disk whose holder has since let go.
    reclaim_gone();
    for slot in &DISKS {
        let mut slot = slot.lock();
        let Some(d) = slot.as_mut() else {
            continue;
        };
        if d.dev != dev || d.intf != intf {
            continue;
        }
        d.gone = true;
        // Gone from /dev, unless a filesystem is mounted from it or a
        // program holds it open: then the entry stays, failing its I/O,
        // until `reclaim_gone` frees it once the holder lets go.
        if d.blk >= 0 && api().blk_unregister(d.blk as u32) == 0 {
            *slot = None;
        } else {
            status_fail(api(), "usb_storage: disk unplugged while in use");
        }
    }
}

#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn module_init(api_ptr: *const KernelApi) -> i32 {
    if api_ptr.is_null() {
        return -1;
    }
    let api: &'static KernelApi = unsafe { &*api_ptr };
    if api.abi_version != ABI_VERSION {
        return -2;
    }
    unsafe { API.set(api) };
    let table = api.service_lookup(USB_SERVICE) as *const UsbHostOps;
    if table.is_null() {
        api.write_str("usb_storage: no usb host\n");
        return -3;
    }
    let host: &'static UsbHostOps = unsafe { &*table };
    if host.version != USB_HOST_VERSION {
        return -4;
    }
    HOST.store(table.cast_mut(), Ordering::Release);
    if host.driver_register(&DRIVER) != 0 {
        return -5;
    }
    status_ok(api, "usb_storage");
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn module_exit() {}

#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! {
    let api = api();
    status_fail(api, "usb_storage: panic");
    loop {
        api.task_yield();
    }
}
