//! procfs: generated nodes at `/proc/…` (`mounts`, `pci`, `cpuinfo`, `platform`, `acpi/…`),
//! the calling process's view under `self/`: `fd/N` links to what fd N is
//! open on, `tty` to its controlling terminal's directory (`docs/tty.md`),
//! the system's name at `sys/kernel/hostname` (writable), Linux's
//! `sys/kernel/overflowuid` and `overflowgid` (for Linux programs: myos
//! has no ids to overflow), and the security
//! context: `self/ctx` (the caller's uid, user and domain) and
//! `sys/security/users` (docs/security.md); every process at `<pid>/` and
//! its threads at `<pid>/task/<tid>/`, and the CPUs' idle time at `cpu`
//! (`docs/proc.md`), and the kernel and the initramfs this boot came from
//! at `boot/` (`get-myos --install --local`, docs/install.md), with the
//! partition it booted from (`boot/partuuid`, what `mount -a` mounts at
//! `/boot`).

use crate::fs::StatInfo;
use crate::fs::vfs;
use core::sync::atomic::{AtomicUsize, Ordering};
use spin::Mutex;

const S_IFDIR: u32 = 0o040000;
const S_IFREG: u32 = 0o100000;
const S_IFLNK: u32 = 0o120000;

const MAX_DYNAMIC: usize = 16;
const MAX_NAME: usize = 32;

type ProcWriter = unsafe extern "C" fn(*const u8, usize) -> i32;
/// A module's text for a node, made at each read (`proc_set_reader`):
/// writes it into the buffer (cut at the capacity), returns its length.
type ProcReader = unsafe extern "C" fn(*mut u8, usize) -> i32;

struct DynNode {
    name: [u8; MAX_NAME],
    name_len: usize,
    data: &'static [u8],
    ino: u32,
    writer: Option<ProcWriter>,
    reader: Option<ProcReader>,
}

static DYN: Mutex<[Option<DynNode>; MAX_DYNAMIC]> = Mutex::new([const { None }; MAX_DYNAMIC]);
static NEXT_INO: AtomicUsize = AtomicUsize::new(11); // 1..=10 are fixed nodes

/// No static file bytes; open uses [`stat`] / custom read.
pub fn lookup(_name: &str) -> Option<&'static [u8]> {
    None
}

pub fn register(_name: &str, _bytes: &'static [u8]) -> bool {
    false
}

pub fn create(_name: &str) -> bool {
    false
}

/// A node with a writer takes commands (`echo rescan > /proc/pci`): the
/// shell's `O_TRUNC` open has nothing to cut and succeeds; the others are
/// read-only.
pub fn truncate(name: &str) -> bool {
    if name == HOSTNAME_PATH {
        return true;
    }
    let nodes = DYN.lock();
    nodes
        .iter()
        .flatten()
        .any(|n| n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() && n.writer.is_some())
}

/// Write handler for dynamic nodes that registered a writer (e.g. `/proc/pci`
/// rescan). After a successful `pci` write the drivers probe for devices that
/// appeared (`module_rescan`, `crate::modules::rescan_all`) and the disks'
/// partition tables are read again (`crate::blk::rescan`).
/// The mount's write hook: what [`write_opt`] gave, or the generic failure.
pub fn write(name: &str, pos: usize, buf: &[u8]) -> Result<usize, crate::fs::WriteError> {
    write_opt(name, pos, buf).ok_or(crate::fs::WriteError::Failed)
}

fn write_opt(name: &str, pos: usize, buf: &[u8]) -> Option<usize> {
    if name == HOSTNAME_PATH {
        return hostname_write(pos, buf);
    }
    let writer = {
        let nodes = DYN.lock();
        let mut found = None;
        for n in nodes.iter().flatten() {
            if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
                found = n.writer;
                break;
            }
        }
        found
    }?;
    let rc = unsafe { writer(buf.as_ptr(), buf.len()) };
    if rc < 0 {
        return None;
    }
    if name == "pci" {
        crate::modules::rescan_all();
        crate::blk::rescan();
    }
    Some(rc as usize)
}

/// Attach or clear a write(2) handler for an existing dynamic `/proc/<name>`.
pub fn set_writer(name: &str, writer: Option<ProcWriter>) -> bool {
    let mut nodes = DYN.lock();
    for slot in nodes.iter_mut() {
        if let Some(n) = slot {
            if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
                n.writer = writer;
                return true;
            }
        }
    }
    false
}

/// Attach or clear a reader for an existing dynamic `/proc/<name>`.
pub fn set_reader(name: &str, reader: Option<ProcReader>) -> bool {
    let mut nodes = DYN.lock();
    for n in nodes.iter_mut().flatten() {
        if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
            n.reader = reader;
            return true;
        }
    }
    false
}

/// The text of a node with a reader, made now (`None` for a node without
/// one, or when the reader fails). The reader runs without the lock.
fn dyn_read(name: &str) -> Option<alloc::vec::Vec<u8>> {
    let reader = {
        let nodes = DYN.lock();
        nodes.iter().flatten().find(|n| n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes())?.reader?
    };
    let mut cap = 1024;
    loop {
        let mut buf = alloc::vec![0u8; cap];
        let n = unsafe { reader(buf.as_mut_ptr(), cap) };
        let n = usize::try_from(n).ok()?;
        if n <= cap {
            buf.truncate(n);
            return Some(buf);
        }
        cap = n;
    }
}

fn dyn_writable(name: &str) -> bool {
    let nodes = DYN.lock();
    for n in nodes.iter().flatten() {
        if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
            return n.writer.is_some();
        }
    }
    false
}

/// Register or replace a generated text node under `/proc/<name>`.
/// `name` may be `pci`, `acpi/tables`, etc. (at most one `/`).
/// Preserves any previously attached writer on replace.
pub fn register_dynamic(name: &str, data: &'static [u8]) -> bool {
    if name.is_empty() || name.len() > MAX_NAME || name == "mounts" || name == "cpuinfo"
        || name == "meminfo" || name == "interrupts" || name == "modules" || name == "platform"
        || name == "iommu" || name == "self" || name.starts_with("self/")
    {
        return false;
    }
    if name.matches('/').count() > 1 {
        return false;
    }
    let mut nodes = DYN.lock();
    for slot in nodes.iter_mut() {
        if let Some(n) = slot {
            if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
                n.data = data;
                return true;
            }
        }
    }
    for slot in nodes.iter_mut() {
        if slot.is_none() {
            let mut nb = [0u8; MAX_NAME];
            nb[..name.len()].copy_from_slice(name.as_bytes());
            let ino = NEXT_INO.fetch_add(1, Ordering::SeqCst) as u32;
            *slot = Some(DynNode {
                name: nb,
                name_len: name.len(),
                data,
                ino,
                writer: None,
                reader: None,
            });
            return true;
        }
    }
    false
}

fn dyn_get(name: &str) -> Option<(u32, &'static [u8])> {
    let nodes = DYN.lock();
    for n in nodes.iter().flatten() {
        if n.name_len == name.len() && &n.name[..n.name_len] == name.as_bytes() {
            return Some((n.ino, n.data));
        }
    }
    None
}

/// The longest host name (Linux's `HOST_NAME_MAX`).
const HOSTNAME_MAX: usize = 64;

/// `sys/kernel/hostname`: the name and its length; "myos" until a write.
static HOSTNAME: Mutex<([u8; HOSTNAME_MAX], usize)> = Mutex::new({
    let mut b = [0u8; HOSTNAME_MAX];
    b[0] = b'm';
    b[1] = b'y';
    b[2] = b'o';
    b[3] = b's';
    (b, 4)
});

const HOSTNAME_PATH: &str = "sys/kernel/hostname";

/// `sys/kernel/overflowuid` and `overflowgid`: the id Linux shows for one
/// it cannot map (nobody's, 65534). Linux programs read them before they
/// make a user namespace (bubblewrap, the Linux layer's
/// `docs/linux-compat.md`).
fn overflow_id(name: &str) -> Option<&'static [u8]> {
    match name {
        "sys/kernel/overflowuid" | "sys/kernel/overflowgid" => Some(b"65534\n"),
        _ => None,
    }
}

fn hostname_text() -> alloc::vec::Vec<u8> {
    let h = HOSTNAME.lock();
    let mut v = h.0[..h.1].to_vec();
    v.push(b'\n');
    v
}

/// A write at `pos` replaces the name from there on (`echo name >` writes
/// it at 0); the newline that ends it is not part of the name. Longer than
/// [`HOSTNAME_MAX`] is refused.
fn hostname_write(pos: usize, buf: &[u8]) -> Option<usize> {
    let mut h = HOSTNAME.lock();
    let keep = pos.min(h.1);
    let mut end = keep + buf.len();
    while end > keep && buf[end - keep - 1] == b'\n' {
        end -= 1;
    }
    if end > HOSTNAME_MAX {
        return None;
    }
    h.0[keep..end].copy_from_slice(&buf[..end - keep]);
    h.1 = end;
    Some(buf.len())
}

fn cpuinfo_text() -> alloc::vec::Vec<u8> {
    crate::smp::cpuinfo_text()
}

/// The nodes under `self/`.
enum SelfNode {
    Dir,
    FdDir,
    /// `self/fd/N`, a link to what the fd is open on.
    Fd(usize),
    /// `self/tty`, a link to the controlling terminal's directory.
    Tty,
    /// `self/exe`, a link to the program the process runs.
    Exe,
}

fn parse_self(name: &str) -> Option<SelfNode> {
    match name {
        "self" => Some(SelfNode::Dir),
        "self/fd" => Some(SelfNode::FdDir),
        "self/tty" => Some(SelfNode::Tty),
        "self/exe" => Some(SelfNode::Exe),
        _ => {
            let n = name.strip_prefix("self/fd/")?;
            if n.is_empty() || n.len() > 3 || n.starts_with('+') {
                return None;
            }
            Some(SelfNode::Fd(n.parse().ok()?))
        }
    }
}

/// The target of a `self/` link, if the fd is open or the terminal exists.
fn self_link(node: &SelfNode) -> Option<alloc::string::String> {
    match node {
        SelfNode::Fd(fd) => crate::task::fd_path(*fd),
        SelfNode::Tty => crate::tty::ctty_dir(),
        SelfNode::Exe => crate::task::exe_path(),
        SelfNode::Dir | SelfNode::FdDir => None,
    }
}

/// The nodes of a process: `<n>/…`, where `n` is a pid or the tid of one
/// of its threads (seen as its process, as on Linux).
enum PidNode {
    Dir(usize),
    Status(usize),
    /// `<n>/statm`, Linux's memory sizes in pages.
    Statm(usize),
    TaskDir(usize),
    Thread(usize),
    ThreadStatus(usize),
}

/// A decimal id as procfs names it: no sign, no leading zero.
fn parse_id(s: &str) -> Option<usize> {
    if s.is_empty() || s.len() > 4 || !s.bytes().all(|b| b.is_ascii_digit()) || (s.len() > 1 && s.starts_with('0')) {
        return None;
    }
    s.parse().ok()
}

/// `name` as a process node: its pid (a tid resolves to its process) and
/// the thread, both live.
fn parse_pid(name: &str) -> Option<PidNode> {
    let mut parts = name.split('/');
    let pid = crate::task::info::pid_of(parse_id(parts.next()?)?)?;
    let node = match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (None, ..) => PidNode::Dir(pid),
        (Some("status"), None, ..) => PidNode::Status(pid),
        (Some("statm"), None, ..) => PidNode::Statm(pid),
        (Some("task"), None, ..) => PidNode::TaskDir(pid),
        (Some("task"), Some(t), rest, None) => {
            let tid = parse_id(t)?;
            if crate::task::info::pid_of(tid)? != pid {
                return None;
            }
            match rest {
                None => PidNode::Thread(tid),
                Some("status") => PidNode::ThreadStatus(tid),
                _ => return None,
            }
        }
        _ => return None,
    };
    Some(node)
}

/// A name for a status line: one word (no spaces), `-` when it has none.
fn push_name(out: &mut alloc::string::String, name: &[u8]) {
    let len = name.iter().position(|&b| b == 0).unwrap_or(name.len());
    if len == 0 {
        out.push('-');
    }
    for &b in &name[..len] {
        out.push(if b.is_ascii_graphic() { b as char } else { '_' });
    }
}

fn ms(ns: u64) -> u64 {
    ns / 1_000_000
}

/// `<pid>/status`: one line, fields in the order `docs/proc.md` lists them.
fn process_status(pid: usize) -> Option<alloc::string::String> {
    use core::fmt::Write;
    let p = crate::task::info::process_info(pid)?;
    let mut out = alloc::format!("{} ", p.pid);
    push_name(&mut out, &p.name);
    let _ = writeln!(
        out,
        " {} {} {} {} {} {} {} {} {} {} {}",
        p.state,
        p.ppid,
        p.pgid,
        p.sid,
        p.threads,
        p.size_kib,
        ms(p.cpu_ns),
        ms(p.child_cpu_ns),
        ms(p.start_ns),
        if p.kernel { "kernel" } else { "user" },
        p.faults,
    );
    Some(out)
}

/// `<pid>/statm`, as Linux writes it for its programs: size, resident,
/// shared, text, lib, data and dirty pages (`docs/proc.md`). Size and data
/// are the virtual size; resident is the pages mapped now for the reading
/// process itself (`self/statm`, `user::resident_kib`), the virtual size
/// for another (its tables may go away under a walk); shared, text and
/// dirty are 0. A program that reads its memory footprint from this file
/// gets a sane figure rather than none: with the file missing,
/// JavaScriptCore's collector read garbage, took its heap for one over
/// the machine's memory and collected on every allocation (Claude Code's
/// keys lagged minutes behind).
fn statm_text(pid: usize) -> Option<alloc::string::String> {
    let p = crate::task::info::process_info(pid)?;
    let page_kib = (crate::user::PAGE / 1024) as u64;
    let size = p.size_kib / page_kib;
    let resident = if pid == crate::task::current_pid() { crate::user::resident_kib() / page_kib } else { size };
    Some(alloc::format!("{size} {resident} 0 0 0 {size} 0\n"))
}

/// `<pid>/task/<tid>/status`: one line, fields in the order `docs/proc.md`
/// lists them.
fn thread_status(tid: usize) -> Option<alloc::string::String> {
    use core::fmt::Write;
    let t = crate::task::info::thread_info(tid)?;
    let mut out = alloc::format!("{} {} ", t.tid, t.pid);
    push_name(&mut out, &t.name);
    let _ = write!(out, " {} ", t.state);
    match t.cpu {
        Some(c) => {
            let _ = write!(out, "{c}");
        }
        None => out.push('-'),
    }
    let _ = writeln!(
        out,
        " {:#x} {} {} {:#x} {:#x} {:#x} {:#x}",
        t.wait_key,
        ms(t.cpu_ns),
        ms(t.start_ns),
        t.sig_pending,
        t.sig_blocked,
        t.sig_ignored,
        t.sig_caught,
    );
    Some(out)
}

/// `cpu`: the uptime, then each online CPU's idle time (ms).
fn cpu_text() -> alloc::string::String {
    use core::fmt::Write;
    let mut out = alloc::format!("uptime {}\n", ms(crate::time::monotonic_ns()));
    for c in (0..crate::smp::MAX_CPUS).filter(|&c| crate::smp::cpu_online(c) || c == 0) {
        let _ = writeln!(out, "cpu{c} idle {}", ms(crate::task::idle_ns(c)));
    }
    out
}

/// The inode of a process node: from 0x1000_0000, eight per pid and per
/// tid (no other procfs node is that high).
fn pid_ino(name: &str) -> u32 {
    let (id, kind) = match parse_pid(name) {
        Some(PidNode::Dir(p)) => (p, 0),
        Some(PidNode::Status(p)) => (p, 1),
        Some(PidNode::Statm(p)) => (p, 5),
        Some(PidNode::TaskDir(p)) => (p, 2),
        Some(PidNode::Thread(t)) => (t, 3),
        Some(PidNode::ThreadStatus(t)) => (t, 4),
        None => (0, 7),
    };
    0x1000_0000 + (id as u32) * 8 + kind
}

/// `self/limits`, Linux's table: a row per resource, in the order of
/// their `RLIMIT_*` numbers. The stack is the main thread's, and the fds
/// are the table's; nothing else has a limit.
fn limits_text() -> alloc::string::String {
    let stack = alloc::format!("{}", crate::user::USER_STACK_PAGES * crate::user::PAGE);
    let fds = alloc::format!("{}", crate::task::MAX_FDS);
    let rows: [(&str, &str, &str); 16] = [
        ("Max cpu time", "unlimited", "seconds"),
        ("Max file size", "unlimited", "bytes"),
        ("Max data size", "unlimited", "bytes"),
        ("Max stack size", &stack, "bytes"),
        ("Max core file size", "unlimited", "bytes"),
        ("Max resident set", "unlimited", "bytes"),
        ("Max processes", "unlimited", "processes"),
        ("Max open files", &fds, "files"),
        ("Max locked memory", "unlimited", "bytes"),
        ("Max address space", "unlimited", "bytes"),
        ("Max file locks", "unlimited", "locks"),
        ("Max pending signals", "unlimited", "signals"),
        ("Max msgqueue size", "unlimited", "bytes"),
        ("Max nice priority", "unlimited", ""),
        ("Max realtime priority", "unlimited", ""),
        ("Max realtime timeout", "unlimited", "us"),
    ];
    let mut out = alloc::string::String::new();
    let header = ("Limit", "Soft Limit", "Hard Limit", "Units");
    let rows = rows.iter().map(|&(name, limit, units)| (name, limit, limit, units));
    for (name, soft, hard, units) in core::iter::once(header).chain(rows) {
        out.push_str(alloc::format!("{name:<26}{soft:<21}{hard:<21}{units}").trim_end());
        out.push('\n');
    }
    out
}

fn ids_text(ids: &[usize]) -> alloc::string::String {
    let mut out = alloc::string::String::new();
    for id in ids {
        out.push_str(&alloc::format!("{id}\n"));
    }
    out
}

/// The text files made per read: the caller's security context and the
/// policy's users.
fn generated(name: &str) -> Option<alloc::string::String> {
    match name {
        "self/ctx" => Some(crate::sec::ctx_text()),
        "self/limits" => Some(limits_text()),
        "self/statm" => statm_text(crate::task::current_pid()),
        "self/stack" => crate::task::main_stack().map(|(lo, end)| alloc::format!("{lo:x}-{end:x}\n")),
        "sys/security/users" => Some(crate::sec::users_text()),
        "cpu" => Some(cpu_text()),
        // The random number generator's sources and folds (`docs/random.md`).
        "rng" => Some(crate::rng::text()),
        // The IOMMU's units, domains and refused DMAs (`docs/iommu.md`).
        "iommu" => Some(crate::iommu::text()),
        // What limine.conf's `cmdline:` gave this boot (`slot=a`: the boot
        // slot it came from, docs/install.md), and a newline.
        "cmdline" => Some(alloc::format!("{}\n", crate::limine_boot::cmdline())),
        "partitions" => Some(crate::blk::partitions_text()),
        "boot/partuuid" => crate::limine_boot::boot_partuuid().map(|u| alloc::format!("{u}\n")),
        _ => match parse_pid(name)? {
            PidNode::Status(pid) => process_status(pid),
            PidNode::Statm(pid) => statm_text(pid),
            PidNode::ThreadStatus(tid) => thread_status(tid),
            _ => None,
        },
    }
}

/// `readlink` on `self/fd/N`, `self/tty` and `self/exe`: the target as the
/// caller's namespace names it (the real path without one).
pub fn readlink(name: &str, buf: &mut [u8]) -> Option<usize> {
    let node = parse_self(name)?;
    let real = self_link(&node)?;
    let target = if real.starts_with('/') {
        crate::task::with_ns(|n| match n {
            None => Some(real.clone()),
            Some(n) if matches!(node, SelfNode::Exe) => crate::task::exe_in(n),
            Some(n) => n.to_virtual(&real),
        })?
    } else {
        real
    };
    let n = target.len().min(buf.len());
    buf[..n].copy_from_slice(&target.as_bytes()[..n]);
    Some(n)
}

fn list_self(name: &str, buf: &mut [u8]) -> usize {
    let mut off = 0usize;
    let mut push = |entry: &[u8]| {
        if off + entry.len() + 1 > buf.len() {
            return false;
        }
        buf[off..off + entry.len()].copy_from_slice(entry);
        off += entry.len();
        buf[off] = b'\n';
        off += 1;
        true
    };
    match parse_self(name) {
        Some(SelfNode::Dir) => {
            push(b"fd");
            push(b"ctx");
            push(b"limits");
            push(b"statm");
            if crate::task::main_stack().is_some() {
                push(b"stack");
            }
            if crate::tty::ctty_dir().is_some() {
                push(b"tty");
            }
            if crate::task::exe_path().is_some() {
                push(b"exe");
            }
        }
        Some(SelfNode::FdDir) => {
            for fd in 0..crate::task::MAX_FDS {
                if crate::task::fd_path(fd).is_some() && !push(alloc::format!("{fd}").as_bytes()) {
                    break;
                }
            }
        }
        _ => {}
    }
    off
}

/// The whole text of a file made anew for each read (`MountOps::text`): an
/// open file description reads it from one such text, taken at offset 0,
/// so that a reader taking it in pieces sees one version of it (issue
/// #472: `/proc/cpuinfo`'s lines change length between two reads).
pub fn text(name: &str) -> Option<alloc::vec::Vec<u8>> {
    if let Some(text) = generated(name) {
        return Some(text.into_bytes());
    }
    match name {
        "mounts" => Some(vfs::mounts_text()),
        "cpuinfo" => Some(cpuinfo_text()),
        "meminfo" => Some(crate::mm::meminfo_text()),
        "interrupts" => Some(crate::irq::interrupts_text()),
        "modules" => Some(crate::modules::modules_text()),
        "platform" => Some(crate::platform::text()),
        _ => None,
    }
}

pub fn read(name: &str, pos: usize, out: &mut [u8]) -> usize {
    if let Some(text) = text(name) {
        return copy_at(&text, pos, out);
    }
    if name == HOSTNAME_PATH {
        return copy_at(&hostname_text(), pos, out);
    }
    if let Some(text) = overflow_id(name) {
        return copy_at(text, pos, out);
    }
    if let Some(text) = dyn_read(name) {
        return copy_at(&text, pos, out);
    }
    if let Some((_, data)) = dyn_get(name) {
        return copy_at(data, pos, out);
    }
    if let Some(data) = stub_acpi(name) {
        return copy_at(data, pos, out);
    }
    if let Some(data) = name.strip_prefix("boot/").and_then(crate::limine_boot::boot_file) {
        return copy_at(data, pos, out);
    }
    0
}

fn list_root(buf: &mut [u8]) -> usize {
    // Dynamic nodes all live under `acpi/` (see `list_acpi`).
    const FIXED: &[&[u8]] = &[
        b"mounts", b"cpuinfo", b"meminfo", b"interrupts", b"modules", b"platform", b"iommu", b"pci", b"acpi", b"self",
        b"sys", b"cpu", b"partitions", b"cmdline", b"boot", b"rng",
    ];
    let mut off = 0usize;
    for name in FIXED {
        if off + name.len() + 1 > buf.len() {
            return off;
        }
        buf[off..off + name.len()].copy_from_slice(name);
        off += name.len();
        buf[off] = b'\n';
        off += 1;
    }
    // The processes; their other threads resolve but are not listed.
    off + copy_at(ids_text(&crate::task::info::processes()).as_bytes(), 0, &mut buf[off..])
}

fn list_acpi(buf: &mut [u8]) -> usize {
    let mut off = 0usize;
    let nodes = DYN.lock();
    for n in nodes.iter().flatten() {
        let s = core::str::from_utf8(&n.name[..n.name_len]).unwrap_or("");
        let Some(rest) = s.strip_prefix("acpi/") else {
            continue;
        };
        if rest.is_empty() || rest.contains('/') {
            continue;
        }
        let bytes = rest.as_bytes();
        if off + bytes.len() + 1 > buf.len() {
            break;
        }
        buf[off..off + bytes.len()].copy_from_slice(bytes);
        off += bytes.len();
        buf[off] = b'\n';
        off += 1;
    }
    for always in [b"tables".as_slice(), b"info".as_slice(), b"s5".as_slice()] {
        let mut present = false;
        let mut scan = 0usize;
        while scan < off {
            let end = buf[scan..off]
                .iter()
                .position(|&b| b == b'\n')
                .map(|i| scan + i)
                .unwrap_or(off);
            if buf[scan..end] == *always {
                present = true;
                break;
            }
            scan = end + 1;
        }
        if present {
            continue;
        }
        if off + always.len() + 1 > buf.len() {
            break;
        }
        buf[off..off + always.len()].copy_from_slice(always);
        off += always.len();
        buf[off] = b'\n';
        off += 1;
    }
    off
}

pub fn listdir_at(rel: &str, buf: &mut [u8]) -> usize {
    if rel.is_empty() || rel == "." {
        return list_root(buf);
    }
    if rel == "acpi" {
        return list_acpi(buf);
    }
    if parse_self(rel).is_some() {
        return list_self(rel, buf);
    }
    let pid_entries = match parse_pid(rel) {
        Some(PidNode::Dir(_)) => Some(alloc::string::String::from("statm\nstatus\ntask\n")),
        Some(PidNode::TaskDir(pid)) => crate::task::info::threads_of(pid).map(|t| ids_text(&t)),
        Some(PidNode::Thread(_)) => Some(alloc::string::String::from("status\n")),
        _ => None,
    };
    if let Some(text) = pid_entries {
        return copy_at(text.as_bytes(), 0, buf);
    }
    let entry: &[u8] = match rel {
        "sys" => b"kernel\nsecurity\n",
        "sys/kernel" => b"hostname\noverflowgid\noverflowuid\n",
        "sys/security" => b"users\n",
        "boot" => match (
            crate::limine_boot::boot_file("tests").is_some(),
            crate::limine_boot::boot_partuuid().is_some(),
        ) {
            (true, true) => &b"kernel\ninitramfs\ntests\npartuuid\n"[..],
            (true, false) => &b"kernel\ninitramfs\ntests\n"[..],
            (false, true) => &b"kernel\ninitramfs\npartuuid\n"[..],
            (false, false) => &b"kernel\ninitramfs\n"[..],
        },
        _ => return 0,
    };
    let n = entry.len().min(buf.len());
    buf[..n].copy_from_slice(&entry[..n]);
    n
}

fn stub_acpi(name: &str) -> Option<&'static [u8]> {
    match name {
        "acpi/info" => Some(
            b"source: none\nnote: ACPI module not loaded or firmware has no RSDP\n",
        ),
        "acpi/tables" => Some(b"# no ACPI tables\n"),
        "acpi/s5" => Some(b"slp_typa: -\nslp_typb: -\nnote: AML _S5 not evaluated\n"),
        "pci" => Some(b"# PCI enumeration pending (pci_enum module)\n"),
        _ => None,
    }
}

pub fn stat(name: &str) -> Option<StatInfo> {
    if name.is_empty() || name == "." || name == ".." {
        return Some(StatInfo {
            mode: S_IFDIR | 0o555,
            size: 0,
            ino: 1,
            nlink: 2,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(text) = generated(name) {
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: match name {
                "self/ctx" => 94,
                "self/limits" => 88,
                "self/stack" => 89,
                "self/statm" => 85,
                "sys/security/users" => 95,
                "cpu" => 96,
                "rng" => 84,
                "iommu" => 80,
                "cmdline" => 98,
                "partitions" => 97,
                "boot/partuuid" => 86,
                _ => pid_ino(name),
            },
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(PidNode::Dir(_) | PidNode::TaskDir(_) | PidNode::Thread(_)) = parse_pid(name) {
        return Some(StatInfo {
            mode: S_IFDIR | 0o555,
            size: 0,
            ino: pid_ino(name),
            nlink: 2,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "sys" || name == "sys/kernel" || name == "sys/security" {
        return Some(StatInfo {
            mode: S_IFDIR | 0o555,
            size: 0,
            ino: match name {
                "sys" => 90,
                "sys/kernel" => 91,
                _ => 93,
            },
            nlink: 2,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "boot" {
        return Some(StatInfo {
            mode: S_IFDIR | 0o555,
            size: 0,
            ino: 87,
            nlink: 2,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(data) = name.strip_prefix("boot/").and_then(crate::limine_boot::boot_file) {
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: data.len() as u64,
            ino: match name {
                "boot/kernel" => 88,
                "boot/initramfs" => 89,
                _ => 81,
            },
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(text) = overflow_id(name) {
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: if name.ends_with("uid") { 84 } else { 85 },
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == HOSTNAME_PATH {
        return Some(StatInfo {
            mode: S_IFREG | 0o644,
            size: hostname_text().len() as u64,
            ino: 92,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "acpi" {
        return Some(StatInfo {
            mode: S_IFDIR | 0o555,
            size: 0,
            ino: 3,
            nlink: 2,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(node) = parse_self(name) {
        // The inodes of the links are 99 (`exe`), 100 (`tty`) and 101 + the fd.
        let (mode, ino, size) = match node {
            SelfNode::Dir => (S_IFDIR | 0o555, 13, 0),
            SelfNode::FdDir => (S_IFDIR | 0o555, 14, 0),
            SelfNode::Tty | SelfNode::Fd(_) | SelfNode::Exe => {
                let len = self_link(&node)?.len();
                let ino = match node {
                    SelfNode::Fd(fd) => 101 + fd as u32,
                    SelfNode::Exe => 99,
                    _ => 100,
                };
                (S_IFLNK | 0o777, ino, len as u64)
            }
        };
        return Some(StatInfo {
            mode,
            size,
            ino,
            nlink: if mode & S_IFDIR != 0 { 2 } else { 1 },
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "mounts" {
        let text = vfs::mounts_text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 2,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "cpuinfo" {
        let text = cpuinfo_text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 4,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "meminfo" {
        let text = crate::mm::meminfo_text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 10,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "interrupts" {
        let text = crate::irq::interrupts_text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 11,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "modules" {
        let text = crate::modules::modules_text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 12,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if name == "platform" {
        let text = crate::platform::text();
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: text.len() as u64,
            ino: 13,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some((ino, data)) = dyn_get(name) {
        let mode = if dyn_writable(name) {
            S_IFREG | 0o644
        } else {
            S_IFREG | 0o444
        };
        return Some(StatInfo {
            mode,
            size: data.len() as u64,
            ino,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    if let Some(data) = stub_acpi(name) {
        let ino = match name {
            "pci" => 5,
            "acpi/info" => 6,
            "acpi/tables" => 7,
            "acpi/s5" => 8,
            _ => 9,
        };
        return Some(StatInfo {
            mode: S_IFREG | 0o444,
            size: data.len() as u64,
            ino,
            nlink: 1,
            dev: 0,
            mtime: 0,
            atime: 0,
        });
    }
    None
}

fn copy_at(data: &[u8], pos: usize, out: &mut [u8]) -> usize {
    let n = out.len().min(data.len().saturating_sub(pos));
    if n != 0 {
        out[..n].copy_from_slice(&data[pos..pos + n]);
    }
    n
}
