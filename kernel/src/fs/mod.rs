//! Tiny VFS facade: syscalls and modules talk to [`vfs`]; rootfs is one mount.

pub mod cpio;
mod devfs;
pub mod ptsfs;
pub mod evfs;
mod fstype;
pub mod lock;
mod node;
pub mod pagecache;
mod procfs;
pub mod rootfs;
mod tmpfs;
pub mod vfs;
mod zstd;

pub use vfs::{PathError, SetTime, StatInfo, Vnode};

fn path_is_dev_tty(path: &str) -> bool {
    let path = path.trim_start_matches('/');
    path == "dev/tty"
}

/// Resolve `path` to a vnode for open/read/write.
///
/// `/dev/console/data` is always the hardware console. `/dev/tty` resolves
/// to it only when the caller has a controlling terminal (ENXIO otherwise);
/// a pty session's `/dev/tty` is resolved before this, in `open_path`.
pub fn open(path: &str, flags: u32) -> Option<Vnode> {
    if path_is_dev_tty(path) {
        if !crate::task::has_ctty() {
            return None;
        }
        return vfs::open("/dev/console/data", flags);
    }
    vfs::open(path, flags)
}

/// Look up `path` on the best matching mount.
pub fn lookup(path: &str) -> Option<&'static [u8]> {
    vfs::lookup(path)
}

/// Read from an open vnode.
pub fn read(node: &Vnode, pos: usize, out: &mut [u8]) -> usize {
    vfs::read(node, pos, out)
}

/// Read a whole file by path (static lookup first, then VFS read).
///
/// Needed so `exec` can load a `tcc -o` ELF off tmpfs/ext2, where `lookup`
/// is not `'static`.
pub fn read_all(path: &str, max: usize) -> Option<alloc::vec::Vec<u8>> {
    vfs::read_all(path, max)
}

pub use vfs::WriteError;
/// Write to an open vnode: the count, or why nothing was written.
pub fn write(node: &Vnode, pos: usize, buf: &[u8]) -> Result<usize, WriteError> {
    vfs::write(node, pos, buf)
}

/// A tmpfs file no name reaches, for an anonymous shared mapping (see
/// [`vfs::anon_file`]).
pub fn anon_file(size: usize) -> Option<Vnode> {
    vfs::anon_file(size)
}

/// The device page at `offset` of `node`, for a shared `mmap` (see
/// [`vfs::device_frame`]).
pub fn device_frame(node: &Vnode, offset: usize) -> Option<vfs::DeviceFrame> {
    vfs::device_frame(node, offset)
}

/// `poll` readiness of a device or module file, with its change count (see
/// [`vfs::poll`]).
pub fn poll(node: &Vnode) -> Option<(u32, u64)> {
    vfs::poll(node)
}

/// The console's control file (`/dev/console/ctl`, docs/tty.md), for an fd
/// on the console: its text, and a write to it.
pub fn console_ctl_text() -> alloc::vec::Vec<u8> {
    devfs::console_ctl_text()
}

pub fn console_ctl_write(text: &[u8]) -> Option<usize> {
    devfs::console_ctl_write(text)
}

/// Make an open vnode `size` bytes long (see [`vfs::set_size`]).
pub fn set_size(node: &Vnode, size: usize) -> Result<(), WriteError> {
    vfs::set_size(node, size)
}

/// Size of an open vnode (for `O_APPEND`).
pub fn size_of(node: &Vnode) -> Option<usize> {
    vfs::size_of(node)
}

/// Whether open `flags` request write access.
pub fn open_writable(flags: u32) -> bool {
    vfs::open_writable(flags)
}

/// Whether open `flags` include `O_APPEND`.
pub fn open_append(flags: u32) -> bool {
    vfs::open_append(flags)
}

/// Stat `path` on the best matching mount (or a directory a namespace
/// makes up, `@` and the process's path, see [`virtual_to_real`]).
pub fn stat(path: &str) -> Option<StatInfo> {
    if let Some(virt) = path.strip_prefix('@') {
        return Some(StatInfo { mode: 0o040555, size: 0, ino: 0, nlink: 2, dev: 0, mtime: 0, atime: 0 })
            .filter(|_| synthetic_dir(virt));
    }
    vfs::stat(path)
}

/// `virt` is a directory the current process's namespace makes up.
fn synthetic_dir(virt: &str) -> bool {
    crate::task::with_ns(|n| matches!(n.and_then(|n| n.map(virt)), Some(crate::task::ns::Mapped::Synthetic)))
}

/// Set the access and modification times of `path`.
pub fn set_times(path: &str, atime: SetTime, mtime: SetTime) -> bool {
    vfs::set_times(path, atime, mtime)
}

/// Set the access and modification times of an open vnode.
pub fn set_times_node(node: &Vnode, atime: SetTime, mtime: SetTime) -> bool {
    vfs::set_times_node(node, atime, mtime)
}

/// List entries at `path` into `buf` (newline-separated basenames).
pub fn listdir(path: &str, buf: &mut [u8]) -> usize {
    if let Some(virt) = path.strip_prefix('@') {
        let names = crate::task::with_ns(|n| n.map(|n| n.children(virt)).unwrap_or_default());
        let mut off = 0;
        for name in names {
            if off + name.len() + 1 > buf.len() {
                break;
            }
            buf[off..off + name.len()].copy_from_slice(name.as_bytes());
            buf[off + name.len()] = b'\n';
            off += name.len() + 1;
        }
        return off;
    }
    vfs::listdir(path, buf)
}

/// Create a directory.
pub fn mkdir(path: &str) -> bool {
    vfs::mkdir(path)
}

/// Remove an empty directory.
pub fn rmdir(path: &str) -> bool {
    vfs::rmdir(path)
}

/// Unlink a file or symlink.
pub fn unlink(path: &str) -> bool {
    vfs::unlink(path)
}

/// Rename within one mount.
pub fn rename(old: &str, new: &str) -> bool {
    vfs::rename(old, new)
}

/// Create a symbolic link.
pub fn symlink(target: &str, linkpath: &str) -> bool {
    vfs::symlink(target, linkpath)
}

/// Read a symbolic link into `buf`.
pub fn readlink(path: &str, buf: &mut [u8]) -> Option<usize> {
    vfs::readlink(path, buf)
}

/// Register `name` on mount `mount_name` (rootfs keeps the bytes).
pub fn register(mount_name: &str, name: &str, bytes: &'static [u8]) -> bool {
    vfs::register(mount_name, name, bytes)
}

/// Register without copying; `bytes` must outlive the kernel.
pub fn register_static(mount_name: &str, name: &str, bytes: &'static [u8]) -> bool {
    vfs::register_static(mount_name, name, bytes)
}

/// Mount a module-provided backend at `/prefix/…`.
pub fn mount_module(name: &str, prefix: &str, ops: myos_abi::ModuleVfsOps) -> bool {
    vfs::mount_module(name, prefix, ops, "none")
}

/// Register a filesystem type (`fat`, …). `bind` is invoked from `mount(2)`.
pub fn register_fstype(name: &str, bind: myos_abi::FsBind) -> bool {
    fstype::register(name, bind)
}

/// Register a module character device under `/dev/<name>` (`S_IFCHR | 0666`).
pub fn register_chrdev(name: &str, ops: myos_abi::ModuleChrOps) -> bool {
    devfs::register_chrdev(name, ops)
}

/// Bind `dev` to `fstype` and mount it at `prefix`: an existing directory
/// that is not a mount point yet, at the top level or below it. A disk is
/// mounted once.
pub fn mount_fstype(source_dev: u32, prefix: &str, fstype_name: &str, source: &str) -> bool {
    if !vfs::mount_point_free(prefix) || vfs::source_mounted(source) {
        return false;
    }
    let Some(ops) = fstype::bind(fstype_name, source_dev) else {
        return false;
    };
    vfs::mount_instance(fstype_name, prefix, ops, source)
}

/// The block device `/dev/<name>` (`sda/data`, `sda/p1`) is the source of
/// a mount or is open (`blk::unregister` refuses it then).
pub fn blk_in_use(name: &str) -> bool {
    let path = alloc::format!("/dev/{name}");
    vfs::source_mounted(&path) || vfs::open_refs("dev", name) > 0
}

/// The pty id behind a `/dev/<name>` path when it is a kernel terminal's
/// `data` (`/dev/tty3/data`, `/dev/ttyS0/data`, `docs/tty.md`).
pub fn term_data_id(path: &str) -> Option<usize> {
    let path = path.trim_start_matches('/');
    devfs::term_data_id(path.strip_prefix("dev/")?)
}

/// Block-device id for a `/dev/<name>` path (`vda/data`, `nvme1n1/p2`, …),
/// if registered.
pub fn blk_id_from_path(path: &str) -> Option<u32> {
    let path = path.trim_start_matches('/');
    devfs::blk_id(path.strip_prefix("dev/")?)
}

pub const S_IFBLK: u32 = 0o060000;
pub const S_IFDIR: u32 = 0o040000;
pub const S_IFMT: u32 = 0o170000;

/// Resolve `path` against `dir` (a canonical absolute path in the task's
/// own view of the tree; `None`: its cwd) into `out`, in that view
/// (canonical absolute; in a namespace `/` is its root). `..` is resolved
/// here, so it can never climb above that `/`.
pub fn resolve_user_path_virtual(dir: Option<&str>, path: &str, out: &mut [u8]) -> Result<usize, PathError> {
    if path.len() > vfs::PATH_MAX {
        return Err(PathError::TooLong);
    }
    let cwd;
    let dir = match dir {
        Some(dir) => dir,
        None if path.starts_with('/') => "/",
        None => {
            cwd = crate::task::cwd().ok_or(PathError::Unresolved)?;
            cwd.as_str()
        }
    };
    vfs::resolve_against_cwd(dir, path, out)
}

/// Resolve `path` (relative to the cwd) into the real absolute path (`out`)
/// the VFS understands: the virtual path from [`resolve_user_path_virtual`],
/// with symlinks followed (the last component too), through the task's
/// namespace.
pub fn resolve_user_path(path: &str, out: &mut [u8]) -> Result<usize, PathError> {
    resolve_user_path_at(None, path, out, true)
}

/// [`resolve_user_path`] stopped before the namespace: `path` in the
/// task's own view (canonical, absolute), symlinks followed. `out` is a
/// [`vfs::path_buf`]. What a new namespace names its sources by, so that
/// it can show what this one has there (`task::ns`).
pub fn resolve_user_path_view(path: &str, out: &mut [u8]) -> Result<usize, PathError> {
    let mut n = resolve_user_path_virtual(None, path, out)?;
    if vfs::symlinks_possible() || out[..n].starts_with(PROC_SELF) {
        n = follow_symlinks(out, n, true)?;
    }
    if trailing_slash(path) {
        let mut real = vfs::path_buf();
        let rn = virtual_to_real(&out[..n], &mut real)?;
        if core::str::from_utf8(&real[..rn]).is_ok_and(trailing_slash_fails) {
            return Err(PathError::Unresolved);
        }
    }
    Ok(n)
}

/// Like [`resolve_user_path`], but a symlink in the last component is not
/// followed (`lstat`, `readlink`, `unlink`, `rename`, `symlink`, ...).
pub fn resolve_user_path_nofollow(path: &str, out: &mut [u8]) -> Result<usize, PathError> {
    resolve_user_path_at(None, path, out, false)
}

/// [`resolve_user_path`] relative to `dir` (see
/// [`resolve_user_path_virtual`]), the last component followed when it is
/// a symlink if `follow_last`. A trailing slash names a directory (POSIX):
/// the last component is followed then too, and a path to anything else
/// that exists does not resolve ([`trailing_slash_fails`]).
pub fn resolve_user_path_at(
    dir: Option<&str>,
    path: &str,
    out: &mut [u8],
    follow_last: bool,
) -> Result<usize, PathError> {
    let n = resolve_user_path_walk(dir, path, out, follow_last || trailing_slash(path))?;
    let real = core::str::from_utf8(&out[..n]).map_err(|_| PathError::Unresolved)?;
    match trailing_slash(path) && trailing_slash_fails(real) {
        true => Err(PathError::Unresolved),
        false => Ok(n),
    }
}

/// `path` ends in `/` after a component (`d/`, not `/`).
pub fn trailing_slash(path: &str) -> bool {
    path.ends_with('/') && !path.trim_end_matches('/').is_empty()
}

/// A path that ended in `/` resolved to `real`, which exists and is no
/// directory: `ENOTDIR`, where the path to something not there yet (`mkdir
/// d/`) goes on.
pub fn trailing_slash_fails(real: &str) -> bool {
    stat(real).is_some_and(|st| st.mode & S_IFMT != S_IFDIR)
}

fn resolve_user_path_walk(
    dir: Option<&str>,
    path: &str,
    out: &mut [u8],
    follow_last: bool,
) -> Result<usize, PathError> {
    // The whole tree and no symlinks anywhere (the common case): resolve
    // straight into `out`, with no buffers of its own.
    let follow = vfs::symlinks_possible();
    if !crate::task::has_ns() && !follow {
        let n = resolve_user_path_virtual(dir, path, out)?;
        if !out[..n].starts_with(PROC_SELF) {
            return Ok(n);
        }
        // `/proc/self` holds symlinks (`fd/N`, `tty`) whatever the tmpfs does.
        let mut virt = vfs::path_buf();
        virt[..n].copy_from_slice(&out[..n]);
        let vn = follow_symlinks(&mut virt, n, follow_last)?;
        if vn > out.len() {
            return Err(PathError::TooLong);
        }
        out[..vn].copy_from_slice(&virt[..vn]);
        return Ok(vn);
    }
    let mut virt = vfs::path_buf();
    let mut vn = resolve_user_path_virtual(dir, path, &mut virt)?;
    if follow || virt[..vn].starts_with(PROC_SELF) {
        vn = follow_symlinks(&mut virt, vn, follow_last)?;
    }
    virtual_to_real(&virt[..vn], out)
}

/// The directory of procfs symlinks (`procfs::readlink`).
const PROC_SELF: &[u8] = b"/proc/self/";

/// The real path behind `virt` (a canonical path in the task's view),
/// through its namespace: the binding's source, or `@` and `virt` for a
/// directory the namespace makes up (see [`stat`], [`listdir`]);
/// [`PathError::Unresolved`] when no binding leads there,
/// [`PathError::TooLong`] when the real path does not fit `out`.
fn virtual_to_real(virt: &[u8], out: &mut [u8]) -> Result<usize, PathError> {
    virtual_to_real_in(crate::task::current_ns().as_deref(), virt, out)
}

/// [`virtual_to_real`] through the namespace `ns`, which the caller took
/// once for a whole path (`task::current_ns`).
fn virtual_to_real_in(ns: Option<&crate::task::ns::Namespace>, virt: &[u8], out: &mut [u8]) -> Result<usize, PathError> {
    let virt_s = core::str::from_utf8(virt).map_err(|_| PathError::Unresolved)?;
    let mapped = match ns {
        None => Some(None),
        Some(n) => n.map(virt_s).map(|m| match m {
            crate::task::ns::Mapped::Real(r) => Some(r),
            crate::task::ns::Mapped::Synthetic => Some(alloc::format!("@{virt_s}")),
        }),
    }
    .ok_or(PathError::Unresolved)?;
    let real: &[u8] = match &mapped {
        None => virt,
        Some(r) => r.as_bytes(),
    };
    if real.len() > out.len() {
        return Err(PathError::TooLong);
    }
    out[..real.len()].copy_from_slice(real);
    Ok(real.len())
}

/// Symlinks followed while resolving one path (Linux's `MAXSYMLINKS`).
const MAX_SYMLINKS: usize = 40;

/// Replace each symlink along `virt[..vn]` (a canonical path in the task's
/// view, in a [`vfs::path_buf`]) by its target, the last component only if
/// `follow_last`. Targets are resolved in the same view, so an absolute one
/// stays inside a chroot and `..` cannot climb out of it.
fn follow_symlinks(virt: &mut [u8], mut vn: usize, follow_last: bool) -> Result<usize, PathError> {
    let mut hops = 0;
    // The namespace once for the whole path, not once per component.
    let ns = crate::task::current_ns();
    let mut real = vfs::path_buf();
    let mut target = vfs::path_buf();
    let mut next = vfs::path_buf();
    // Start of the next component to check; everything before is link-free.
    let mut start = 1;
    while start < vn {
        let end = virt[start..vn].iter().position(|&b| b == b'/').map_or(vn, |i| start + i);
        if end < vn || follow_last {
            let rn = virtual_to_real_in(ns.as_deref(), &virt[..end], &mut real)?;
            let real_s = core::str::from_utf8(&real[..rn]).map_err(|_| PathError::Unresolved)?;
            if let Some(tn) = vfs::readlink(real_s, &mut target) {
                hops += 1;
                if hops > MAX_SYMLINKS || tn == 0 {
                    return Err(PathError::Unresolved);
                }
                // The target, then the rest of the path, relative to the
                // directory holding the link.
                let rest = &virt[end..vn];
                if tn + rest.len() > vfs::PATH_MAX {
                    return Err(PathError::TooLong);
                }
                let mut joined = alloc::vec::Vec::with_capacity(tn + rest.len());
                joined.extend_from_slice(&target[..tn]);
                joined.extend_from_slice(rest);
                let dir: &[u8] = if start > 1 { &virt[..start - 1] } else { b"/" };
                let utf8 = |b| core::str::from_utf8(b).map_err(|_| PathError::Unresolved);
                vn = vfs::resolve_against_cwd(utf8(dir)?, utf8(&joined)?, &mut next)?;
                virt[..vn].copy_from_slice(&next[..vn]);
                // The target may itself go through links: check from the top.
                start = 1;
                continue;
            }
        }
        start = end + 1;
    }
    Ok(vn)
}

/// The real path `path` (relative) names beneath the real directory
/// `base`, symlinks followed (the last component only if `follow_last`),
/// without ever leaving `base`: a `..` above it, an absolute symlink target
/// or a relative one leading out fails the walk (a directory fd its
/// holder's namespace cannot name, `user::at`).
pub fn resolve_beneath(base: &str, path: &str, follow_last: bool) -> Result<alloc::string::String, PathError> {
    use alloc::string::String;
    use alloc::vec::Vec;
    if path.starts_with('/') {
        return Err(PathError::Unresolved);
    }
    if path.len() > vfs::PATH_MAX {
        return Err(PathError::TooLong);
    }
    // The components below `base` walked so far (link-free), and the ones
    // still to walk, the next last.
    let mut done: Vec<String> = Vec::new();
    let mut todo: Vec<String> = path.rsplit('/').map(String::from).collect();
    let mut hops = 0;
    let mut target = vfs::path_buf();
    let joined = |done: &[String]| {
        let mut real = String::from(base.trim_end_matches('/'));
        for c in done {
            real.push('/');
            real.push_str(c);
        }
        if real.is_empty() {
            real.push('/');
        }
        real
    };
    while let Some(c) = todo.pop() {
        match c.as_str() {
            "" | "." => continue,
            ".." => {
                done.pop().ok_or(PathError::Unresolved)?;
                continue;
            }
            _ => done.push(c),
        }
        if todo.is_empty() && !follow_last {
            continue;
        }
        let Some(tn) = vfs::readlink(&joined(&done), &mut target) else {
            continue;
        };
        hops += 1;
        let target = core::str::from_utf8(&target[..tn]).map_err(|_| PathError::Unresolved)?;
        if hops > MAX_SYMLINKS || target.is_empty() || target.starts_with('/') {
            return Err(PathError::Unresolved);
        }
        // The target replaces the link, relative to the directory holding it.
        done.pop();
        todo.extend(target.rsplit('/').map(String::from));
    }
    let real = joined(&done);
    match real.len() <= vfs::PATH_MAX {
        true => Ok(real),
        false => Err(PathError::TooLong),
    }
}

fn reject_mkdir(_path: &str) -> bool {
    false
}
fn reject_rmdir(_path: &str) -> bool {
    false
}
fn reject_unlink(_path: &str) -> bool {
    false
}
fn reject_rename(_old: &str, _new: &str) -> bool {
    false
}
fn reject_symlink(_target: &str, _linkpath: &str) -> bool {
    false
}
fn reject_readlink(_path: &str, _buf: &mut [u8]) -> Option<usize> {
    None
}

fn ro_ops(
    lookup: fn(&str) -> Option<&'static [u8]>,
    stat: fn(&str) -> Option<StatInfo>,
    listdir: fn(&str, &mut [u8]) -> usize,
    register: fn(&str, &'static [u8]) -> bool,
    create: fn(&str) -> bool,
    truncate: fn(&str) -> bool,
    read: fn(&str, usize, &mut [u8]) -> usize,
    write: fn(&str, usize, &[u8]) -> Result<usize, WriteError>,
) -> vfs::MountOps {
    vfs::MountOps {
        lookup,
        stat,
        listdir,
        register,
        create,
        truncate,
        read,
        write,
        mkdir: reject_mkdir,
        rmdir: reject_rmdir,
        unlink: reject_unlink,
        rename: reject_rename,
        symlink: reject_symlink,
        readlink: reject_readlink,
        poll: None,
        write_wakes: None,
        set_times: None,
        set_size: None,
        files: None,
        statfs: None,
        waits: None,
        text: None,
        writable: false,
    }
}

fn rw_ops(
    lookup: fn(&str) -> Option<&'static [u8]>,
    stat: fn(&str) -> Option<StatInfo>,
    listdir: fn(&str, &mut [u8]) -> usize,
    register: fn(&str, &'static [u8]) -> bool,
    create: fn(&str) -> bool,
    truncate: fn(&str) -> bool,
    read: fn(&str, usize, &mut [u8]) -> usize,
    write: fn(&str, usize, &[u8]) -> Result<usize, WriteError>,
    mkdir: fn(&str) -> bool,
    rmdir: fn(&str) -> bool,
    unlink: fn(&str) -> bool,
    rename: fn(&str, &str) -> bool,
    symlink: fn(&str, &str) -> bool,
    readlink: fn(&str, &mut [u8]) -> Option<usize>,
) -> vfs::MountOps {
    vfs::MountOps {
        lookup,
        stat,
        listdir,
        register,
        create,
        truncate,
        read,
        write,
        mkdir,
        rmdir,
        unlink,
        rename,
        symlink,
        readlink,
        poll: None,
        write_wakes: None,
        set_times: None,
        set_size: None,
        files: None,
        statfs: None,
        waits: None,
        text: None,
        writable: true,
    }
}

/// Mount rootfs at `/` (the image's files, read-only), tmpfs at `/tmp/`,
/// devfs at `/dev/` with ptsfs at `/dev/pts/` and evfs at `/dev/event/`,
/// `/dev/timer/`, `/dev/wait/` and `/dev/sig/`, procfs at `/proc/`; bind
/// `/dev/shm`.
pub fn init() {
    vfs::mount(
        "rootfs",
        "",
        vfs::MountOps {
            statfs: Some(rootfs::statfs),
            ..ro_ops(
                rootfs::lookup,
                rootfs::stat,
                rootfs::listdir_at,
                rootfs::register,
                rootfs::create,
                rootfs::truncate,
                rootfs::read,
                rootfs::write,
            )
        },
    );
    vfs::mount(
        "tmpfs",
        "tmp",
        vfs::MountOps {
            set_times: Some(tmpfs::set_times),
            set_size: Some(tmpfs::set_size),
            files: Some(tmpfs::FILES),
            statfs: Some(tmpfs::statfs),
            ..rw_ops(
                tmpfs::lookup,
                tmpfs::stat,
                tmpfs::listdir_at,
                tmpfs::register,
                tmpfs::create,
                tmpfs::truncate,
                tmpfs::read,
                tmpfs::write,
                tmpfs::mkdir,
                tmpfs::rmdir,
                tmpfs::unlink,
                tmpfs::rename,
                tmpfs::symlink,
                tmpfs::readlink,
            )
        },
    );
    // Device nodes are fixed; mutation ops stay rejected.
    {
        let mut ops = rw_ops(
            devfs::lookup,
            devfs::stat,
            devfs::listdir_at,
            devfs::register,
            devfs::create,
            devfs::truncate,
            devfs::read,
            devfs::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        );
        ops.poll = Some(devfs::poll);
        ops.write_wakes = Some(devfs::write_wakes);
        ops.waits = Some(devfs::read_waits);
        vfs::mount("devfs", "dev", ops);
    }
    // The ptys: /dev/pts/clone and /dev/pts/N/{master,data,ctl}. Only ctl
    // is read and written here (fds on the ends route via crate::task).
    vfs::mount(
        "ptsfs",
        "dev/pts",
        rw_ops(
            ptsfs::lookup,
            ptsfs::stat,
            ptsfs::listdir_at,
            ptsfs::register,
            ptsfs::create,
            ptsfs::truncate,
            ptsfs::read,
            ptsfs::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        ),
    );
    // The event counters, the timers, the wait sets and the signal fds
    // (docs/events.md): /dev/event, /dev/timer, /dev/wait and /dev/sig,
    // each clone and N/{data,ctl,status}; fds on data route via
    // crate::task like a pty's.
    vfs::mount(
        "evfs",
        "dev/event",
        rw_ops(
            evfs::event::lookup,
            evfs::event::stat,
            evfs::event::listdir_at,
            evfs::event::register,
            evfs::event::create,
            evfs::event::truncate,
            evfs::event::read,
            evfs::event::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        ),
    );
    vfs::mount(
        "evfs",
        "dev/timer",
        rw_ops(
            evfs::timer::lookup,
            evfs::timer::stat,
            evfs::timer::listdir_at,
            evfs::timer::register,
            evfs::timer::create,
            evfs::timer::truncate,
            evfs::timer::read,
            evfs::timer::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        ),
    );
    vfs::mount(
        "evfs",
        "dev/wait",
        rw_ops(
            evfs::wait::lookup,
            evfs::wait::stat,
            evfs::wait::listdir_at,
            evfs::wait::register,
            evfs::wait::create,
            evfs::wait::truncate,
            evfs::wait::read,
            evfs::wait::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        ),
    );
    vfs::mount(
        "evfs",
        "dev/sig",
        rw_ops(
            evfs::sig::lookup,
            evfs::sig::stat,
            evfs::sig::listdir_at,
            evfs::sig::register,
            evfs::sig::create,
            evfs::sig::truncate,
            evfs::sig::read,
            evfs::sig::write,
            reject_mkdir,
            reject_rmdir,
            reject_unlink,
            reject_rename,
            reject_symlink,
            reject_readlink,
        ),
    );
    vfs::mount(
        "procfs",
        "proc",
        vfs::MountOps {
            text: Some(procfs::text),
            ..rw_ops(
                procfs::lookup,
                procfs::stat,
                procfs::listdir_at,
                procfs::register,
                procfs::create,
                procfs::truncate,
                procfs::read,
                procfs::write,
                reject_mkdir,
                reject_rmdir,
                reject_unlink,
                reject_rename,
                reject_symlink,
                procfs::readlink,
            )
        },
    );
    // POSIX shared memory (`shm_open`, `memfd_create`): `/dev/shm` is a
    // directory of the tmpfs (`/tmp/.shm`, label `tmp`), bound there; devfs
    // holds no files of its own.
    tmpfs::mkdir(".shm");
    vfs::bind("/tmp/.shm", "/dev/shm");
}

/// Unpack the initramfs into rootfs.
pub fn init_limine() {
    rootfs::init_limine();
}


/// Register a generated `/proc/<name>` node (used by loadable modules).
pub fn procfs_register(name: &str, data: &'static [u8]) -> bool {
    procfs::register_dynamic(name, data)
}

pub fn procfs_set_writer(
    name: &str,
    writer: Option<unsafe extern "C" fn(*const u8, usize) -> i32>,
) -> bool {
    procfs::set_writer(name, writer)
}

pub fn procfs_set_reader(
    name: &str,
    reader: Option<unsafe extern "C" fn(*mut u8, usize) -> i32>,
) -> bool {
    procfs::set_reader(name, reader)
}
