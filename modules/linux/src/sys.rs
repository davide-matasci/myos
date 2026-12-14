//! Linux syscall handlers, independent of the arch's syscall numbering.
//!
//! Each takes Linux arguments, calls the native implementation and returns
//! a Linux result (`-errno` on failure).

use alloc::string::String;
use alloc::vec::Vec;
use core::cell::Cell;
use myos_abi::Lock as Mutex;

use super::abi::*;
use super::files;
use super::net;
use crate::k::fs;
use crate::k::task;
use crate::k::user::{self, SyscallRegs};

const AT_FDCWD: usize = -100isize as usize;
const AT_EMPTY_PATH: usize = 0x1000;
const AT_REMOVEDIR: usize = 0x200;
pub const AT_SYMLINK_NOFOLLOW: usize = 0x100;
/// The longest path, in bytes: Linux's `PATH_MAX` without its NUL.
const MAX_PATH: usize = myos_abi::MYOS_PATH_MAX - 1;
const EISDIR: usize = 21;

pub(super) type R = Result<usize, usize>;
type R2<T> = Result<T, usize>;

/// Fold a handler's `Result` into the result register.
pub fn ret(r: R) -> usize {
    match r {
        Ok(v) => v,
        Err(e) => err(e),
    }
}

/// A native result that is one of its failure sentinels.
fn native_failed(r: usize) -> bool {
    r >= crate::k::signal::SYSERR_LOWEST
}

pub(super) fn native(r: usize, generic: usize) -> R {
    let v = result(r, generic);
    if native_failed(r) { Err(v.wrapping_neg()) } else { Ok(v) }
}

pub(super) fn put(ptr: usize, bytes: &[u8]) -> Result<(), usize> {
    if ptr == 0 || !user::buffer_ok(ptr, bytes.len()) || !user::copy_to_user(ptr, bytes) {
        return Err(EFAULT);
    }
    Ok(())
}

pub(super) fn get_bytes(ptr: usize, out: &mut [u8]) -> Result<(), usize> {
    get(ptr, out)
}

pub(super) fn get(ptr: usize, out: &mut [u8]) -> Result<(), usize> {
    if ptr == 0 || !user::buffer_ok(ptr, out.len()) || !user::copy_from_user(ptr, out) {
        return Err(EFAULT);
    }
    Ok(())
}

pub(super) fn get_u64(ptr: usize) -> Result<u64, usize> {
    let mut b = [0u8; 8];
    get(ptr, &mut b)?;
    Ok(u64::from_le_bytes(b))
}

/// A NUL-terminated string from user memory (at most `max` bytes).
fn user_cstr(ptr: usize, max: usize) -> Result<Vec<u8>, usize> {
    if ptr == 0 {
        return Err(EFAULT);
    }
    let mut out = Vec::new();
    let mut p = ptr;
    loop {
        let chunk = (user::PAGE - p % user::PAGE).min(64);
        let mut buf = [0u8; 64];
        get(p, &mut buf[..chunk])?;
        if let Some(i) = buf[..chunk].iter().position(|&b| b == 0) {
            out.extend_from_slice(&buf[..i]);
            return Ok(out);
        }
        out.extend_from_slice(&buf[..chunk]);
        if out.len() > max {
            return Err(ENAMETOOLONG);
        }
        p += chunk;
    }
}

/// A NULL-terminated array of strings (`argv` / `envp`), at most `max_n`,
/// each within the native exec limit on all strings together.
fn user_str_array(ptr: usize, max_n: usize) -> Result<Vec<Vec<u8>>, usize> {
    let mut out = Vec::new();
    if ptr == 0 {
        return Ok(out);
    }
    loop {
        let p = get_u64(ptr + out.len() * 8)? as usize;
        if p == 0 {
            return Ok(out);
        }
        if out.len() == max_n {
            return Err(E2BIG);
        }
        let s = user_cstr(p, user::MAX_EXEC_STRINGS).map_err(|e| if e == ENAMETOOLONG { E2BIG } else { e })?;
        out.push(s);
    }
}

fn join(dir: &str, name: &str) -> String {
    let mut s = String::from(dir);
    if !s.ends_with('/') {
        s.push('/');
    }
    s.push_str(name);
    s
}

/// The path a `*at` call names: absolute, cwd-relative, or relative to the
/// directory fd `dirfd`.
fn path_at(dirfd: usize, ptr: usize) -> R2<String> {
    let raw = user_cstr(ptr, MAX_PATH)?;
    let s = String::from_utf8(raw).map_err(|_| EINVAL)?;
    if s.is_empty() {
        return Err(ENOENT);
    }
    if s.starts_with('/') {
        return Ok(fd_alias(s));
    }
    if dirfd == AT_FDCWD {
        return Ok(s);
    }
    match files::get(dirfd) {
        Some(d) if d.dir => Ok(join(&d.path, &s)),
        Some(_) => Err(ENOTDIR),
        None => Err(EBADF),
    }
}

/// The names Linux gives a process's own fds, which the system's `/dev`
/// has not, bound where they lead as a namespace binds a directory:
/// `/dev/fd` is `/proc/self/fd` (bash's process substitution opens
/// `/dev/fd/63`), `/dev/stdin`, `/dev/stdout` and `/dev/stderr` its 0, 1
/// and 2. Not links: `lstat` and `readlink` see `/proc/self/fd`'s.
fn fd_alias(path: String) -> String {
    let fd = match path.as_str() {
        "/dev/stdin" => "0",
        "/dev/stdout" => "1",
        "/dev/stderr" => "2",
        p => match p.strip_prefix("/dev/fd") {
            Some(rest) if rest.is_empty() || rest.starts_with('/') => {
                return alloc::format!("/proc/self/fd{rest}");
            }
            _ => return path,
        },
    };
    alloc::format!("/proc/self/fd/{fd}")
}

/// The fd `path` names as `/proc/self/fd/N` (the target of [`fd_alias`]),
/// when it is open and not a file or directory: a pipe, a socket, a
/// terminal, an event fd. Its link names no path such an fd opens again
/// by (`pipe:[N]`), so it is opened as BSD's `/dev/fd` does, as a `dup`;
/// so is a file that was unlinked. A file reopens by its link's path, as
/// on Linux: its own offset and flags.
fn self_fd_dup(path: &str) -> Option<usize> {
    let n = path.strip_prefix("/proc/self/fd/")?;
    let fd: usize = n.parse().ok().filter(|_| n.bytes().all(|b| b.is_ascii_digit()))?;
    let kind = task::fd_kind(fd);
    match files::get(fd) {
        Some(e) if e.sock.is_some() => Some(fd),
        Some(e) if e.dir => None,
        // One that was unlinked (a memfd) has no path left: a dup too.
        _ if matches!(kind, Some(task::FdKind::File { .. })) => {
            real_path(path).ok().and_then(|p| fs::stat(&p)).is_none().then_some(fd)
        }
        _ if kind.is_some() || task::fd_path(fd).is_some() => Some(fd),
        _ => None,
    }
}

/// The task's absolute view of `path` (what the fd table records).
fn view_path(path: &str) -> String {
    let mut b = alloc::vec![0u8; MAX_PATH];
    match fs::resolve_user_path_virtual(path, &mut b) {
        Some(n) => String::from(core::str::from_utf8(&b[..n]).unwrap_or(path)),
        None => String::from(path),
    }
}

/// The VFS path behind `path` (cwd, chroot and symlinks applied).
fn real_path(path: &str) -> R2<String> {
    user::resolve_copied_path(path).map_err(|e| unresolved(path, e))
}

/// A file of the kernel's that the layer answers a call from (`/proc/meminfo`
/// for `sysinfo`), as the process names it: through its namespace, where a
/// root's `/proc` is the launcher's bind of the system's (the layer's own
/// reads are confined to the namespace like the process's: by the kernel
/// path, a root has no `/proc/meminfo`, and `sysinfo` said no memory at
/// all, which JavaScriptCore took for a heap budget of 0 bytes and
/// collected on every allocation, `docs/linux-compat.md`). The kernel path
/// itself when the namespace has no name for it.
fn kernel_file(path: &str) -> String {
    real_path(path).unwrap_or_else(|_| String::from(path))
}

/// Like [`real_path`], but a symlink in the last component is not followed.
fn real_path_nofollow(path: &str) -> R2<String> {
    user::resolve_copied_path_nofollow(path).map_err(|e| unresolved(path, e))
}

/// Why `path` did not resolve, given the kernel's `e`: `ENAMETOOLONG` for
/// one too long, `ENOTDIR` for `FILE/` (a trailing slash resolves to
/// directories only: the path without it does), else `ENOENT`.
fn unresolved(path: &str, e: usize) -> usize {
    let trimmed = path.trim_end_matches('/');
    if e == ENAMETOOLONG {
        ENAMETOOLONG
    } else if trimmed.len() < path.len() && !trimmed.is_empty() && user::resolve_copied_path(trimmed).is_ok() {
        ENOTDIR
    } else {
        ENOENT
    }
}

// ---- files ----------------------------------------------------------------

/// A non-blocking pipe end, event fd or terminal that would block (bits:
/// readable 1, writable 2).
fn would_block(fd: usize, ready: u32) -> bool {
    files::nonblock(fd) && task::fd_poll_bits(fd).is_some_and(|b| b & ready == 0)
}

pub fn read(fd: usize, buf: usize, len: usize) -> R {
    let io = || native(user::sys_read(fd, buf, len), EBADF);
    if would_block(fd, 1) {
        return Err(EAGAIN);
    }
    if files::sigfd(fd) {
        return signalfd_read(fd, buf, len);
    }
    match files::get(fd) {
        Some(e) if e.dir => Err(EISDIR),
        Some(e) if e.sock.is_some() => net::recv(fd, false, io),
        _ => io(),
    }
}

pub fn write(fd: usize, buf: usize, len: usize) -> R {
    write_msg(fd, buf, len, 0)
}

/// `write`, with a `send`'s `MSG_*` flags for a socket (`MSG_NOSIGNAL`).
pub fn write_msg(fd: usize, buf: usize, len: usize, msg_flags: usize) -> R {
    let io = || native(task::fd_write(fd, buf, len), EBADF);
    if would_block(fd, 2) {
        return Err(EAGAIN);
    }
    if net::record_too_big(fd, len) {
        return Err(EMSGSIZE);
    }
    if is_socket(fd) { net::send(fd, msg_flags, io) } else { io() }
}

fn is_socket(fd: usize) -> bool {
    files::get(fd).is_some_and(|e| e.sock.is_some())
}

/// readv / writev: one native call per `iovec`, stopping at a short one.
pub fn rw_vec(fd: usize, iov: usize, cnt: usize, write: bool) -> R {
    rw_vec_msg(fd, iov, cnt, write, 0)
}

/// [`rw_vec`] with a `sendmsg`'s `MSG_*` flags for a socket (`MSG_NOSIGNAL`).
pub fn rw_vec_msg(fd: usize, iov: usize, cnt: usize, write: bool, msg_flags: usize) -> R {
    if cnt > 1024 {
        return Err(EINVAL);
    }
    // A record socket's `iovec`s make one record.
    if let Some(r) = super::net::record_rw(fd, iov, cnt, write, msg_flags) {
        return r;
    }
    let io = || {
        let mut total = 0usize;
        for i in 0..cnt {
            let base = get_u64(iov + i * 16)? as usize;
            let len = get_u64(iov + i * 16 + 8)? as usize;
            if len == 0 {
                continue;
            }
            let r = if write { task::fd_write(fd, base, len) } else { user::sys_read(fd, base, len) };
            if native_failed(r) {
                return if total > 0 { Ok(total) } else { native(r, EBADF) };
            }
            total += r;
            if r < len {
                break;
            }
        }
        Ok(total)
    };
    match (is_socket(fd), write) {
        (true, true) => net::send(fd, msg_flags, io),
        (true, false) => net::recv(fd, false, io),
        (false, _) => io(),
    }
}

pub fn openat(dirfd: usize, path: usize, flags: usize) -> R {
    const O_ACCMODE: usize = 3;
    const O_CREAT: usize = 0o100;
    const O_NONBLOCK: usize = 0o4000;
    let p = pty_alias(path_at(dirfd, path)?);
    if let Some(fd) = self_fd_dup(&p) {
        let new = dup(fd, 0)?;
        files::set_cloexec(new, flags & O_CLOEXEC != 0);
        return Ok(new);
    }
    if p == "/proc/meminfo" && flags & (O_ACCMODE | O_CREAT) == 0 {
        return meminfo_open(flags & O_CLOEXEC != 0);
    }
    if flags & O_NOFOLLOW != 0
        && fs::stat(&real_path_nofollow(&p)?).is_some_and(|s| s.mode & fs::S_IFMT == 0o120000)
    {
        return Err(ELOOP);
    }
    let real = real_path(&p)?;
    let st = fs::stat(&real);
    if st.as_ref().is_some_and(|s| s.mode & fs::S_IFMT == 0o040000) {
        if flags & O_ACCMODE != 0 {
            return Err(EISDIR);
        }
        // The native fd is the directory itself (opened read-only);
        // getdents64 is served from the path table.
        let fd = native(user::open_path(&p, 0), EMFILE)?;
        files::set(fd, view_path(&p), true);
        files::set_cloexec(fd, flags & O_CLOEXEC != 0);
        return Ok(fd);
    }
    if flags & O_DIRECTORY != 0 {
        return Err(if st.is_some() { ENOTDIR } else { ENOENT });
    }
    if flags & O_CREAT == 0 && st.is_none() {
        return Err(ENOENT);
    }
    // `O_EXCL` is the native one: the name is checked and created in one
    // step (`EEXIST` when it is taken).
    let native_flags = flags & !(O_LARGEFILE | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    let fd = native(user::open_path(&p, native_flags), ENOENT)?;
    files::set(fd, view_path(&p), false);
    files::set_cloexec(fd, flags & O_CLOEXEC != 0);
    files::set_nonblock(fd, flags & O_NONBLOCK != 0);
    Ok(fd)
}

/// The Linux names of the ptys, for musl's `openpty` and `ptsname`:
/// `/dev/ptmx` is `/dev/pts/clone`, `/dev/pts/N` the pair's `data`
/// (docs/tty.md).
fn pty_alias(path: String) -> String {
    if path == "/dev/ptmx" {
        return String::from("/dev/pts/clone");
    }
    match path.strip_prefix("/dev/pts/") {
        Some(n) if !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()) => {
            alloc::format!("{path}/data")
        }
        _ => path,
    }
}

pub fn close(fd: usize) -> R {
    files::remove(fd);
    if task::fd_close(fd) { Ok(0) } else { Err(EBADF) }
}

/// `ftruncate(fd, len)`: the native one, on a file opened for writing.
pub fn ftruncate(fd: usize, len: usize) -> R {
    files::get(fd).filter(|e| !e.dir && e.sock.is_none()).ok_or(EINVAL)?;
    native(user::sys_ftruncate(fd, len), EINVAL)
}

pub fn truncate(path: usize, len: usize) -> R {
    const O_WRONLY: usize = 1;
    let fd = openat(AT_FDCWD, path, O_WRONLY)?;
    let r = ftruncate(fd, len);
    close(fd).ok();
    r
}

/// `madvise`: `MADV_DONTNEED` drops the pages (they read as zero, or as
/// the file, next time: allocators count on it); other advice is ignored.
pub fn madvise(addr: usize, len: usize, advice: usize) -> R {
    const MADV_DONTNEED: usize = 4;
    if advice == MADV_DONTNEED && !task::mmap_discard(addr, len) {
        return Err(EINVAL);
    }
    Ok(0)
}

/// `fallocate(fd, mode, offset, len)`: mode 0 (what `posix_fallocate`
/// asks) makes the file at least `offset + len` long, as an `ftruncate`
/// would; the blocks are not reserved ahead (a full disk shows at the
/// write). The other modes (keep the size, punch a hole, ...) are
/// `EOPNOTSUPP`, which callers take as a filesystem without them: Firefox
/// sizes its shared memory with `ftruncate` then.
pub fn fallocate(fd: usize, mode: usize, offset: usize, len: usize) -> R {
    if mode != 0 {
        return Err(EOPNOTSUPP);
    }
    let end = offset.checked_add(len).filter(|_| len != 0 && (offset as isize) >= 0).ok_or(EINVAL)?;
    match task::fd_kind(fd).ok_or(EBADF)? {
        task::FdKind::File { size } if end > size => ftruncate(fd, end),
        task::FdKind::File { .. } => Ok(0),
        _ => Err(ESPIPE),
    }
}

/// `mremap(old, old_size, new_size, flags)`: a shrink lets go of the end
/// and keeps the address. A mapping cannot grow (`ENOMEM`, the answer of a
/// kernel that finds no room, issue #421): musl's `realloc`, the main user,
/// then allocates anew and copies. A range that is not mapped is `EFAULT`,
/// as on Linux: musl's `pthread_getattr_np` measures the main thread's
/// stack by growing one page after another below it until that answer.
pub fn mremap(old: usize, old_size: usize, new_size: usize) -> R {
    const PAGE: usize = 4096;
    if old % PAGE != 0 || new_size == 0 {
        return Err(EINVAL);
    }
    let page_end = |size: usize| size.checked_add(PAGE - 1).map(|end| end & !(PAGE - 1)).ok_or(EINVAL);
    let (old_end, new_end) = (page_end(old_size)?, page_end(new_size)?);
    if !task::user_mapped(old, old_end) {
        return Err(EFAULT);
    }
    if new_end > old_end {
        return Err(ENOMEM);
    }
    if new_end < old_end {
        native(user::sys_munmap(old + new_end, old_end - new_end), EFAULT)?;
    }
    Ok(old)
}

/// `getresuid` / `getresgid`: every id is 0, as `getuid` and friends say
/// (what a process may do is the policy's, `docs/security.md`).
pub fn getresid(r: usize, e: usize, s: usize) -> R {
    for p in [r, e, s] {
        put(p, &0u32.to_le_bytes())?;
    }
    Ok(0)
}

/// `prctl`: a thread's name and an anonymous mapping's (`PR_SET_VMA`) are
/// accepted and not kept; dumpable reads as set. The parent-death signal
/// is the process's (Linux ties it to the parent thread): sent when its
/// parent process ends, kept across exec, not inherited by a fork; a
/// signal the core has not (a real-time one) is `EINVAL`. No-new-privileges is
/// always so: nothing on myos gains privileges by exec (no setuid
/// programs), so setting it is accepted and it reads as set. Any other
/// option is `EINVAL`, a kernel's answer for one it does not have
/// (seccomp included, which sandboxes probe for).
pub fn prctl(option: usize, arg: usize) -> R {
    const PR_SET_PDEATHSIG: usize = 1;
    const PR_GET_PDEATHSIG: usize = 2;
    const PR_GET_DUMPABLE: usize = 3;
    const PR_SET_DUMPABLE: usize = 4;
    const PR_SET_NAME: usize = 15;
    const PR_SET_NO_NEW_PRIVS: usize = 38;
    const PR_GET_NO_NEW_PRIVS: usize = 39;
    const PR_SET_VMA: usize = 0x5356_4d41;
    match option {
        PR_SET_NAME | PR_SET_VMA | PR_SET_DUMPABLE | PR_SET_NO_NEW_PRIVS => Ok(0),
        PR_SET_PDEATHSIG => {
            let sig = if arg == 0 { 0 } else { sig_from_linux(arg) };
            if sig == 0 && arg != 0 {
                return Err(EINVAL);
            }
            task::set_pdeath_signal(sig);
            Ok(0)
        }
        PR_GET_PDEATHSIG => {
            let sig = sig_to_linux(task::pdeath_signal()) as u32;
            put(arg, &sig.to_le_bytes()).map(|_| 0)
        }
        PR_GET_DUMPABLE | PR_GET_NO_NEW_PRIVS => Ok(1),
        _ => Err(EINVAL),
    }
}

/// `unshare`: nothing to unshare (`0`) is done; namespaces are `EINVAL`,
/// a kernel's answer when it has none (sandboxes such as bubblewrap then
/// say so and their callers run without them), and so is unsharing what
/// the process shares with others.
pub fn unshare(flags: usize) -> R {
    if flags == 0 { Ok(0) } else { Err(EINVAL) }
}

/// `capget`: no capabilities, the answer for a process without them. The
/// header's version decides how many data structs there are (one for
/// v1, two for v2 and v3); an unknown version gets the one the kernel
/// prefers written back and `EINVAL`, as Linux does.
pub fn capget(header: usize, data: usize) -> R {
    const V1: u32 = 0x1998_0330;
    const V2: u32 = 0x2007_1026;
    const V3: u32 = 0x2008_0522;
    let mut h = [0u8; 4];
    get(header, &mut h)?;
    let structs = match u32::from_le_bytes(h) {
        V1 => 1,
        V2 | V3 => 2,
        _ => {
            put(header, &V3.to_le_bytes())?;
            return Err(EINVAL);
        }
    };
    if data != 0 {
        // Each: effective, permitted, inheritable, 32 bits apiece.
        put(data, &[0u8; 24][..12 * structs])?;
    }
    Ok(0)
}

/// `capset`: dropping capabilities the process does not have is all it
/// may do; granting any is `EPERM`.
pub fn capset(header: usize, data: usize) -> R {
    let mut h = [0u8; 4];
    get(header, &mut h)?;
    let mut d = [0u8; 24];
    get(data, &mut d[..12])?;
    if u32::from_le_bytes(h) != 0x1998_0330 {
        get(data, &mut d)?;
    }
    if d.iter().any(|&b| b != 0) {
        return Err(EPERM);
    }
    Ok(0)
}

/// `fsync`, `fdatasync`, `fchmod`, `fchown`: done once `fd` is valid.
/// myos keeps no owners or permission bits, and ext2 writes a file's
/// cached blocks back when its last fd closes.
pub fn fd_noop(fd: usize) -> R {
    task::fd_kind(fd).map(|_| 0).ok_or(EBADF)
}

/// `chmod`, `chown` and their `at` forms: done once the file exists.
/// `chmod`, `chown` and their `at` forms: nothing to do, once the path
/// is there. `flags` is the `at` form's; `AT_SYMLINK_NOFOLLOW` (and
/// `lchown`) names the link itself, which may dangle: apk sets a `.so.N`
/// link's owner before it unpacks the library behind it.
pub fn path_noop(dirfd: usize, path: usize, flags: usize) -> R {
    let p = path_at(dirfd, path)?;
    let real = if flags & AT_SYMLINK_NOFOLLOW != 0 { real_path_nofollow(&p)? } else { real_path(&p)? };
    fs::stat(&real).map(|_| 0).ok_or(ENOENT)
}

fn put_stat(buf: usize, st: &fs::StatInfo) -> R {
    let b = super::arch::stat_bytes(st.mode, st.size as u64, st.ino as u64, st.nlink as u64, st.dev as u64, st.atime, st.mtime);
    put(buf, &b)?;
    Ok(0)
}

pub fn fstatat(dirfd: usize, path: usize, buf: usize, flags: usize) -> R {
    if flags & AT_EMPTY_PATH != 0 && user_cstr(path, MAX_PATH).is_ok_and(|p| p.is_empty()) {
        return fstat(dirfd, buf);
    }
    let p = path_at(dirfd, path)?;
    if let Some(fd) = self_fd_dup(&p).filter(|_| flags & AT_SYMLINK_NOFOLLOW == 0) {
        return fstat(fd, buf);
    }
    let real = if flags & AT_SYMLINK_NOFOLLOW != 0 { real_path_nofollow(&p)? } else { real_path(&p)? };
    let st = fs::stat(&real).ok_or(ENOENT)?;
    put_stat(buf, &st)
}

/// `struct statfs`, the same on the three 64-bit arches: `f_type`,
/// `f_bsize`, `f_blocks`, `f_bfree`, `f_bavail`, `f_files`, `f_ffree`,
/// `f_fsid`, `f_namelen`, `f_frsize`, `f_flags` and four spare words. No
/// filesystem magic in `f_type` (0): what musl's `statvfs` returns does not
/// use it.
fn put_statfs(buf: usize, st: &myos_abi::VfsStatFs) -> R {
    const ST_VALID: u64 = 0x20;
    let words = [0, st.bsize, st.blocks, st.bfree, st.bavail, st.files, st.ffree, 0, st.namemax, st.bsize, ST_VALID, 0, 0, 0, 0];
    let mut b = [0u8; 120];
    for (i, w) in words.iter().enumerate() {
        b[i * 8..i * 8 + 8].copy_from_slice(&w.to_le_bytes());
    }
    put(buf, &b)?;
    Ok(0)
}

pub fn statfs(path: usize, buf: usize) -> R {
    let real = real_path(&path_at(AT_FDCWD, path)?)?;
    put_statfs(buf, &fs::statfs(&real).ok_or(ENOENT)?)
}

/// `fstatfs`: a socket, terminal or pipe is on no filesystem that holds
/// blocks.
pub fn fstatfs(fd: usize, buf: usize) -> R {
    if let Some(e) = files::get(fd) {
        if let Some(st) = fs::statfs(&real_path(&e.path)?) {
            return put_statfs(buf, &st);
        }
    }
    if !is_socket(fd) {
        task::fd_kind(fd).ok_or(EBADF)?;
    }
    put_statfs(buf, &myos_abi::VfsStatFs { bsize: 4096, namemax: 255, ..Default::default() })
}

pub fn fstat(fd: usize, buf: usize) -> R {
    if is_socket(fd) {
        put(buf, &super::arch::stat_bytes(0o140777, 0, fd as u64 + 1, 1, 0, 0, 0))?;
        return Ok(0);
    }
    if let Some(e) = files::get(fd) {
        if let Some(st) = fs::stat(&real_path(&e.path)?) {
            return put_stat(buf, &st);
        }
    }
    let kind = task::fd_kind(fd).ok_or(EBADF)?;
    // A terminal the layer did not open (an inherited fd 0): the node
    // /proc/self/fd/N leads to, as `stat` of its target sees it (in a root
    // too, where the system's /dev is a bind), so that musl's `ttyname`
    // finds the two the same.
    if matches!(kind, task::FdKind::Tty) {
        let st = real_path(&alloc::format!("/proc/self/fd/{fd}")).ok().and_then(|p| fs::stat(&p));
        if let Some(st) = st {
            return put_stat(buf, &st);
        }
    }
    let (mode, size) = match kind {
        task::FdKind::Tty => (0o020620, 0),
        task::FdKind::Pipe => (0o010600, 0),
        task::FdKind::File { size } => (0o100644, size as u64),
    };
    put(buf, &super::arch::stat_bytes(mode, size, fd as u64 + 1, 1, 0, 0, 0))?;
    Ok(0)
}

/// `utimensat`'s `tv_nsec` values: now, or leave the time as it is.
const UTIME_NOW: u64 = (1 << 30) - 1;
const UTIME_OMIT: u64 = (1 << 30) - 2;

/// The two times at user `ptr` (two `{seconds, sub}` pairs, the second word
/// nanoseconds or microseconds; `nsec` says which encodes
/// `UTIME_NOW`/`UTIME_OMIT`), as seconds or `MYOS_TIME_OMIT`; null: now.
fn user_times(ptr: usize, nsec: bool) -> R2<(u64, u64)> {
    let now = now_us() / 1_000_000;
    if ptr == 0 {
        return Ok((now, now));
    }
    let mut b = [0u8; 32];
    get(ptr, &mut b)?;
    let word = |i: usize| u64::from_le_bytes(b[i * 8..i * 8 + 8].try_into().unwrap());
    let one = |sec: u64, sub: u64| match sub {
        UTIME_NOW if nsec => Ok(now),
        UTIME_OMIT if nsec => Ok(myos_abi::MYOS_TIME_OMIT),
        _ if (sec as i64) < 0 => Err(EINVAL),
        _ => Ok(sec),
    };
    Ok((one(word(0), word(1))?, one(word(2), word(3))?))
}

/// `utimensat`; a null `path` is `futimens(dirfd)`.
pub fn utimensat(dirfd: usize, path: usize, times: usize, flags: usize) -> R {
    let real = if path == 0 {
        real_path(&files::get(dirfd).ok_or(EBADF)?.path)?
    } else {
        let p = path_at(dirfd, path)?;
        if flags & AT_SYMLINK_NOFOLLOW != 0 { real_path_nofollow(&p)? } else { real_path(&p)? }
    };
    let (atime, mtime) = user_times(times, true)?;
    fs::stat(&real).ok_or(ENOENT)?;
    if fs::set_times(&real, atime, mtime) { Ok(0) } else { Err(EROFS) }
}

/// `utimes` (x86_64): `struct timeval` times.
pub fn utimes(path: usize, times: usize) -> R {
    let real = real_path(&path_at(AT_FDCWD, path)?)?;
    let (atime, mtime) = user_times(times, false)?;
    fs::stat(&real).ok_or(ENOENT)?;
    if fs::set_times(&real, atime, mtime) { Ok(0) } else { Err(EROFS) }
}

pub fn lseek(fd: usize, off: usize, whence: usize) -> R {
    if files::get(fd).is_some_and(|e| e.dir) {
        if off == 0 && whence == 0 {
            files::set_pos(fd, 0);
            return Ok(0);
        }
        return Err(EINVAL);
    }
    native(user::sys_lseek(fd, off, whence), ESPIPE)
}

pub fn getdents64(fd: usize, buf: usize, count: usize) -> R {
    let e = match files::get(fd) {
        Some(e) if e.dir => e,
        Some(_) => return Err(ENOTDIR),
        None => return Err(if task::fd_kind(fd).is_some() { ENOTDIR } else { EBADF }),
    };
    let real = real_path(&e.path)?;
    let names = match e.listing {
        Some(names) if e.pos > 0 => names,
        _ => {
            let names = alloc::sync::Arc::new(dir_names(&real));
            files::set_listing(fd, names.clone());
            names
        }
    };
    let mut out = Vec::new();
    let mut pos = e.pos;
    for (i, name) in names.iter().enumerate().skip(e.pos) {
        let ty = if i < 2 {
            DT_DIR
        } else {
            let child = join(&real, core::str::from_utf8(name).unwrap_or(""));
            fs::stat(&child).map_or(DT_UNKNOWN, |s| dtype(s.mode))
        };
        if !push_dirent(&mut out, count, i as u64 + 1, i as u64 + 1, ty, name) {
            if out.is_empty() {
                return Err(EINVAL);
            }
            break;
        }
        pos = i + 1;
    }
    files::set_pos(fd, pos);
    if !out.is_empty() {
        put(buf, &out)?;
    }
    Ok(out.len())
}

/// A directory's names, `.` and `..` first, all of them: the listing buffer
/// grows until the names leave room for one more (the VFS stops at a whole
/// name short of a full buffer), up to [`LIST_MAX`].
fn dir_names(real: &str) -> Vec<Vec<u8>> {
    const NAME_MAX: usize = 255;
    const LIST_MAX: usize = 4 << 20;
    let mut cap = 4096;
    let (list, n) = loop {
        let mut list = alloc::vec![0u8; cap];
        let n = fs::listdir(real, &mut list);
        if n + NAME_MAX + 1 < cap || cap >= LIST_MAX {
            break (list, n);
        }
        cap *= 2;
    };
    [&b"."[..], &b".."[..]]
        .into_iter()
        .chain(list[..n].split(|&b| b == b'\n').filter(|s| !s.is_empty()))
        .map(Vec::from)
        .collect()
}

/// `FIONBIO`, `FIOCLEX` / `FIONCLEX`; the terminal requests from the
/// terminal's ctl text (`tty`, docs/tty.md). myos has no ioctl of its own:
/// anything else is `ENOTTY`.
pub fn ioctl(fd: usize, req: usize, arg: usize) -> R {
    use super::tty;
    const FIONBIO: usize = 0x5421;
    const FIONCLEX: usize = 0x5450;
    const FIOCLEX: usize = 0x5451;
    match req {
        FIONBIO => {
            let mut on = [0u8; 4];
            get(arg, &mut on)?;
            set_nonblock(fd, on != [0; 4]);
            Ok(0)
        }
        FIOCLEX | FIONCLEX => {
            files::set_cloexec(fd, req == FIOCLEX);
            Ok(0)
        }
        tty::TCGETS => put(arg, &tty::termios(fd)?).map(|_| 0),
        tty::TCSETS | tty::TCSETSW | tty::TCSETSF => {
            let mut t = [0u8; tty::TERMIOS_LEN];
            get(arg, &mut t)?;
            tty::set_termios(fd, &t)
        }
        tty::TCFLSH => tty::flush(fd, arg),
        tty::TIOCSCTTY => tty::set_ctty(fd),
        tty::TIOCGWINSZ => put(arg, &tty::winsize(fd)?).map(|_| 0),
        tty::TIOCSWINSZ => {
            let mut w = [0u8; 8];
            get(arg, &mut w)?;
            tty::set_winsize(fd, &w)
        }
        tty::TIOCGPTN => put(arg, &tty::pty_index(fd)?.to_ne_bytes()).map(|_| 0),
        tty::TIOCSPTLCK => tty::pty_index(fd).map(|_| 0),
        _ => Err(ENOTTY),
    }
}

pub fn faccessat(dirfd: usize, path: usize) -> R {
    let p = path_at(dirfd, path)?;
    if self_fd_dup(&p).is_some() {
        return Ok(0);
    }
    let real = real_path(&p)?;
    fs::stat(&real).map(|_| 0).ok_or(ENOENT)
}

pub fn pipe2(fds: usize, flags: usize) -> R {
    let (r, w) = task::pipe_open().ok_or(EMFILE)?;
    for fd in [r, w] {
        files::remove(fd);
        files::set_cloexec(fd, flags & O_CLOEXEC != 0);
        files::set_nonblock(fd, flags & O_NONBLOCK != 0);
    }
    let mut b = [0u8; 8];
    b[..4].copy_from_slice(&(r as i32).to_le_bytes());
    b[4..].copy_from_slice(&(w as i32).to_le_bytes());
    put(fds, &b)?;
    Ok(0)
}

// ---- event counters and timers (docs/events.md) ---------------------------

/// `/dev/<kind>`'s VFS path. `/dev` is the system's, also inside a
/// `linux --root` chroot (a bind): the objects' `ctl` and `status` are
/// reached by VFS path, as `/net`'s conversations are.
fn evfd_root(kind: &str) -> R2<String> {
    user::resolve_copied_path(&alloc::format!("/dev/{kind}")).map_err(|_| ENOMEM)
}

/// An fd on a new object of `kind` (its `data`: opening `/dev/<kind>/clone`
/// makes it), with the `O_CLOEXEC` and `O_NONBLOCK` of `flags`, and its
/// directory's VFS path.
fn evfd_open(kind: &str, flags: usize) -> R2<(usize, String)> {
    let fd = native(user::open_path(&alloc::format!("/dev/{kind}/clone"), 2), EMFILE)?;
    files::remove(fd);
    let dir = match evfd_dir(fd, kind) {
        Ok(dir) => dir,
        Err(e) => {
            close(fd).ok();
            return Err(e);
        }
    };
    files::set_cloexec(fd, flags & O_CLOEXEC != 0);
    files::set_nonblock(fd, flags & O_NONBLOCK != 0);
    Ok((fd, dir))
}

/// The directory (`/dev/<kind>/N`, VFS path) of the object `fd` is open on.
fn evfd_dir(fd: usize, kind: &str) -> R2<String> {
    let path = task::fd_path(fd).ok_or(EBADF)?;
    let prefix = alloc::format!("/dev/{kind}/");
    let id = core::str::from_utf8(&path)
        .ok()
        .and_then(|p| p.strip_prefix(prefix.as_str())?.strip_suffix("/data"))
        .ok_or(EINVAL)?;
    Ok(alloc::format!("{}/{id}", evfd_root(kind)?))
}

/// `eventfd2(initval, flags)`: an fd on a kernel event counter. The
/// semaphore mode and the initial value are commands on its `ctl`.
pub fn eventfd2(init: usize, flags: usize) -> R {
    const EFD_SEMAPHORE: usize = 1;
    if flags & !(EFD_SEMAPHORE | O_CLOEXEC | O_NONBLOCK) != 0 {
        return Err(EINVAL);
    }
    let (fd, dir) = evfd_open("event", flags)?;
    let ctl = alloc::format!("{dir}/ctl");
    let init = init as u32;
    let ok = (flags & EFD_SEMAPHORE == 0 || fs::write(&ctl, 0, b"semaphore").is_some())
        && (init == 0 || fs::write(&ctl, 0, alloc::format!("add {init}").as_bytes()).is_some());
    if !ok {
        close(fd).ok();
        return Err(EINVAL);
    }
    Ok(fd)
}

/// The timers (their directories) created on the wall clock, whose
/// absolute times `timerfd_settime` takes as times of day; the others are
/// on the monotonic clock.
static WALL_TIMERS: Mutex<Vec<String>> = Mutex::new(Vec::new());

/// `timerfd_create(clockid, flags)`: an fd on a kernel timer, on the wall
/// or the monotonic clock (kept for `TFD_TIMER_ABSTIME`).
pub fn timerfd_create(clockid: usize, flags: usize) -> R {
    let wall = match clock(clockid) {
        Ok(Clock::Wall) => true,
        Ok(Clock::Monotonic) => false,
        _ => return Err(EINVAL),
    };
    if flags & !(O_CLOEXEC | O_NONBLOCK) != 0 {
        return Err(EINVAL);
    }
    let (fd, dir) = evfd_open("timer", flags)?;
    let mut walls = WALL_TIMERS.lock();
    walls.retain(|d| *d != dir);
    if wall {
        walls.push(dir);
    }
    Ok(fd)
}

/// The `struct timespec` at `ts` in nanoseconds; `EINVAL` for one Linux
/// refuses (negative, or a nanosecond field of a second or more).
fn timespec_ns(ts: usize) -> R2<u64> {
    let sec = get_u64(ts)?;
    let nsec = get_u64(ts + 8)?;
    if (sec as i64) < 0 || nsec >= 1_000_000_000 {
        return Err(EINVAL);
    }
    Ok(sec.saturating_mul(1_000_000_000).saturating_add(nsec))
}

/// Timer `dir`'s `status`: nanoseconds until its next expiry and between
/// expiries (both 0: disarmed).
fn timer_status(dir: &str) -> R2<(u64, u64)> {
    let mut b = [0u8; 64];
    let n = fs::read(&alloc::format!("{dir}/status"), 0, &mut b).ok_or(EBADF)?;
    let text = core::str::from_utf8(&b[..n]).map_err(|_| EIO)?;
    let mut words = text.split_ascii_whitespace();
    match words.next() {
        Some("armed") => {
            let mut ns = || words.next().and_then(|w| w.parse().ok()).ok_or(EIO);
            Ok((ns()?, ns()?))
        }
        Some("disarmed") => Ok((0, 0)),
        _ => Err(EIO),
    }
}

/// `(left, interval)` as the `struct itimerspec` at `ptr` (interval first).
fn put_itimerspec(ptr: usize, (left, interval): (u64, u64)) -> R2<()> {
    let mut b = [0u8; 32];
    for (i, ns) in [interval, left].into_iter().enumerate() {
        b[i * 16..i * 16 + 8].copy_from_slice(&(ns / 1_000_000_000).to_le_bytes());
        b[i * 16 + 8..i * 16 + 16].copy_from_slice(&(ns % 1_000_000_000).to_le_bytes());
    }
    put(ptr, &b)
}

/// `timerfd_settime(fd, flags, new, old)`: an `arm` or `disarm` on the
/// timer's `ctl`. An absolute value (`TFD_TIMER_ABSTIME`) is on the timer's
/// clock (`abs`, and `realtime` for the wall clock).
pub fn timerfd_settime(fd: usize, flags: usize, new: usize, old: usize) -> R {
    const TFD_TIMER_ABSTIME: usize = 1;
    if flags & !TFD_TIMER_ABSTIME != 0 {
        return Err(EINVAL);
    }
    let dir = evfd_dir(fd, "timer")?;
    let interval = timespec_ns(new)?;
    let value = timespec_ns(new + 16)?;
    if old != 0 {
        put_itimerspec(old, timer_status(&dir)?)?;
    }
    let cmd = if value == 0 {
        String::from("disarm")
    } else if flags & TFD_TIMER_ABSTIME == 0 {
        alloc::format!("arm {value} {interval}")
    } else if WALL_TIMERS.lock().contains(&dir) {
        alloc::format!("arm {value} {interval} abs realtime")
    } else {
        alloc::format!("arm {value} {interval} abs")
    };
    fs::write(&alloc::format!("{dir}/ctl"), 0, cmd.as_bytes()).ok_or(EINVAL)?;
    Ok(0)
}

pub fn timerfd_gettime(fd: usize, cur: usize) -> R {
    let dir = evfd_dir(fd, "timer")?;
    put_itimerspec(cur, timer_status(&dir)?)?;
    Ok(0)
}

// ---- interval and POSIX timers: signals on time (docs/linux-compat.md) -----

/// The process's `ITIMER_REAL`, the kernel's (`SIGALRM`; kept across
/// exec). `ITIMER_VIRTUAL` and `ITIMER_PROF` count CPU time, which no
/// timer does here: `EINVAL`.
const ITIMER_REAL: usize = 0;

/// The `struct timeval` at `tv` in nanoseconds; `EINVAL` for one Linux
/// refuses.
fn timeval_ns(tv: usize) -> R2<u64> {
    let sec = get_u64(tv)?;
    let usec = get_u64(tv + 8)?;
    if (sec as i64) < 0 || usec >= 1_000_000 {
        return Err(EINVAL);
    }
    Ok(sec.saturating_mul(1_000_000_000).saturating_add(usec * 1000))
}

/// `(left, interval)` as the `struct itimerval` at `ptr` (interval first),
/// a time left rounded up to a microsecond so it does not read as disarmed.
fn put_itimerval(ptr: usize, (left, interval): (u64, u64)) -> R2<()> {
    let mut b = [0u8; 32];
    for (i, us) in [interval / 1000, left.div_ceil(1000)].into_iter().enumerate() {
        b[i * 16..i * 16 + 8].copy_from_slice(&(us / 1_000_000).to_le_bytes());
        b[i * 16 + 8..i * 16 + 16].copy_from_slice(&(us % 1_000_000).to_le_bytes());
    }
    put(ptr, &b)
}

pub fn getitimer(which: usize, cur: usize) -> R {
    if which != ITIMER_REAL {
        return Err(EINVAL);
    }
    put_itimerval(cur, crate::k::api().itimer_swap(None))?;
    Ok(0)
}

pub fn setitimer(which: usize, new: usize, old: usize) -> R {
    if which != ITIMER_REAL {
        return Err(EINVAL);
    }
    let interval = timeval_ns(new)?;
    let value = timeval_ns(new + 16)?;
    let was = crate::k::api().itimer_swap(Some((value, interval)));
    if old != 0 {
        put_itimerval(old, was)?;
    }
    Ok(0)
}

/// `alarm(secs)` (x86_64; the generic table has none, libc uses
/// `setitimer`): `ITIMER_REAL` once in `secs` (0 cancels); the seconds the
/// old one had left, rounded as Linux does (to the nearest, at least 1
/// while one was armed).
#[cfg(target_arch = "x86_64")]
pub fn alarm(secs: usize) -> R {
    let (left, _) = crate::k::api().itimer_swap(Some(((secs as u64).saturating_mul(1_000_000_000), 0)));
    let s = (left + 500_000_000) / 1_000_000_000;
    Ok(if left != 0 { s.max(1) } else { 0 } as usize)
}

/// A POSIX timer's id as userspace sees it: the kernel's, with this bit
/// for one on the wall clock (whose `TIMER_ABSTIME` times are times of
/// day). The kernel keeps no clock: both run on the monotonic one.
const TIMER_WALL: usize = 0x100;

/// The kernel's id of POSIX timer `id` and whether it is on the wall clock.
fn ptimer_id(id: usize) -> R2<(usize, bool)> {
    if id & !(TIMER_WALL | 0xff) != 0 {
        return Err(EINVAL);
    }
    Ok((id & 0xff, id & TIMER_WALL != 0))
}

/// `timer_create(clockid, sevp, idp)`: a timer on the wall or the monotonic
/// clock that signals the process (`SIGEV_SIGNAL`, and with no `sevp`
/// `SIGALRM`), one thread of it (`SIGEV_THREAD_ID`) or nobody
/// (`SIGEV_NONE`). The real-time signals have no native number (issue
/// #738): musl's `SIGEV_THREAD`, which takes one, fails with `EINVAL`.
pub fn timer_create(clockid: usize, sevp: usize, idp: usize) -> R {
    const SIGEV_SIGNAL: u32 = 0;
    const SIGEV_NONE: u32 = 1;
    const SIGEV_THREAD_ID: u32 = 4;
    let wall = match clock(clockid)? {
        Clock::Wall => true,
        Clock::Monotonic => false,
        _ => return Err(EINVAL),
    };
    // `struct sigevent`: `sigev_value` (8 bytes), `sigev_signo`,
    // `sigev_notify`, then the thread id (4 bytes each).
    let (signo, notify, tid) = if sevp == 0 {
        (14, SIGEV_SIGNAL, 0) // SIGALRM
    } else {
        let mut b = [0u8; 12];
        get_bytes(sevp + 8, &mut b)?;
        let word = |i: usize| u32::from_le_bytes(b[i * 4..i * 4 + 4].try_into().unwrap());
        (word(0) as usize, word(1), word(2) as usize)
    };
    let (sig, tid) = match notify {
        SIGEV_NONE => (0, 0),
        SIGEV_SIGNAL | SIGEV_THREAD_ID => {
            let sig = sig_from_linux(signo);
            if sig == 0 {
                return Err(EINVAL);
            }
            if notify == SIGEV_THREAD_ID && tid == 0 {
                return Err(EINVAL);
            }
            (sig, if notify == SIGEV_THREAD_ID { tid } else { 0 })
        }
        _ => return Err(EINVAL),
    };
    let api = crate::k::api();
    let id = api.ptimer_create(sig, tid).map_err(|e| if e == myos_abi::PTIMER_FULL { EAGAIN } else { EINVAL })?;
    let user_id = id | if wall { TIMER_WALL } else { 0 };
    if let Err(e) = put(idp, &(user_id as u32).to_le_bytes()) {
        api.ptimer_delete(id);
        return Err(e);
    }
    Ok(0)
}

/// `timer_settime(id, flags, new, old)`: arm (or with a zero `it_value`
/// disarm) the timer; `TIMER_ABSTIME` takes `it_value` as a time on the
/// timer's clock.
pub fn timer_settime(id: usize, flags: usize, new: usize, old: usize) -> R {
    const TIMER_ABSTIME: usize = 1;
    let (id, wall) = ptimer_id(id)?;
    let interval = timespec_ns(new)?;
    let value = timespec_ns(new + 16)?;
    let at = match (value, flags & TIMER_ABSTIME != 0) {
        (0, _) => 0,
        (_, false) => timespec_deadline(new + 16, None)?,
        (_, true) => timespec_deadline(new + 16, Some(if wall { Clock::Wall } else { Clock::Monotonic }))?,
    };
    let was = crate::k::api().ptimer_set(id, at, interval).ok_or(EINVAL)?;
    if old != 0 {
        put_itimerspec(old, was)?;
    }
    Ok(0)
}

pub fn timer_gettime(id: usize, cur: usize) -> R {
    let (left, every, _) = crate::k::api().ptimer_get(ptimer_id(id)?.0).ok_or(EINVAL)?;
    put_itimerspec(cur, (left, every))?;
    Ok(0)
}

pub fn timer_getoverrun(id: usize) -> R {
    let (_, _, overrun) = crate::k::api().ptimer_get(ptimer_id(id)?.0).ok_or(EINVAL)?;
    Ok(overrun.min(i32::MAX as u32) as usize)
}

pub fn timer_delete(id: usize) -> R {
    if crate::k::api().ptimer_delete(ptimer_id(id)?.0) { Ok(0) } else { Err(EINVAL) }
}

// ---- epoll: wait sets (docs/events.md) --------------------------------------

/// `struct epoll_event`: `events` (u32) then `data` (u64), packed on
/// x86_64 (12 bytes), aligned elsewhere (16).
#[cfg(target_arch = "x86_64")]
const EPOLL_EVENT_SIZE: usize = 12;
#[cfg(not(target_arch = "x86_64"))]
const EPOLL_EVENT_SIZE: usize = 16;
const EPOLL_DATA_OFF: usize = EPOLL_EVENT_SIZE - 8;

const EPOLL_CTL_ADD: usize = 1;
const EPOLL_CTL_DEL: usize = 2;
const EPOLL_CTL_MOD: usize = 3;
const EPOLLIN: u32 = 0x1;
const EPOLLOUT: u32 = 0x4;
const EPOLLET: u32 = 1 << 31;
const EPOLLONESHOT: u32 = 1 << 30;
/// An `epoll_wait` takes this many at most in one go (the rest stay ready).
const EPOLL_MAX_EVENTS: usize = 64;

/// `epoll_create1(flags)`: an fd on a kernel wait set. The fd is kept
/// non-blocking here: `epoll_wait` waits for readiness itself and then
/// takes what is ready, never blocking in the read.
pub fn epoll_create1(flags: usize) -> R {
    if flags & !O_CLOEXEC != 0 {
        return Err(EINVAL);
    }
    let (fd, _) = evfd_open("wait", flags | O_NONBLOCK)?;
    Ok(fd)
}

#[cfg(target_arch = "x86_64")]
pub fn epoll_create(size: usize) -> R {
    if (size as isize) <= 0 {
        return Err(EINVAL);
    }
    epoll_create1(0)
}

/// The `EVENTS` word of a wait set's `ctl` for Linux `events` bits: `in`,
/// `out`, `et`, `oneshot`; what myos lacks (`EPOLLPRI`, `EPOLLRDHUP`,
/// `EPOLLEXCLUSIVE`, ...) is dropped, `EPOLLERR` and `EPOLLHUP` are always
/// reported.
fn epoll_events_word(events: u32) -> String {
    let words = [(EPOLLIN, "in"), (EPOLLOUT, "out"), (EPOLLET, "et"), (EPOLLONESHOT, "oneshot")];
    let text: Vec<&str> = words.iter().filter(|(bit, _)| events & bit != 0).map(|(_, w)| *w).collect();
    if text.is_empty() { String::from("none") } else { text.join(",") }
}

/// Whether the set at `dir` lists `fd` among its members (`status`).
fn epoll_has(dir: &str, fd: usize) -> bool {
    let mut b = alloc::vec![0u8; 16384];
    let n = fs::read(&alloc::format!("{dir}/status"), 0, &mut b).unwrap_or(0);
    let text = core::str::from_utf8(&b[..n]).unwrap_or("");
    text.lines().skip(1).any(|l| l.split_ascii_whitespace().next().and_then(|w| w.parse::<usize>().ok()) == Some(fd))
}

/// `epoll_ctl(epfd, op, fd, event)`: an `add`, `mod` or `del` on the wait
/// set's `ctl`. The kernel refuses without a reason, so the one Linux
/// gives is worked out here: `EBADF` for a closed fd, `EEXIST` for an
/// `add` of a member, `ENOENT` for a `mod` or `del` of a non-member,
/// `ELOOP` for a set added to itself or into a cycle, `EINVAL` otherwise.
pub fn epoll_ctl(epfd: usize, op: usize, fd: usize, event: usize) -> R {
    let dir = evfd_dir(epfd, "wait")?;
    if task::fd_kind(fd).is_none() {
        return Err(EBADF);
    }
    let cmd = match op {
        EPOLL_CTL_ADD | EPOLL_CTL_MOD => {
            let mut b = [0u8; EPOLL_EVENT_SIZE];
            get(event, &mut b)?;
            let events = u32::from_le_bytes(b[..4].try_into().unwrap());
            let cookie = u64::from_le_bytes(b[EPOLL_DATA_OFF..].try_into().unwrap());
            let verb = if op == EPOLL_CTL_ADD { "add" } else { "mod" };
            alloc::format!("{verb} {fd} {} {cookie}", epoll_events_word(events))
        }
        EPOLL_CTL_DEL => alloc::format!("del {fd}"),
        _ => return Err(EINVAL),
    };
    if fs::write(&alloc::format!("{dir}/ctl"), 0, cmd.as_bytes()).is_some() {
        return Ok(0);
    }
    let member = epoll_has(&dir, fd);
    Err(match op {
        EPOLL_CTL_ADD if member => EEXIST,
        // A refused add of a set: the set itself, or a cycle of sets.
        EPOLL_CTL_ADD if evfd_dir(fd, "wait").is_ok() => ELOOP,
        EPOLL_CTL_ADD => EINVAL,
        _ if !member => ENOENT,
        _ => EINVAL,
    })
}

/// `epoll_wait(epfd, events, maxevents, timeout_ms)`: wait for a ready
/// member, then take the ready ones, up to `maxevents`, into the
/// `struct epoll_event`s at `events`.
pub fn epoll_wait(epfd: usize, events: usize, maxevents: usize, timeout_ms: isize) -> R {
    if (maxevents as isize) <= 0 {
        return Err(EINVAL);
    }
    evfd_dir(epfd, "wait")?;
    let max = maxevents.min(EPOLL_MAX_EVENTS);
    if !user::buffer_ok(events, max * EPOLL_EVENT_SIZE) {
        return Err(EFAULT);
    }
    let timeout_us = (timeout_ms >= 0).then(|| timeout_ms as u64 * 1000);
    let mut taken = Vec::new();
    wait_ready(timeout_us, &Cell::new(false), || {
        taken = task::wait_take(epfd, max).ok_or(EINVAL)?;
        Ok(taken.len())
    })?;
    let mut b = alloc::vec![0u8; taken.len() * EPOLL_EVENT_SIZE];
    for (i, (cookie, bits)) in taken.iter().enumerate() {
        let e = &mut b[i * EPOLL_EVENT_SIZE..(i + 1) * EPOLL_EVENT_SIZE];
        e[..4].copy_from_slice(&bits.to_le_bytes());
        e[EPOLL_DATA_OFF..].copy_from_slice(&cookie.to_le_bytes());
    }
    if !b.is_empty() {
        put(events, &b)?;
    }
    Ok(taken.len())
}

/// `epoll_pwait(epfd, events, maxevents, timeout_ms, sigmask)`: the signal
/// mask is not applied, as `ppoll`'s.
pub fn epoll_pwait(epfd: usize, events: usize, maxevents: usize, timeout_ms: isize) -> R {
    epoll_wait(epfd, events, maxevents, timeout_ms)
}

/// `epoll_pwait2(epfd, events, maxevents, timeout, sigmask)`: a `struct
/// timespec` timeout (null: none).
pub fn epoll_pwait2(epfd: usize, events: usize, maxevents: usize, ts: usize) -> R {
    let timeout_ms = timespec_us(ts)?.map_or(-1, |us| us.div_ceil(1000).min(isize::MAX as u64) as isize);
    epoll_wait(epfd, events, maxevents, timeout_ms)
}

// ---- signalfd: signal fds (docs/events.md) ----------------------------------

/// Linux's `struct signalfd_siginfo`.
const SIGINFO_SIZE: usize = 128;
/// The kernel's record: `{u32 signo, u32 code, i32 pid, u32 uid}`.
const SIG_RECORD: usize = 16;

/// `signalfd4(fd, mask, sizemask, flags)`: an fd on a kernel signal fd
/// (`-1`), or a new mask for one. The mask is Linux's 64-bit set; the
/// signals myos has are kept.
pub fn signalfd4(fd: usize, mask: usize, sizemask: usize, flags: usize) -> R {
    if sizemask != 8 || flags & !(O_CLOEXEC | O_NONBLOCK) != 0 {
        return Err(EINVAL);
    }
    let native = super::abi::mask_from_linux(get_u64(mask)?);
    let list: Vec<String> = (1..32).filter(|n| native & (1 << n) != 0).map(|n| alloc::format!("{n}")).collect();
    let cmd = alloc::format!("mask {}", if list.is_empty() { String::from("none") } else { list.join(",") });
    let (fd, dir) = if fd as isize == -1 {
        let (fd, dir) = evfd_open("sig", flags)?;
        files::set_sigfd(fd, true);
        (fd, dir)
    } else {
        (fd, evfd_dir(fd, "sig")?)
    };
    fs::write(&alloc::format!("{dir}/ctl"), 0, cmd.as_bytes()).ok_or(EINVAL)?;
    Ok(fd)
}

/// A read of a signal fd: the kernel's 16-byte records, read into the
/// front of the caller's buffer, become `struct signalfd_siginfo`s (128
/// bytes, `ssi_signo` Linux's number, the rest 0), filled from the back
/// so none is overwritten before it is read.
fn signalfd_read(fd: usize, buf: usize, len: usize) -> R {
    let count = len / SIGINFO_SIZE;
    if count == 0 {
        return Err(EINVAL);
    }
    let n = native(user::sys_read(fd, buf, count * SIG_RECORD), EBADF)?;
    let got = n / SIG_RECORD;
    for i in (0..got).rev() {
        let mut record = [0u8; SIG_RECORD];
        get(buf + i * SIG_RECORD, &mut record)?;
        let signo = u32::from_le_bytes(record[..4].try_into().unwrap());
        let mut info = [0u8; SIGINFO_SIZE];
        info[..4].copy_from_slice(&(super::abi::sig_to_linux(signo) as u32).to_le_bytes());
        // The sender's pid (`ssi_pid`); `ssi_uid` stays 0, as every uid of
        // the layer.
        info[12..16].copy_from_slice(&record[8..12]);
        put(buf + i * SIGINFO_SIZE, &info)?;
    }
    Ok(got * SIGINFO_SIZE)
}

pub fn dup(fd: usize, min: usize) -> R {
    let new = task::fd_dup_min(fd, min).ok_or(EBADF)?;
    files::dup(fd, new);
    Ok(new)
}

pub fn dup3(old: usize, new: usize, same_ok: bool, flags: usize) -> R {
    if old == new {
        return if !same_ok {
            Err(EINVAL)
        } else if task::fd_kind(old).is_some() {
            Ok(new)
        } else {
            Err(EBADF)
        };
    }
    if !task::fd_dup2(old, new) {
        return Err(EBADF);
    }
    files::dup(old, new);
    files::set_cloexec(new, flags & O_CLOEXEC != 0);
    Ok(new)
}

pub fn fcntl(fd: usize, cmd: usize, arg: usize) -> R {
    const F_DUPFD: usize = 0;
    const F_GETFD: usize = 1;
    const F_SETFD: usize = 2;
    const F_GETFL: usize = 3;
    const F_SETFL: usize = 4;
    const F_GETLK: usize = 5;
    const F_SETLK: usize = 6;
    const F_SETLKW: usize = 7;
    const F_OFD_GETLK: usize = 36;
    const F_OFD_SETLK: usize = 37;
    const F_OFD_SETLKW: usize = 38;
    const F_DUPFD_CLOEXEC: usize = 1030;
    const F_SETPIPE_SZ: usize = 1031;
    const F_GETPIPE_SZ: usize = 1032;
    const F_ADD_SEALS: usize = 1033;
    const F_GET_SEALS: usize = 1034;
    if task::fd_kind(fd).is_none() {
        return Err(EBADF);
    }
    const FD_CLOEXEC: usize = 1;
    match cmd {
        F_DUPFD => dup(fd, arg),
        F_DUPFD_CLOEXEC => {
            let new = dup(fd, arg)?;
            files::set_cloexec(new, true);
            Ok(new)
        }
        F_GETFD => Ok(if files::cloexec(fd) { FD_CLOEXEC } else { 0 }),
        F_SETFD => {
            files::set_cloexec(fd, arg & FD_CLOEXEC != 0);
            Ok(0)
        }
        F_SETFL => {
            set_nonblock(fd, arg & O_NONBLOCK != 0);
            Ok(0)
        }
        F_GETFL => {
            let sock = files::get(fd).and_then(|e| e.sock).is_some_and(|s| s.nonblock);
            Ok(2 | if sock || files::nonblock(fd) { O_NONBLOCK } else { 0 }) // O_RDWR
        }
        F_GETLK => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_GET, false),
        F_SETLK => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_SET, false),
        F_SETLKW => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_WAIT, false),
        F_OFD_GETLK => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_GET, true),
        F_OFD_SETLK => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_SET, true),
        F_OFD_SETLKW => record_lock(fd, arg, myos_abi::MYOS_LOCKCTL_WAIT, true),
        F_ADD_SEALS => seals(fd, Some(arg as u32)),
        F_GET_SEALS => seals(fd, None),
        F_GETPIPE_SZ => task::fd_pipe_size(fd).ok_or(EBADF),
        F_SETPIPE_SZ => set_pipe_size(fd, arg as u32),
        _ => Err(EINVAL),
    }
}

/// `F_SETPIPE_SZ`: a pipe has one size here (the kernel's ring, 64 KiB),
/// so this answers as a Linux whose `pipe-max-size` is that, and which
/// rounds every smaller request up to it: the size the pipe has, as
/// `F_GETPIPE_SZ` reports it, or `EPERM` for a larger one (what a program
/// that asks for 1 MiB to go faster expects where it may not have it).
/// `EBADF` for an fd that is not a pipe, and `EINVAL` past 2 GiB, as Linux.
fn set_pipe_size(fd: usize, want: u32) -> R {
    let size = task::fd_pipe_size(fd).ok_or(EBADF)?;
    match want as usize {
        n if n > 1 << 31 => Err(EINVAL),
        n if n > size => Err(EPERM),
        _ => Ok(size),
    }
}

/// The seals added to each memfd (`F_ADD_SEALS`), by its file's name
/// (`memfd:NAME.PID.N`, unique: [`memfd_create`]; an fd another process
/// sent names it under the directory `/dev/shm` is bound to): kept and
/// reported, not enforced (a sealed memfd can still be written; the
/// programs that seal one, such as glycin's image loaders, are the same
/// user's and pass it to each other). The last [`SEALED_MAX`] memfds whose
/// seals were asked about: a memfd does not say when it is gone.
const SEALED_MAX: usize = 256;
static SEALS: myos_abi::Lock<Vec<(String, u32)>> = myos_abi::Lock::new(Vec::new());

/// `F_GET_SEALS` (`add` none) or `F_ADD_SEALS` on `fd`: a memfd's seals
/// after the change; `EINVAL` for any other file, whose seals Linux does
/// not keep either, and `EPERM` once `F_SEAL_SEAL` forbids more.
fn seals(fd: usize, add: Option<u32>) -> R {
    const F_SEAL_SEAL: u32 = 1;
    let path = files::get(fd).map(|e| e.path).ok_or(EINVAL)?;
    let name = path.rsplit('/').next().unwrap_or("");
    // Unlinked at once, it reads as deleted to a process it was sent to.
    let path = String::from(name.strip_suffix(" (deleted)").unwrap_or(name));
    if !path.starts_with("memfd:") {
        return Err(EINVAL);
    }
    let mut seals = SEALS.lock();
    let i = match seals.iter().position(|(p, _)| *p == path) {
        Some(i) => i,
        None => {
            if seals.len() == SEALED_MAX {
                seals.remove(0);
            }
            seals.push((path, 0));
            seals.len() - 1
        }
    };
    if let Some(add) = add {
        if seals[i].1 & F_SEAL_SEAL != 0 {
            return Err(EPERM);
        }
        seals[i].1 |= add;
        return Ok(0);
    }
    Ok(seals[i].1 as usize)
}

/// `O_NONBLOCK` on `fd`: a socket's state, or the flag `read` / `write`
/// honour on a pipe.
fn set_nonblock(fd: usize, on: bool) {
    if !net::set_nonblock(fd, on) {
        files::set_nonblock(fd, on);
    }
}

pub fn getcwd(buf: usize, size: usize) -> R {
    let r = user::sys_getcwd(buf, size);
    // A buffer that holds any path the kernel has failed for another
    // reason (the cwd was removed, or is outside the namespace): ERANGE
    // there would have the caller grow its buffer forever.
    match native_failed(r) {
        false => Ok(r + 1),
        true if size > MAX_PATH => Err(ENOENT),
        true => Err(ERANGE),
    }
}

pub fn chdir(path: usize) -> R {
    native(user::chdir_path(&path_at(AT_FDCWD, path)?), ENOENT)
}

pub fn fchdir(fd: usize) -> R {
    match files::get(fd) {
        Some(e) if e.dir => native(user::chdir_path(&e.path), ENOENT),
        Some(_) => Err(ENOTDIR),
        None => Err(EBADF),
    }
}

pub fn mkdirat(dirfd: usize, path: usize) -> R {
    let real = real_path_nofollow(&path_at(dirfd, path)?)?;
    if fs::stat(&real).is_some() {
        return Err(EEXIST);
    }
    if fs::mkdir(&real) { Ok(0) } else { Err(ENOENT) }
}

pub fn unlinkat(dirfd: usize, path: usize, flags: usize) -> R {
    let real = real_path_nofollow(&path_at(dirfd, path)?)?;
    let st = fs::stat(&real).ok_or(ENOENT)?;
    let is_dir = st.mode & fs::S_IFMT == 0o040000;
    if flags & AT_REMOVEDIR != 0 {
        if !is_dir {
            return Err(ENOTDIR);
        }
        if fs::rmdir(&real) {
            return Ok(0);
        }
        // A directory with entries left, else one the policy keeps (or a
        // mount point).
        let mut one = [0u8; 512];
        return Err(if fs::listdir(&real, &mut one) > 0 { ENOTEMPTY } else { EACCES });
    }
    if is_dir {
        return Err(EISDIR);
    }
    if fs::unlink(&real) { Ok(0) } else { Err(EPERM) }
}

pub fn renameat(olddir: usize, old: usize, newdir: usize, new: usize) -> R {
    let old = real_path_nofollow(&path_at(olddir, old)?)?;
    let new = real_path_nofollow(&path_at(newdir, new)?)?;
    if fs::rename(&old, &new) { Ok(0) } else { Err(ENOENT) }
}

pub fn symlinkat(target: usize, newdir: usize, link: usize) -> R {
    let target = String::from_utf8(user_cstr(target, MAX_PATH)?).map_err(|_| EINVAL)?;
    let link = real_path_nofollow(&path_at(newdir, link)?)?;
    if fs::symlink(&target, &link) { Ok(0) } else { Err(EEXIST) }
}

pub fn readlinkat(dirfd: usize, path: usize, buf: usize, size: usize) -> R {
    let real = real_path_nofollow(&path_at(dirfd, path)?)?;
    let mut tmp = alloc::vec![0u8; MAX_PATH];
    let cap = size.min(tmp.len());
    // Not a symlink is EINVAL, no such file ENOENT (musl's dynamic linker
    // reads /proc/self/exe for an $ORIGIN rpath, and takes ENOENT, which
    // myos gave before it had the link, as "no origin"; any other error
    // fails the library's load).
    let n = fs::readlink(&real, &mut tmp[..cap]).ok_or_else(|| if fs::stat(&real).is_some() { EINVAL } else { ENOENT })?;
    put(buf, &tmp[..n])?;
    Ok(n)
}

// ---- memory ---------------------------------------------------------------

/// Anonymous or file-backed: the native `mmap` (its flag values are
/// Linux's), a private copy of the file or a shared mapping of it.
pub fn mmap(addr: usize, len: usize, prot: usize, flags: usize, fd: usize, off: usize) -> R {
    const MAP_ANONYMOUS: usize = 0x20;
    if flags & MAP_ANONYMOUS == 0 && task::fd_kind(fd).is_none() {
        return Err(EBADF);
    }
    native(user::do_mmap(addr, len, prot, flags, fd as isize, off), ENOMEM)
}

/// `memfd_create(name, flags)`: a file of `/dev/shm` created and unlinked
/// at once (as libgloss's), named after `name`, this process and a
/// counter. Seals are kept, not enforced (`F_ADD_SEALS`, [`seals`]); huge
/// pages are refused.
pub fn memfd_create(name: usize, flags: usize) -> R {
    const MFD_CLOEXEC: usize = 1;
    const MFD_ALLOW_SEALING: usize = 2;
    const O_RDWR: usize = 2;
    const O_CREAT: usize = 0o100;
    const O_EXCL: usize = 0o200;
    if flags & !(MFD_CLOEXEC | MFD_ALLOW_SEALING) != 0 {
        return Err(EINVAL);
    }
    let raw = user_cstr(name, 249)?;
    let name = String::from_utf8(raw).map_err(|_| EINVAL)?;
    if name.contains('/') {
        return Err(EINVAL);
    }
    static SEQ: core::sync::atomic::AtomicUsize = core::sync::atomic::AtomicUsize::new(0);
    for _ in 0..100 {
        let seq = SEQ.fetch_add(1, core::sync::atomic::Ordering::Relaxed);
        let path = alloc::format!("/dev/shm/memfd:{name}.{}.{seq}", task::current_pid());
        let fd = match native(user::open_path(&path, O_RDWR | O_CREAT | O_EXCL), ENOENT) {
            Ok(fd) => fd,
            // Taken: a name of a program of the same pid, from before the
            // counter went round (never, in practice).
            Err(e) if e == EEXIST => continue,
            Err(e) => return Err(e),
        };
        files::set(fd, view_path(&path), false);
        files::set_cloexec(fd, flags & MFD_CLOEXEC != 0);
        if let Ok(real) = real_path_nofollow(&path) {
            fs::unlink(&real);
        }
        return Ok(fd);
    }
    Err(EEXIST)
}

/// `msync`: the native one (the flags are Linux's values too).
pub fn msync(addr: usize, len: usize, flags: usize) -> R {
    const MS_ASYNC: usize = 1;
    const MS_INVALIDATE: usize = 2;
    const MS_SYNC: usize = 4;
    if flags & !(MS_ASYNC | MS_INVALIDATE | MS_SYNC) != 0 || flags & MS_ASYNC != 0 && flags & MS_SYNC != 0 {
        return Err(EINVAL);
    }
    native(user::sys_msync(addr, len, flags), ENOMEM)
}

/// `pread64(fd, buf, count, offset)`: a read at `offset` that leaves the
/// file position alone.
/// `flock`: granted and not kept. myos has no file locks; a lock taken by
/// cargo, SQLite or git against another copy of itself is all this skips.
/// `flock(fd, op)`: the native one (the operations' values are Linux's).
pub fn flock(fd: usize, op: usize) -> R {
    if task::fd_kind(fd).is_none() {
        return Err(EBADF);
    }
    native(user::sys_flock(fd, op), EINVAL)
}

/// `fcntl`'s record locks on the native ones: `arg` is a Linux `struct
/// flock` (`l_type`, `l_whence`, `l_start`, `l_len`, `l_pid`), its start
/// made absolute here. `ofd`: the open file description owns the lock.
fn record_lock(fd: usize, arg: usize, cmd: usize, ofd: bool) -> R {
    const SEEK_CUR: i16 = 1;
    const SEEK_END: i16 = 2;
    let mut raw = [0u8; 32];
    get(arg, &mut raw)?;
    let l_type = i16::from_le_bytes([raw[0], raw[1]]);
    let whence = i16::from_le_bytes([raw[2], raw[3]]);
    let start = i64::from_le_bytes(raw[8..16].try_into().unwrap());
    let len = i64::from_le_bytes(raw[16..24].try_into().unwrap());
    let base = match whence {
        SEEK_CUR => lseek(fd, 0, 1)? as i64,
        SEEK_END => match task::fd_kind(fd) {
            Some(task::FdKind::File { size }) => size as i64,
            _ => return Err(EINVAL),
        },
        _ => 0,
    };
    // A negative length covers the bytes before the start.
    let (start, len) = if len < 0 { (base + start + len, -len) } else { (base + start, len) };
    if start < 0 || !(0..=2).contains(&l_type) {
        return Err(EINVAL);
    }
    let mut lock = myos_abi::MyosLockRange { kind: l_type as u32, _pad: 0, start: start as u64, len: len as u64, pid: 0 };
    let cmd = cmd | if ofd { myos_abi::MYOS_LOCKCTL_OFD } else { 0 };
    native(user::fd_lockctl(fd, cmd, &mut lock), EBADF)?;
    if cmd & !myos_abi::MYOS_LOCKCTL_OFD == myos_abi::MYOS_LOCKCTL_GET {
        raw[0..2].copy_from_slice(&(lock.kind as i16).to_le_bytes());
        raw[2..4].copy_from_slice(&0i16.to_le_bytes());
        raw[8..16].copy_from_slice(&(lock.start as i64).to_le_bytes());
        raw[16..24].copy_from_slice(&(lock.len as i64).to_le_bytes());
        raw[24..28].copy_from_slice(&(lock.pid as i32).to_le_bytes());
        put(arg, &raw)?;
    }
    Ok(0)
}

pub fn pread(fd: usize, buf: usize, count: usize, off: usize) -> R {
    let mut tmp = alloc::vec![0u8; count.min(1 << 20)];
    let n = task::fd_pread(fd, off, &mut tmp).ok_or(ESPIPE)?;
    put(buf, &tmp[..n])?;
    Ok(n)
}

/// Write `data` at `off` of the file at VFS path `real`. The filesystems
/// write no further than the end of a file: a gap before `off` is filled
/// with zeros first, which is what reading the hole would give.
fn write_at(real: &str, off: usize, data: &[u8]) -> R {
    let zeros = [0u8; 4096];
    let mut end = fs::stat(real).ok_or(EBADF)?.size as usize;
    while end < off {
        let n = (off - end).min(zeros.len());
        match fs::write_errno(real, end, &zeros[..n])? {
            0 => return Err(EIO),
            w => end += w,
        }
    }
    fs::write_errno(real, off, data)
}

/// `pwrite64`: the VFS writes at a position by path (the fd's offset stays).
pub fn pwrite(fd: usize, buf: usize, count: usize, off: usize) -> R {
    let path = files::get(fd).filter(|e| !e.dir && e.sock.is_none()).ok_or(ESPIPE)?.path;
    let real = real_path(&path)?;
    let mut tmp = alloc::vec![0u8; count.min(1 << 20)];
    get(buf, &mut tmp)?;
    write_at(&real, off, &tmp)
}

/// `pwritev2` (flags ignored): at offset -1, the fd's own position, as
/// `writev` (a pipe or a socket too: Bun writes a piped stdout so);
/// elsewhere [`pwritev`].
pub fn pwritev2(fd: usize, iov: usize, cnt: usize, off: usize) -> R {
    if off as isize == -1 {
        return rw_vec(fd, iov, cnt, true);
    }
    pwritev(fd, iov, cnt, off)
}

/// `pwritev`: one `pwrite` per buffer.
pub fn pwritev(fd: usize, iov: usize, cnt: usize, off: usize) -> R {
    if cnt > 1024 {
        return Err(EINVAL);
    }
    let mut total = 0;
    for i in 0..cnt {
        let base = get_u64(iov + i * 16)? as usize;
        let len = get_u64(iov + i * 16 + 8)? as usize;
        let n = pwrite(fd, base, len, off + total)?;
        total += n;
        if n < len {
            break;
        }
    }
    Ok(total)
}

/// `sendfile(out, in, offset, count)`: up to `count` bytes of `in` (at
/// `*offset` when given, which then moves and the file position does not)
/// written to `out`, through [`copy_fds`].
pub fn sendfile(out: usize, input: usize, offset: usize, count: usize) -> R {
    let mut off = if offset != 0 { Some(get_u64(offset)? as usize) } else { None };
    let n = copy_fds(input, off.as_mut(), out, None, count)?;
    if let Some(o) = off {
        put(offset, &(o as u64).to_le_bytes())?;
    }
    Ok(n)
}

/// `copy_file_range(in, in_off, out, out_off, len, flags)`: [`sendfile`]
/// with an optional offset on either side (no flags are defined).
pub fn copy_file_range(input: usize, in_off: usize, out: usize, out_off: usize, len: usize, flags: usize) -> R {
    if flags != 0 {
        return Err(EINVAL);
    }
    let mut a = if in_off != 0 { Some(get_u64(in_off)? as usize) } else { None };
    let mut b = if out_off != 0 { Some(get_u64(out_off)? as usize) } else { None };
    let n = copy_fds(input, a.as_mut(), out, b.as_mut(), len)?;
    for (ptr, o) in [(in_off, a), (out_off, b)] {
        if let Some(o) = o {
            put(ptr, &(o as u64).to_le_bytes())?;
        }
    }
    Ok(n)
}

/// Copy up to `len` bytes from `input` to `out`, each at its offset when
/// one is given (moved by what was copied) or at the fd's position, the
/// way `read`/`pread` and `write`/`pwrite` do for any kind of fd: through
/// a scratch mapping in the caller, as those take user buffers. libuv's
/// `fs.copyFile` (Node, npm's install scripts) starts with these. Returns
/// what was written; bytes read from a file position and not written are
/// given back to it.
fn copy_fds(input: usize, mut in_off: Option<&mut usize>, out: usize, mut out_off: Option<&mut usize>, len: usize) -> R {
    const CHUNK: usize = 64 * 1024;
    const PROT_READ: usize = 1;
    const PROT_WRITE: usize = 2;
    const MAP_PRIVATE: usize = 2;
    const MAP_ANON: usize = 0x20;
    const SEEK_CUR: usize = 1;
    if len == 0 {
        return Ok(0);
    }
    let buf = user::do_mmap(0, CHUNK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if buf >= crate::k::signal::SYSERR_LOWEST {
        return Err(ENOMEM);
    }
    let mut total = 0;
    let mut failed = None;
    while total < len {
        let want = (len - total).min(CHUNK);
        let got = match in_off.as_deref() {
            Some(&o) => pread(input, buf, want, o),
            None => read(input, buf, want),
        };
        let got = match got {
            Ok(0) => break,
            Ok(n) => n,
            Err(e) => {
                failed = Some(e);
                break;
            }
        };
        let mut done = 0;
        while done < got {
            let w = match out_off.as_deref() {
                Some(&o) => pwrite(out, buf + done, got - done, o + done),
                None => write(out, buf + done, got - done),
            };
            match w {
                Ok(0) => break,
                Ok(n) => done += n,
                Err(e) => {
                    failed = Some(e);
                    break;
                }
            }
        }
        total += done;
        if let Some(o) = in_off.as_deref_mut() {
            *o += done;
        } else if done < got {
            let back = (done as isize - got as isize) as usize;
            lseek(input, back, SEEK_CUR).ok();
        }
        if let Some(o) = out_off.as_deref_mut() {
            *o += done;
        }
        if done < got || got < want {
            break;
        }
    }
    user::sys_munmap(buf, CHUNK);
    match failed {
        Some(e) if total == 0 => Err(e),
        _ => Ok(total),
    }
}

// ---- scheduling policy -------------------------------------------------------

const SCHED_OTHER: usize = 0;
const SCHED_FIFO: usize = 1;
const SCHED_RR: usize = 2;
const SCHED_BATCH: usize = 3;
const SCHED_IDLE: usize = 5;
/// `sched_setscheduler`'s flag for a policy that forks back to the default.
const SCHED_RESET_ON_FORK: usize = 0x4000_0000;

/// A policy's priority range, as Linux has it: 1 to 99 for the real-time
/// ones, 0 for the others; `None` for no policy.
fn sched_priorities(policy: usize) -> Option<(usize, usize)> {
    match policy {
        SCHED_FIFO | SCHED_RR => Some((1, 99)),
        SCHED_OTHER | SCHED_BATCH | SCHED_IDLE => Some((0, 0)),
        _ => None,
    }
}

/// `sched_get_priority_max` / `_min`.
pub fn sched_priority(policy: usize, max: bool) -> R {
    let (lo, hi) = sched_priorities(policy).ok_or(EINVAL)?;
    Ok(if max { hi } else { lo })
}

/// `sched_getparam(pid, param)`: priority 0, every task being under the
/// time-sharing policy (`sched_getscheduler` answers `SCHED_OTHER`). musl's
/// `pthread_getschedparam` asks for both, and V8 and abseil's mutexes
/// report each failure on stderr.
pub fn sched_getparam(param: usize) -> R {
    put(param, &0i32.to_le_bytes())?;
    Ok(0)
}

/// `sched_setparam(pid, param)`: priority 0 is the only one there is.
pub fn sched_setparam(param: usize) -> R {
    let mut p = [0u8; 4];
    get(param, &mut p)?;
    if i32::from_le_bytes(p) != 0 {
        return Err(EINVAL);
    }
    Ok(0)
}

/// `sched_setscheduler(pid, policy, param)`: the time-sharing policies
/// with priority 0 are accepted (the core schedules every task the same);
/// a real-time one is refused as for an unprivileged Linux process.
pub fn sched_setscheduler(policy: usize, param: usize) -> R {
    const EPERM: usize = 1;
    let mut p = [0u8; 4];
    get(param, &mut p)?;
    let prio = i32::from_le_bytes(p);
    let (lo, hi) = sched_priorities(policy & !SCHED_RESET_ON_FORK).ok_or(EINVAL)?;
    if prio < lo as i32 || prio > hi as i32 {
        return Err(EINVAL);
    }
    if hi != 0 {
        return Err(EPERM);
    }
    Ok(0)
}

// ---- processes ------------------------------------------------------------

pub fn fork(regs: &SyscallRegs) -> R {
    native(user::sys_fork(regs), EAGAIN)
}

pub fn execve(path: usize, argv: usize, envp: usize) -> R {
    const ENOEXEC: usize = 8;
    let p = path_at(AT_FDCWD, path)?;
    let args = user_str_array(argv, user::MAX_ARGC)?;
    let env = user_str_array(envp, user::MAX_ENVC)?;
    let real = real_path(&p)?;
    // A `#!` script is the kernel's: it checks `exec` on the script and its
    // domain rule, then runs the interpreter on it with the line's one
    // optional argument, as Linux does (the new image keeps the personality).
    // The native exec limit on the strings' total size (NULs included).
    if args.iter().chain(&env).map(|s| s.len() + 1).sum::<usize>() > user::MAX_EXEC_STRINGS {
        return Err(E2BIG);
    }
    let arg_refs: Vec<&[u8]> = args.iter().map(|s| s.as_slice()).collect();
    let env_refs: Vec<&[u8]> = env.iter().map(|s| s.as_slice()).collect();
    // A file that is there but did not run is not an executable.
    let missing = if fs::stat(&real).is_some() { ENOEXEC } else { ENOENT };
    let mut resume = myos_abi::ExecResume { words: [0; 4] };
    native(user::exec_linux(&p, &arg_refs, &env_refs, &mut resume), missing)?;
    // The image is in place; entering it never returns, so what this exec
    // allocated goes first (the kernel heap kept every exec's copies for
    // good: a laptop's 1 GiB went in a day of builds).
    drop(arg_refs);
    drop(env_refs);
    drop(args);
    drop(env);
    drop(real);
    drop(p);
    user::exec_resume(&resume)
}

pub fn wait4(pid: usize, status: usize, options: usize, rusage: usize) -> R {
    const WNOHANG: usize = 1;
    let r = user::sys_waitpid(status, options & WNOHANG, pid);
    let child = native(r, ECHILD)?;
    if child != 0 && status != 0 {
        // A signal death reports the native signal number; translate it.
        let mut b = [0u8; 4];
        get(status, &mut b)?;
        let mut st = u32::from_le_bytes(b);
        if st & 0x7f != 0 {
            st = (st & !0x7f) | sig_to_linux(st & 0x7f) as u32;
            put(status, &st.to_le_bytes())?;
        }
    }
    if rusage != 0 {
        put(rusage, &[0u8; 144])?;
    }
    Ok(child)
}

/// `waitid(idtype, id, infop, options, rusage)`: `P_ALL` or `P_PID`; the
/// options `WNOHANG` and `WNOWAIT` (the native wait reports without
/// reaping; what Python's asyncio asks before `subprocess` reaps the
/// child). Only exits are reported (`WEXITED`; the layer has no stopped
/// children, `WSTOPPED` and `WCONTINUED` are taken as nothing to wait
/// for). The `siginfo_t` is a `SIGCHLD`'s: `CLD_EXITED` with the exit
/// code or `CLD_KILLED` with the Linux signal number; `si_pid` 0 when
/// `WNOHANG` found no exited child, as on Linux.
pub fn waitid(idtype: usize, id: usize, infop: usize, options: usize, rusage: usize) -> R {
    const P_ALL: usize = 0;
    const P_PID: usize = 1;
    const WNOHANG: usize = 1;
    const WEXITED: usize = 4;
    const WNOWAIT: usize = 0x0100_0000;
    const WAIT_NOWAIT: usize = 2; // the native option bit
    const SIGCHLD: i32 = 17;
    const CLD_EXITED: i32 = 1;
    const CLD_KILLED: i32 = 2;
    let pid = match idtype {
        P_ALL => 0,
        P_PID if (id as isize) > 0 => id,
        _ => return Err(EINVAL),
    };
    if options & WEXITED == 0 {
        return Err(EINVAL);
    }
    let opts = (options & WNOHANG) | if options & WNOWAIT != 0 { WAIT_NOWAIT } else { 0 };
    // The native status lands in the caller's `siginfo_t` (a user address,
    // as the core wants), which is then written whole.
    let child = native(user::sys_waitpid(infop, opts, pid), ECHILD)?;
    let mut info = [0u8; 128];
    if child != 0 && infop != 0 {
        let mut st = [0u8; 4];
        get(infop, &mut st)?;
        let status = u32::from_le_bytes(st);
        let (code, value) = if status & 0x7f != 0 {
            (CLD_KILLED, sig_to_linux(status & 0x7f) as i32)
        } else {
            (CLD_EXITED, (status >> 8) as i32)
        };
        info[..4].copy_from_slice(&SIGCHLD.to_le_bytes());
        info[8..12].copy_from_slice(&code.to_le_bytes());
        info[16..20].copy_from_slice(&(child as i32).to_le_bytes());
        // si_uid: the layer's processes run as uid 0 (`getuid`).
        info[24..28].copy_from_slice(&value.to_le_bytes());
    }
    if infop != 0 {
        put(infop, &info)?;
    }
    if rusage != 0 {
        put(rusage, &[0u8; 144])?;
    }
    Ok(0)
}

pub fn kill(pid: usize, sig: usize) -> R {
    // Signal 0 asks whether the target exists, of the kernel (which tells
    // the caller only about the processes it may signal).
    let n = if sig == 0 { 0 } else { sig_from_linux(sig) };
    if n == 0 && sig != 0 {
        return Err(EINVAL);
    }
    if crate::k::signal::kill(pid as isize, n) { Ok(0) } else { Err(ESRCH) }
}

/// `sched_getaffinity`: every online CPU (`processor_count` in
/// `/proc/cpuinfo`); a task runs where the core puts it. Rust's
/// `available_parallelism` and musl's `sysconf(_SC_NPROCESSORS_ONLN)` count
/// these bits: without them cargo builds one job at a time. The size of
/// the mask written is the result, as on Linux.
pub fn sched_getaffinity(len: usize, mask: usize) -> R {
    let mut b = [0u8; 256];
    let n = fs::read(&kernel_file("/proc/cpuinfo"), 0, &mut b).unwrap_or(0);
    let cpus = core::str::from_utf8(&b[..n])
        .ok()
        .and_then(|t| t.lines().find_map(|l| l.strip_prefix("processor_count: ")))
        .and_then(|v| v.trim().parse::<usize>().ok())
        .unwrap_or(1)
        .clamp(1, 64);
    let size = cpus.div_ceil(64) * 8;
    if len < size {
        return Err(EINVAL);
    }
    let bits: u64 = if cpus == 64 { u64::MAX } else { (1 << cpus) - 1 };
    put(mask, &bits.to_le_bytes())?;
    Ok(size)
}

/// What an extended attribute call does.
pub enum Xattr {
    Get,
    List,
    Set,
}

/// The extended attribute calls on a path (`follow`: `getxattr`, else
/// `lgetxattr`, ...): no myos file system keeps attributes, so a file
/// lists none, has none to read and takes none, as on a Linux file system
/// without them (`shutil.copy2` copies them and skips exactly these).
pub fn xattr_path(path: usize, follow: bool, op: Xattr) -> R {
    let path = path_at(AT_FDCWD, path)?;
    let real = if follow { real_path(&path)? } else { real_path_nofollow(&path)? };
    fs::stat(&real).ok_or(ENOENT)?;
    xattr_none(op)
}

/// The extended attribute calls on an fd (`fgetxattr`, ...).
pub fn xattr_fd(op: Xattr) -> R {
    xattr_none(op)
}

fn xattr_none(op: Xattr) -> R {
    match op {
        Xattr::Get => Err(ENODATA),
        Xattr::List => Ok(0),
        Xattr::Set => Err(EOPNOTSUPP),
    }
}

/// The kernel's `/proc/meminfo` (`docs/proc.md`): its lines' values by
/// name (`MemTotalKiB:`), 0 for a line it lacks.
struct Meminfo {
    text: [u8; 2048],
    len: usize,
}

impl Meminfo {
    fn read() -> Self {
        let mut text = [0u8; 2048];
        let len = fs::read(&kernel_file("/proc/meminfo"), 0, &mut text).unwrap_or(0);
        Meminfo { text, len }
    }

    fn get(&self, key: &str) -> u64 {
        core::str::from_utf8(&self.text[..self.len])
            .ok()
            .and_then(|t| t.lines().find_map(|l| l.strip_prefix(key)?.trim().parse::<u64>().ok()))
            .unwrap_or(0)
    }
}

/// A Linux program's `/proc/meminfo`: Linux's lines (`MemTotal:  N kB`),
/// made from the kernel's counters when the file is opened. The kernel's
/// own file keeps its names (`MemTotalKiB: N`): the format is Linux's,
/// so the layer speaks it, as it does Linux's errnos and signal numbers
/// (`free`, `top`, glibc's and musl's `sysconf`, Node, the JVM and
/// Chromium parse these lines). The block cache is `Buffers`, the page
/// cache `Cached`; there is no swap. The fd is a file of `/dev/shm` made
/// and unlinked at once, as a memfd's.
fn meminfo_open(cloexec: bool) -> R {
    const O_RDWR: usize = 2;
    const O_CREAT: usize = 0o100;
    const O_EXCL: usize = 0o200;
    static SEQ: core::sync::atomic::AtomicUsize = core::sync::atomic::AtomicUsize::new(0);
    let m = Meminfo::read();
    let mut text = String::new();
    for (name, kib) in [
        ("MemTotal:", m.get("MemTotalKiB:")),
        ("MemFree:", m.get("MemFreeKiB:")),
        ("MemAvailable:", m.get("MemAvailableKiB:")),
        ("Buffers:", m.get("BlockCacheKiB:")),
        ("Cached:", m.get("PageCacheKiB:")),
        ("SwapCached:", 0),
        ("SwapTotal:", 0),
        ("SwapFree:", 0),
        ("Shmem:", 0),
        ("SReclaimable:", 0),
    ] {
        text.push_str(&alloc::format!("{name:<16}{kib:>8} kB\n"));
    }
    for _ in 0..100 {
        let seq = SEQ.fetch_add(1, core::sync::atomic::Ordering::Relaxed);
        let path = alloc::format!("/dev/shm/.meminfo.{}.{seq}", task::current_pid());
        let fd = match native(user::open_path(&path, O_RDWR | O_CREAT | O_EXCL), ENOENT) {
            Ok(fd) => fd,
            Err(e) if e == EEXIST => continue,
            Err(e) => return Err(e),
        };
        let real = real_path_nofollow(&path);
        let written = real.as_ref().is_ok_and(|r| fs::write(r, 0, text.as_bytes()).is_some());
        if let Ok(real) = real {
            fs::unlink(&real);
        }
        if !written {
            close(fd)?;
            return Err(EIO);
        }
        files::set(fd, String::from("/proc/meminfo"), false);
        files::set_cloexec(fd, cloexec);
        return Ok(fd);
    }
    Err(EEXIST)
}

/// `sysinfo`: the uptime and the memory, from the kernel's `/proc/meminfo`
/// (free RAM counts the caches it gives back, as `MemAvailable` does);
/// no swap, load average or process count. Firefox sizes its caches by `totalram`.
pub fn sysinfo(info: usize) -> R {
    let m = Meminfo::read();
    let kib = |key: &str| m.get(key);
    // struct sysinfo of a 64-bit Linux: 112 bytes, mem_unit at 104.
    let mut b = [0u8; 112];
    b[0..8].copy_from_slice(&(crate::k::time::monotonic_ns() / 1_000_000_000).to_le_bytes());
    b[32..40].copy_from_slice(&(kib("MemTotalKiB:") * 1024).to_le_bytes());
    b[40..48].copy_from_slice(&(kib("MemAvailableKiB:") * 1024).to_le_bytes());
    b[104..108].copy_from_slice(&1u32.to_le_bytes());
    put(info, &b)?;
    Ok(0)
}

/// The kernel's host name file (`docs/linux-compat.md`).
const HOSTNAME: &str = "/proc/sys/kernel/hostname";

pub fn uname(buf: usize) -> R {
    let mut b = [0u8; 6 * 65];
    let mut host = [0u8; 65];
    let mut n = fs::read(&kernel_file(HOSTNAME), 0, &mut host).unwrap_or(0);
    while n > 0 && host[n - 1] == b'\n' {
        n -= 1;
    }
    let fields: [&[u8]; 6] =
        [b"Linux", &host[..n.min(64)], b"6.1.0-myos-compat", b"#1 myos", super::arch::MACHINE, b"(none)"];
    for (i, f) in fields.iter().enumerate() {
        b[i * 65..i * 65 + f.len()].copy_from_slice(f);
    }
    put(buf, &b)?;
    Ok(0)
}

pub fn sethostname(name: usize, len: usize) -> R {
    if len > 64 {
        return Err(EINVAL);
    }
    let mut b = [0u8; 65];
    if len > 0 {
        get(name, &mut b[..len])?;
    }
    if b[..len].contains(&b'\n') {
        return Err(EINVAL);
    }
    // The newline ends the name, and makes an empty one a write of 1 byte.
    b[len] = b'\n';
    fs::write(HOSTNAME, 0, &b[..=len]).ok_or(EPERM)?;
    Ok(0)
}

/// `reboot(magic, magic2, cmd, arg)`: power off, halt or restart through
/// the native `power` (docs/power.md), `EPERM` without `write` on
/// `kernel.power`. Turning Ctrl-Alt-Del off or on (an init's first call)
/// does nothing: the console has no such key.
pub fn reboot(magic: usize, magic2: usize, cmd: usize) -> R {
    const MAGIC: u32 = 0xfee1_dead;
    const MAGIC2: [u32; 4] = [672_274_793, 85_072_278, 369_367_448, 537_993_216];
    const CMD_RESTART: u32 = 0x0123_4567;
    const CMD_HALT: u32 = 0xcdef_0123;
    const CMD_POWER_OFF: u32 = 0x4321_fedc;
    const CMD_CAD_ON: u32 = 0x89ab_cdef;
    const CMD_CAD_OFF: u32 = 0;
    if magic as u32 != MAGIC || !MAGIC2.contains(&(magic2 as u32)) {
        return Err(EINVAL);
    }
    let action = match cmd as u32 {
        CMD_CAD_ON | CMD_CAD_OFF => return Ok(0),
        CMD_RESTART => myos_abi::MYOS_POWER_REBOOT,
        CMD_HALT => myos_abi::MYOS_POWER_HALT,
        CMD_POWER_OFF => myos_abi::MYOS_POWER_OFF,
        _ => return Err(EINVAL),
    };
    user::sys_power(action);
    Err(EPERM)
}

// ---- time -----------------------------------------------------------------

/// What a Linux clock id reads.
#[derive(Clone, Copy, PartialEq)]
pub(super) enum Clock {
    /// The time of day, which `settimeofday` sets.
    Wall,
    /// The kernel's time since boot, which nothing sets.
    Monotonic,
    /// The process's or the thread's CPU time.
    Process,
    Thread,
}

/// `CLOCK_MONOTONIC`: what the plain `nanosleep` sleeps on.
pub(super) const CLOCK_MONOTONIC: usize = 1;

/// Linux clock id `id`: `CLOCK_REALTIME` (and its `_COARSE` and `_ALARM`,
/// `CLOCK_TAI`) the time of day; `CLOCK_MONOTONIC` (and `_RAW`, `_COARSE`,
/// `CLOCK_BOOTTIME`, `_ALARM`: myos neither slews the clock nor suspends)
/// the time since boot; `EINVAL` for an id no clock has.
pub(super) fn clock(id: usize) -> R2<Clock> {
    Ok(match id {
        0 | 5 | 8 | 11 => Clock::Wall,
        1 | 4 | 6 | 7 | 9 => Clock::Monotonic,
        2 => Clock::Process,
        3 => Clock::Thread,
        _ => return Err(EINVAL),
    })
}

/// The `struct timespec` at `ts` as a monotonic-ns deadline (for
/// `block_until`): from now, or with `abs` a time on that clock (one of
/// the wall clock as far from now as from the time of day).
pub(super) fn timespec_deadline(ts: usize, abs: Option<Clock>) -> R2<u64> {
    let sec = get_u64(ts)?;
    let nsec = get_u64(ts + 8)?;
    let t = sec.saturating_mul(1_000_000_000).saturating_add(nsec);
    let now = crate::k::time::monotonic_ns();
    let deadline = match abs {
        None => now.saturating_add(t),
        Some(Clock::Wall) => now.saturating_add(t.saturating_sub(now_us().saturating_mul(1000))),
        Some(_) => t,
    };
    Ok(deadline.max(1))
}

pub(super) fn now_us() -> u64 {
    match crate::k::time::timeval() {
        Some((s, us)) => s as u64 * 1_000_000 + us as u64,
        None => 0,
    }
}

/// `clock_gettime(clock, ts)`: the time of day, the time since boot, or
/// the process's or the thread's CPU time (the kernel's accounting).
pub fn clock_gettime(id: usize, ts: usize) -> R {
    let ns = match clock(id)? {
        Clock::Wall => now_us() * 1000,
        Clock::Monotonic => crate::k::time::monotonic_ns(),
        Clock::Process => crate::k::api().cpu_time(myos_abi::MYOS_CPU_PROCESS),
        Clock::Thread => crate::k::api().cpu_time(myos_abi::MYOS_CPU_THREAD),
    };
    let mut b = [0u8; 16];
    b[..8].copy_from_slice(&(ns / 1_000_000_000).to_le_bytes());
    b[8..].copy_from_slice(&(ns % 1_000_000_000).to_le_bytes());
    put(ts, &b)?;
    Ok(0)
}

/// `getrusage(who, usage)`: the CPU time of the process, the thread or the
/// reaped children (the kernel's accounting), all of it as user time; the
/// other fields are 0.
pub fn getrusage(who: usize, usage: usize) -> R {
    const RUSAGE_SELF: isize = 0;
    const RUSAGE_CHILDREN: isize = -1;
    const RUSAGE_THREAD: isize = 1;
    let which = match who as i32 as isize {
        RUSAGE_SELF => myos_abi::MYOS_CPU_PROCESS,
        RUSAGE_CHILDREN => myos_abi::MYOS_CPU_CHILDREN,
        RUSAGE_THREAD => myos_abi::MYOS_CPU_THREAD,
        _ => return Err(EINVAL),
    };
    let ns = crate::k::api().cpu_time(which);
    // struct rusage: ru_utime and ru_stime (timevals), 14 longs.
    let mut b = [0u8; 144];
    b[..8].copy_from_slice(&(ns / 1_000_000_000).to_le_bytes());
    b[8..16].copy_from_slice(&(ns % 1_000_000_000 / 1000).to_le_bytes());
    put(usage, &b)?;
    Ok(0)
}

/// `fadvise64(fd, offset, len, advice)`: a hint, taken and not acted on.
pub fn fadvise(fd: usize, advice: usize) -> R {
    const POSIX_FADV_NOREUSE: usize = 5;
    if task::fd_kind(fd).is_none() {
        return Err(EBADF);
    }
    if advice > POSIX_FADV_NOREUSE {
        return Err(EINVAL);
    }
    Ok(0)
}

/// `membarrier(cmd, flags, cpu)`: the global and the private expedited
/// barriers are one, every CPU running a task passing a memory barrier
/// before the call returns (the kernel interrupts them and waits for each);
/// registering is accepted. `MEMBARRIER_CMD_QUERY` says which.
pub fn membarrier(cmd: usize, flags: usize) -> R {
    const QUERY: usize = 0;
    const GLOBAL: usize = 1;
    const GLOBAL_EXPEDITED: usize = 2;
    const REGISTER_GLOBAL_EXPEDITED: usize = 4;
    const PRIVATE_EXPEDITED: usize = 8;
    const REGISTER_PRIVATE_EXPEDITED: usize = 16;
    const SUPPORTED: usize =
        GLOBAL | GLOBAL_EXPEDITED | REGISTER_GLOBAL_EXPEDITED | PRIVATE_EXPEDITED | REGISTER_PRIVATE_EXPEDITED;
    if flags != 0 {
        return Err(EINVAL);
    }
    match cmd {
        QUERY => Ok(SUPPORTED),
        REGISTER_GLOBAL_EXPEDITED | REGISTER_PRIVATE_EXPEDITED => Ok(0),
        GLOBAL | GLOBAL_EXPEDITED | PRIVATE_EXPEDITED => {
            crate::k::api().membarrier();
            Ok(0)
        }
        _ => Err(EINVAL),
    }
}

/// `clock_getres(clock, res)`: a microsecond for the time of day
/// (`now_us`), a nanosecond for the others. A null `res` only checks the
/// clock.
pub fn clock_getres(id: usize, res: usize) -> R {
    let ns: u64 = if clock(id)? == Clock::Wall { 1000 } else { 1 };
    if res != 0 {
        let mut b = [0u8; 16];
        b[8..].copy_from_slice(&ns.to_le_bytes());
        put(res, &b)?;
    }
    Ok(0)
}

#[allow(dead_code)]
pub fn time(t: usize) -> R {
    let s = (now_us() / 1_000_000) as usize;
    if t != 0 {
        put(t, &s.to_le_bytes())?;
    }
    Ok(s)
}

/// Sleep for the timespec at `req` (or until that absolute time on clock
/// `id`; not on a CPU-time clock).
pub fn nanosleep(id: usize, req: usize, absolute: bool) -> R {
    let c = clock(id)?;
    if matches!(c, Clock::Process | Clock::Thread) {
        return Err(EINVAL);
    }
    let deadline = timespec_deadline(req, absolute.then_some(c))?;
    // Really sleep (Blocked, CPU halts) until then.
    loop {
        if crate::k::time::monotonic_ns() >= deadline {
            return Ok(0);
        }
        if crate::k::signal::interrupt_wait() {
            return Err(EINTR);
        }
        task::sleep_until(deadline, false);
    }
}

pub fn getrandom(buf: usize, len: usize) -> R {
    let mut done = 0;
    let mut tmp = [0u8; 256];
    while done < len {
        let n = (len - done).min(tmp.len());
        crate::k::rng::fill(&mut tmp[..n]);
        put(buf + done, &tmp[..n])?;
        done += n;
    }
    Ok(len)
}

pub fn prlimit(resource: usize, old: usize) -> R {
    const RLIMIT_NOFILE: usize = 7;
    if old != 0 {
        let v = if resource == RLIMIT_NOFILE { crate::k::MAX_FDS as u64 } else { u64::MAX };
        let mut b = [0u8; 16];
        b[..8].copy_from_slice(&v.to_le_bytes());
        b[8..].copy_from_slice(&v.to_le_bytes());
        put(old, &b)?;
    }
    Ok(0)
}

const POLLIN: u16 = 1;
const POLLPRI: u16 = 2;
const POLLOUT: u16 = 4;
const POLLERR: u16 = 8;
const POLLHUP: u16 = 0x10;
const POLLNVAL: u16 = 0x20;

/// The `poll` events of `fd` among `events`, with `POLLERR` and `POLLHUP`,
/// which are reported unasked; `POLLNVAL` for an fd that is not open.
/// Pipes, event fds, terminals and sockets know their readiness, other fds
/// are always ready. A terminal on a keyboard that is polled, not interrupt-driven, sets
/// `recheck` when POLLIN is asked for: the wait re-checks it every 10 ms.
fn fd_revents(fd: usize, events: u16, recheck: &Cell<bool>) -> u16 {
    if task::fd_kind(fd).is_none() {
        return POLLNVAL;
    }
    if let Some(r) = net::poll_events(fd) {
        return r & (events | POLLERR | POLLHUP);
    }
    match task::fd_poll_bits(fd) {
        Some(bits) => {
            if bits & 8 != 0 && events & POLLIN != 0 {
                recheck.set(true);
            }
            let mut r = 0;
            if bits & 1 != 0 {
                r |= POLLIN;
            }
            if bits & 2 != 0 {
                r |= POLLOUT;
            }
            if bits & 4 != 0 {
                r |= POLLHUP;
            }
            r & (events | POLLHUP)
        }
        None => events & (POLLIN | POLLOUT),
    }
}

/// The wait of `poll` and `select`: `scan` checks the fds and returns how
/// many are ready; until some are, the timeout (`timeout_us`, `None`: no
/// timeout) passes or a signal comes, sleep until something happens
/// (pipe, tty, socket or device traffic, an exit) and scan again; at most
/// 10 ms while `scan` sets `recheck` (`fd_revents`).
fn wait_ready(timeout_us: Option<u64>, recheck: &Cell<bool>, mut scan: impl FnMut() -> R) -> R {
    let now = crate::k::time::monotonic_ns;
    let deadline = timeout_us.map(|t| now().saturating_add(t.saturating_mul(1000)).max(1));
    loop {
        let seq = task::wait_seq();
        recheck.set(false);
        let ready = scan()?;
        if ready > 0 || deadline.is_some_and(|d| now() >= d) {
            return Ok(ready);
        }
        if crate::k::signal::interrupt_wait() {
            return Err(EINTR);
        }
        let mut until = deadline.unwrap_or(0);
        if recheck.get() {
            let soon = now().saturating_add(10_000_000);
            until = if until == 0 { soon } else { until.min(soon) };
        }
        task::block_until(task::WAIT_ANY, seq, until);
    }
}

/// poll(2): `timeout_ms` negative waits for as long as it takes.
pub fn poll(fds: usize, nfds: usize, timeout_ms: isize) -> R {
    if nfds > 64 {
        return Err(EINVAL);
    }
    let timeout_us = (timeout_ms >= 0).then(|| timeout_ms as u64 * 1000);
    let recheck = Cell::new(false);
    wait_ready(timeout_us, &recheck, || {
        let mut ready = 0;
        for i in 0..nfds {
            let mut b = [0u8; 8];
            get(fds + i * 8, &mut b)?;
            let fd = i32::from_le_bytes(b[..4].try_into().unwrap());
            let events = u16::from_le_bytes([b[4], b[5]]);
            let rev = if fd < 0 { 0 } else { fd_revents(fd as usize, events, &recheck) };
            b[6..8].copy_from_slice(&rev.to_le_bytes());
            put(fds + i * 8, &b)?;
            if rev != 0 {
                ready += 1;
            }
        }
        Ok(ready)
    })
}

/// `ppoll(fds, nfds, timeout, sigmask)` (the only poll on aarch64/riscv64;
/// the signal mask argument is not applied).
pub fn ppoll(fds: usize, nfds: usize, ts: usize) -> R {
    poll(fds, nfds, timespec_us(ts)?.map_or(-1, |us| us.div_ceil(1000).min(isize::MAX as u64) as isize))
}

/// The `struct timespec` at `ts` in microseconds, rounded up; `None` for a
/// null pointer (no timeout).
fn timespec_us(ts: usize) -> Result<Option<u64>, usize> {
    if ts == 0 {
        return Ok(None);
    }
    let sec = get_u64(ts)?;
    let nsec = get_u64(ts + 8)?;
    Ok(Some(sec.saturating_mul(1_000_000).saturating_add(nsec.div_ceil(1000))))
}

/// `FD_SETSIZE`: the fds a `select` set holds.
const FD_SETSIZE: usize = 1024;

/// `select(nfds, readfds, writefds, exceptfds, timeout)` (x86_64; musl's
/// `select` on aarch64 and riscv64 is [`pselect6`]), over the same
/// readiness as `poll`: an fd is readable when `poll` would say `POLLIN`,
/// `POLLHUP` or `POLLERR`, writable on `POLLOUT` or `POLLERR`; nothing has
/// exceptional conditions. The sets are rewritten with the ready fds; the
/// timeout is not updated with the time left.
#[cfg(target_arch = "x86_64")]
pub fn select(nfds: usize, rfds: usize, wfds: usize, efds: usize, tv: usize) -> R {
    let timeout_us = if tv == 0 {
        None
    } else {
        let sec = get_u64(tv)?;
        let usec = get_u64(tv + 8)?;
        Some(sec.saturating_mul(1_000_000).saturating_add(usec))
    };
    select_sets(nfds, [rfds, wfds, efds], timeout_us)
}

/// `pselect6(nfds, readfds, writefds, exceptfds, timeout, sigmask)`: a
/// `select` with a `struct timespec` timeout (the signal mask argument is
/// not applied, as `ppoll`'s).
pub fn pselect6(nfds: usize, rfds: usize, wfds: usize, efds: usize, ts: usize) -> R {
    select_sets(nfds, [rfds, wfds, efds], timespec_us(ts)?)
}

fn select_sets(nfds: usize, sets: [usize; 3], timeout_us: Option<u64>) -> R {
    if nfds > FD_SETSIZE {
        return Err(EINVAL);
    }
    // Each set is `nfds` bits rounded up to whole longs, as Linux copies it.
    let words = nfds.div_ceil(64);
    let mut want = [[0u64; FD_SETSIZE / 64]; 3];
    for (set, ptr) in want.iter_mut().zip(sets) {
        if ptr == 0 {
            continue;
        }
        for (w, word) in set[..words].iter_mut().enumerate() {
            *word = get_u64(ptr + w * 8)?;
        }
    }
    let wanted = |set: &[u64; FD_SETSIZE / 64], fd: usize| set[fd / 64] & (1 << (fd % 64)) != 0;
    // The ready fds of the last scan, the sets written back.
    let mut got = [[0u64; FD_SETSIZE / 64]; 3];
    let recheck = Cell::new(false);
    let ready = wait_ready(timeout_us, &recheck, || {
        got = [[0u64; FD_SETSIZE / 64]; 3];
        let mut ready = 0;
        for fd in 0..nfds {
            let [r, w, e] = [0, 1, 2].map(|i| wanted(&want[i], fd));
            if !(r || w || e) {
                continue;
            }
            let rev = fd_revents(fd, POLLIN | POLLOUT | POLLPRI, &recheck);
            if rev & POLLNVAL != 0 {
                return Err(EBADF);
            }
            let bit = 1 << (fd % 64);
            if r && rev & (POLLIN | POLLHUP | POLLERR) != 0 {
                got[0][fd / 64] |= bit;
                ready += 1;
            }
            if w && rev & (POLLOUT | POLLERR) != 0 {
                got[1][fd / 64] |= bit;
                ready += 1;
            }
        }
        Ok(ready)
    })?;
    for (set, ptr) in got.iter().zip(sets).filter(|&(_, ptr)| ptr != 0) {
        for (w, word) in set[..words].iter().enumerate() {
            put(ptr + w * 8, &word.to_le_bytes())?;
        }
    }
    Ok(ready)
}
