//! PCI configuration access for the module ABI (`pci_find`, `pci_find_class`,
//! BAR mapping, bus-master enable). Config access and MMIO mapping are
//! arch-specific; device MMIO is mapped by the arch, it is not HHDM. The
//! drivers themselves (virtio-blk, NVMe, virtio-net) are modules.

use crate::arch::pci as arch_pci;
use alloc::vec::Vec;
use myos_abi::PCI_OWNER_MAX;
use spin::Mutex;

#[derive(Clone, Copy)]
pub struct Bdf {
    pub bus: u8,
    pub slot: u8,
    pub func: u8,
}

fn read32(bdf: Bdf, offset: u8) -> u32 {
    arch_pci::cfg_read32(bdf.bus, bdf.slot, bdf.func, offset)
}

fn write32(bdf: Bdf, offset: u8, value: u32) {
    arch_pci::cfg_write32(bdf.bus, bdf.slot, bdf.func, offset, value)
}

fn vendor(bdf: Bdf) -> u16 {
    read32(bdf, 0) as u16
}

fn header_type(bdf: Bdf) -> u8 {
    (read32(bdf, 0x0C) >> 16) as u8
}

fn class_subclass(bdf: Bdf) -> (u8, u8) {
    let w = read32(bdf, 0x08);
    (((w >> 24) as u8), ((w >> 16) as u8))
}

fn enable_mem_master(bdf: Bdf) {
    let mut v = read32(bdf, 4);
    v |= 0x0006; // memory space + bus master
    write32(bdf, 4, v);
}

/// A function's BARs as the kernel found them.
///
/// Sizing a BAR (all ones written, read back, the address restored) takes
/// the function's registers out of the memory map for a moment, so it is
/// done once, before the other CPUs start and before any driver runs
/// ([`scan`]); afterwards `bar_mmio` and `bar_io` answer from here, and a
/// driver that asks again (a rescan, the MSI-X table of a controller that
/// is running) no longer writes the BAR under its device.
struct Function {
    bdf: (u8, u8, u8),
    /// Vendor and device: another card in the slot is another function.
    id: u32,
    /// How many BAR registers its header has: 6, a bridge's 2, or none.
    bars: usize,
    /// Each BAR register as it is.
    value: [u32; 6],
    /// Each as it reads once all ones are written: the bits it decodes,
    /// so its size.
    mask: [u32; 6],
}

/// A BAR, decoded.
struct Bar {
    io: bool,
    /// Its bus address: 0 when the firmware assigned none.
    addr: u64,
    size: u64,
    is64: bool,
}

impl Function {
    /// Read the function's BARs, sizing each register.
    fn probe(bdf: Bdf) -> Function {
        let bars = match header_type(bdf) & 0x7F {
            0 => 6,
            1 => 2,
            _ => 0,
        };
        let (mut value, mut mask) = ([0u32; 6], [0u32; 6]);
        for i in 0..bars {
            let off = 0x10 + 4 * i as u8;
            value[i] = read32(bdf, off);
            write32(bdf, off, 0xFFFF_FFFF);
            mask[i] = read32(bdf, off);
            write32(bdf, off, value[i]);
        }
        Function { bdf: (bdf.bus, bdf.slot, bdf.func), id: read32(bdf, 0), bars, value, mask }
    }

    fn bdf(&self) -> Bdf {
        Bdf { bus: self.bdf.0, slot: self.bdf.1, func: self.bdf.2 }
    }

    /// Call `each` with every BAR the function implements and the index
    /// of its (first) register.
    fn each_bar(&self, mut each: impl FnMut(usize, Bar)) {
        let mut i = 0;
        while i < self.bars {
            let (lo, mask) = (self.value[i], self.mask[i]);
            let is64 = lo & 0x7 == 0x4 && i + 1 < self.bars;
            let size = if lo & 1 != 0 {
                // Bits 31:16 of an I/O BAR may read as 0 on a 16-bit decoder.
                let mask = mask & 0xFFFF_FFFC;
                let mask = if mask & 0xFFFF_0000 == 0 { mask | 0xFFFF_0000 } else { mask };
                u64::from((!mask).wrapping_add(1))
            } else if is64 {
                let mask = (u64::from(self.mask[i + 1]) << 32) | u64::from(mask & 0xFFFF_FFF0);
                (!mask).wrapping_add(1)
            } else {
                u64::from((!(mask & 0xFFFF_FFF0)).wrapping_add(1))
            };
            if size.is_power_of_two() {
                let addr = if lo & 1 != 0 {
                    u64::from(lo & 0xFFFF_FFFC)
                } else if is64 {
                    (u64::from(self.value[i + 1]) << 32) | u64::from(lo & 0xFFFF_FFF0)
                } else {
                    u64::from(lo & 0xFFFF_FFF0)
                };
                each(i, Bar { io: lo & 1 != 0, addr, size, is64 });
            }
            i += if is64 { 2 } else { 1 };
        }
    }

    /// The BAR whose (first) register is `index`.
    fn bar(&self, index: u8) -> Option<Bar> {
        let mut found = None;
        self.each_bar(|i, bar| {
            if i == usize::from(index) {
                found = Some(bar);
            }
        });
        found
    }

    /// Write BAR register `index`, and keep what it then reads.
    fn set(&mut self, index: usize, value: u32) {
        let off = 0x10 + 4 * index as u8;
        write32(self.bdf(), off, value);
        self.value[index] = read32(self.bdf(), off);
    }
}

static FUNCTIONS: Mutex<Vec<Function>> = Mutex::new(Vec::new());

/// The function at `bdf` among `all`, if it was read and is still the
/// card that was there.
fn known(all: &mut Vec<Function>, bdf: Bdf) -> Option<&mut Function> {
    let i = all.iter().position(|f| f.bdf == (bdf.bus, bdf.slot, bdf.func))?;
    if all[i].id != read32(bdf, 0) {
        all.swap_remove(i);
        return None;
    }
    Some(&mut all[i])
}

/// Run `with` on the function at `bdf`, read now when [`scan`] did not
/// meet it (it was plugged in since). `None` when there is none.
fn with_function<R>(bdf: Bdf, with: impl FnOnce(&mut Function) -> Option<R>) -> Option<R> {
    let mut all = FUNCTIONS.lock();
    if known(&mut all, bdf).is_none() {
        if vendor(bdf) == 0xFFFF {
            return None;
        }
        all.push(Function::probe(bdf));
    }
    with(known(&mut all, bdf)?)
}

/// Read and size every function's BARs ([`Function`]). Called while the
/// boot CPU is the only one running.
pub fn scan() {
    *FUNCTIONS.lock() = functions().into_iter().map(Function::probe).collect();
}

/// Decode BAR `index` as MMIO. Handles 64-bit BARs. Returns (bus address,
/// size): the CPU's is `arch_pci::bus_to_cpu`'s. One the firmware left
/// at 0 is assigned from `arch_pci::mmio_assign` (a 32-bit one is not).
pub fn bar_mmio(bdf: Bdf, index: u8) -> Option<(u64, u64)> {
    with_function(bdf, |f| {
        let bar = f.bar(index)?;
        let i = usize::from(index);
        if bar.io || f.value[i] == 0 {
            return None;
        }
        let mut addr = bar.addr;
        if addr == 0 {
            addr = (arch_pci::mmio_assign() + bar.size - 1) & !(bar.size - 1);
            f.set(i, (addr as u32) | (f.value[i] & 0xF));
            if bar.is64 {
                f.set(i + 1, (addr >> 32) as u32);
            }
        }
        Some((addr, bar.size))
    })
}

pub fn cfg_read32(bus: u8, slot: u8, func: u8, off: u8) -> u32 {
    read32(Bdf { bus, slot, func }, off)
}

/// Write a configuration register of the function. A BAR's new address
/// (not the all ones a driver sizes it with) is kept for [`bar_mmio`] and
/// [`bar_io`].
pub fn cfg_write32(bus: u8, slot: u8, func: u8, off: u8, val: u32) {
    let bdf = Bdf { bus, slot, func };
    write32(bdf, off, val);
    let reg = off & !3;
    if (0x10..0x28).contains(&reg) && val != 0xFFFF_FFFF {
        let i = usize::from(reg - 0x10) / 4;
        if let Some(f) = known(&mut FUNCTIONS.lock(), bdf).filter(|f| i < f.bars) {
            f.value[i] = read32(bdf, reg);
        }
    }
}

pub fn enable(bus: u8, slot: u8, func: u8) {
    enable_mem_master(Bdf { bus, slot, func })
}

/// Decode BAR `index` as an I/O BAR, its I/O decoding on: (bus address,
/// size). One the firmware left at 0 is assigned from the host bridge's
/// I/O window (`arch_pci::io_assign`).
pub fn bar_io(bdf: Bdf, index: u8) -> Option<(u32, u32)> {
    with_function(bdf, |f| {
        let bar = f.bar(index)?;
        if !bar.io {
            return None;
        }
        let (mut addr, size) = (bar.addr as u32, bar.size as u32);
        if addr == 0 {
            addr = arch_pci::io_assign(size)?;
            f.set(usize::from(index), addr | 1);
        }
        let cmd = read32(bdf, 4);
        write32(bdf, 4, cmd | 0x0001); // I/O space
        Some((addr, size))
    })
}

/// Map I/O BAR `bar`: where its registers are (x86_64: the first port;
/// elsewhere the kernel address of the bridge's I/O window that shows
/// them), and its size.
pub fn io_map(bus: u8, slot: u8, func: u8, bar: u8) -> Option<(usize, u32)> {
    let (addr, size) = bar_io(Bdf { bus, slot, func }, bar)?;
    Some((arch_pci::io_base(addr, size)?, size))
}

/// Map BAR `bar` as MMIO. Returns (VA, size).
pub fn bar_map(bus: u8, slot: u8, func: u8, bar: u8) -> Option<(usize, u64)> {
    let bdf = Bdf { bus, slot, func };
    let (addr, size) = bar_mmio(bdf, bar)?;
    let va = arch_pci::map_mmio(arch_pci::bus_to_cpu(addr), size)?;
    Some((va, size))
}

/// Every function present, bus by bus, slot by slot (the RISC-V IOMMU
/// gives each one a context; x86_64's INTx routes find bridges in it).
#[cfg_attr(target_arch = "aarch64", allow(dead_code))]
pub fn functions() -> Vec<Bdf> {
    let mut all = Vec::new();
    for bus in 0u8..=arch_pci::max_bus() {
        for slot in 0u8..32 {
            let bdf0 = Bdf { bus, slot, func: 0 };
            if vendor(bdf0) == 0xFFFF {
                continue;
            }
            let funcs = if header_type(bdf0) & 0x80 != 0 { 8 } else { 1 };
            for func in 0..funcs {
                let bdf = Bdf { bus, slot, func };
                if vendor(bdf) != 0xFFFF {
                    all.push(bdf);
                }
            }
        }
    }
    all
}

/// Nth PCI function matching `vend`/`dev` (0-based), walking like NVMe scan.
pub fn find(vend: u16, dev: u16, nth: u32) -> Option<Bdf> {
    let mut seen = 0u32;
    for bus in 0u8..=arch_pci::max_bus() {
        for slot in 0u8..32 {
            let bdf0 = Bdf { bus, slot, func: 0 };
            if vendor(bdf0) == 0xFFFF {
                continue;
            }
            let funcs = if header_type(bdf0) & 0x80 != 0 { 8 } else { 1 };
            for func in 0..funcs {
                let bdf = Bdf { bus, slot, func };
                if vendor(bdf) == 0xFFFF {
                    continue;
                }
                let id = read32(bdf, 0);
                let v = id as u16;
                let d = (id >> 16) as u16;
                if v != vend || d != dev {
                    continue;
                }
                if seen == nth {
                    return Some(bdf);
                }
                seen += 1;
            }
        }
    }
    None
}

/// Nth PCI function (0-based) of `class` / `subclass` (NVMe: 0x01 / 0x08).
pub fn find_class(class: u8, subclass: u8, nth: u32) -> Option<Bdf> {
    let mut seen = 0u32;
    for bus in 0u8..=arch_pci::max_bus() {
        for slot in 0u8..32 {
            let bdf0 = Bdf { bus, slot, func: 0 };
            if vendor(bdf0) == 0xFFFF {
                continue;
            }
            let funcs = if header_type(bdf0) & 0x80 != 0 { 8 } else { 1 };
            for func in 0..funcs {
                let bdf = Bdf { bus, slot, func };
                if vendor(bdf) == 0xFFFF {
                    continue;
                }
                if class_subclass(bdf) != (class, subclass) {
                    continue;
                }
                if seen == nth {
                    return Some(bdf);
                }
                seen += 1;
            }
        }
    }
    None
}

/// Who drives a PCI function: the module that bound to it (its
/// `pci_enable`, `pci_bar_map` or `pci_irq_enable` from its init or
/// rescan), or a claim made through `pci_claim` (`/dev/pci` while a
/// program holds the function). One owner at a time, so a program cannot
/// take a kernel driver's device and its driver.
struct Claim {
    bdf: (u8, u8, u8),
    owner: [u8; PCI_OWNER_MAX],
    len: usize,
}

static CLAIMS: Mutex<Vec<Claim>> = Mutex::new(Vec::new());

/// Claim the function for `owner`: true when it is now `owner`'s.
pub fn claim(bus: u8, slot: u8, func: u8, owner: &[u8]) -> bool {
    let owner = &owner[..owner.len().min(PCI_OWNER_MAX)];
    let mut claims = CLAIMS.lock();
    if let Some(c) = claims.iter().find(|c| c.bdf == (bus, slot, func)) {
        return &c.owner[..c.len] == owner;
    }
    let mut name = [0u8; PCI_OWNER_MAX];
    name[..owner.len()].copy_from_slice(owner);
    claims.push(Claim { bdf: (bus, slot, func), owner: name, len: owner.len() });
    true
}

/// Give back `owner`'s claim of the function.
pub fn release(bus: u8, slot: u8, func: u8, owner: &[u8]) {
    let owner = &owner[..owner.len().min(PCI_OWNER_MAX)];
    CLAIMS.lock().retain(|c| c.bdf != (bus, slot, func) || &c.owner[..c.len] != owner);
}

/// The function's owner into `out`: its length, 0 when it is free.
pub fn owner(bus: u8, slot: u8, func: u8, out: &mut [u8]) -> usize {
    let claims = CLAIMS.lock();
    let Some(c) = claims.iter().find(|c| c.bdf == (bus, slot, func)) else {
        return 0;
    };
    let n = c.len.min(out.len());
    out[..n].copy_from_slice(&c.owner[..n]);
    n
}
