//! Usermode: nested `user/init` ELF, per-process page tables, syscalls.

mod aspace;
mod at;
mod enter;
mod image;
mod syscall;
mod uaccess;
pub use aspace::*;
pub mod cow;
pub use enter::*;
use image::*;
pub use image::AuxV;
pub use syscall::*;
pub use uaccess::*;

use alloc::vec::Vec;
use core::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use spin::Mutex;

use crate::fs;
use crate::mm;
use crate::modules::elf;
use crate::task;

/// Linux mmap prot/flags (newlib + tcc).
const PROT_READ: usize = 1;
pub(crate) const PROT_WRITE: usize = 2;
const PROT_EXEC: usize = 4;
/// The protection bits `mmap` and `mprotect` take: the rest of a region's
/// `prot` word is the kernel's ([`task::MmapRegion`]).
const PROT_MASK: usize = PROT_READ | PROT_WRITE | PROT_EXEC;
const MAP_SHARED: usize = 0x01;
const MAP_PRIVATE: usize = 0x02;
const MAP_FIXED: usize = 0x10;
const MAP_ANON: usize = 0x20;

pub use crate::arch::{DEFAULT_USER_BASE, HEAP_PAGES, MMAP_AREA_PAGES, USER_STACK_PAGES, USER_WINDOW};
pub const PAGE: usize = 4096;
/// The largest image a process may have, loaded into a fresh address space
/// (`load_user_elf`: also an exec to another base, an `ET_EXEC` image's, which
/// cannot grow the old one in place) or grown into the current one
/// (`expand_user_elf`): uutils, ripgrep, git at ~1080 pages; python's
/// interpreter with its modules' libraries at ~3140, 12.9 MiB, the largest:
/// 16 MiB, `EXEC_FILE_MAX`. An image's frames are the process's own (a fork
/// shares them copy-on-write), and the scratch it is realized in
/// (`ELF_SCRATCH_BYTES`) grows once to the largest image run, a contiguous
/// run of bump frames. `docs/linux-compat.md` states the limit.
const MAX_ELF_PAGES: usize = 4096;

/// The current process's resident memory in KiB: the pages mapped now
/// (`aspace::resident_pages`), for `/proc/self/statm`.
pub fn resident_kib() -> u64 {
    let (base, span, stack_off) = task::current_user_map();
    let mmap = task::mmap_regions();
    aspace::resident_pages(task::current_aspace(), base, span, stack_off, task::current_brk(), &mmap) * (PAGE / 1024) as u64
}

/// In-place `reload_user_elf` scratch and mapping cap (a small C program;
/// bigger images, the sbase multicall ELF among them, take a fresh mapping).
const MAX_RELOAD_PAGES: usize = 40;
/// Minimum code pages reserved below the user stack so post-fork `exec` can
/// `reload_user_elf` the small newlib ELFs (the C smokes).
const USER_EXEC_RELOAD_PAGES: usize = 36;
/// Longest path a syscall takes or resolves (`fs::vfs::PATH_MAX`).
const MAX_PATH: usize = fs::vfs::PATH_MAX;
/// exec argument and environment limits: at most this many strings each, and
/// this many bytes for all of them together (NULs included), which also bounds
/// what the new image's stack gives up to them.
pub(crate) const MAX_ARGC: usize = 1024;
pub(crate) const MAX_ENVC: usize = 1024;
pub(crate) const MAX_EXEC_STRINGS: usize = 128 * 1024;
/// The pages at the top of the main thread's stack an exec maps: room for
/// the arguments and the environment (`MAX_EXEC_STRINGS` and their
/// pointers), which are written before the address space is the current
/// one. The pages below get their frames on first touch (`fault_in`), down
/// to `USER_STACK_PAGES`.
pub(crate) const STACK_MAPPED_PAGES: usize = 64;
const _: () = assert!(
    STACK_MAPPED_PAGES <= USER_STACK_PAGES
        && MAX_EXEC_STRINGS + (MAX_ARGC + MAX_ENVC + 64) * 8 + PAGE <= STACK_MAPPED_PAGES * PAGE
);
/// How far below `stack_off` plus the stack's size its mapped top starts.
pub(crate) const STACK_UNMAPPED_PAGES: usize = USER_STACK_PAGES - STACK_MAPPED_PAGES;
const SYSERR: usize = usize::MAX;
/// open(2) of a FIFO for writing with O_NONBLOCK and no reader (ENXIO).
const SYSERR_ENXIO: usize = usize::MAX - 2;
/// An `O_CREAT|O_EXCL` open of a name that is taken (EEXIST).
const SYSERR_EEXIST: usize = usize::MAX - 4;
/// An `O_NOFOLLOW` open of a symlink (ELOOP).
const SYSERR_ELOOP: usize = usize::MAX - 6;
/// An `O_DIRECTORY` open of something else (ENOTDIR).
const SYSERR_ENOTDIR: usize = usize::MAX - 7;
/// A file lock someone else holds, asked for without waiting (EAGAIN).
const SYSERR_EAGAIN: usize = usize::MAX - 8;
/// `setpgid` of a child that has exec'd (`myos_abi::MYOS_SYSERR_EACCES`).
const SYSERR_EACCES: usize = usize::MAX - 9;
/// A path longer than [`MAX_PATH`], as given or once resolved
/// (ENAMETOOLONG, `myos_abi::MYOS_SYSERR_ENAMETOOLONG`).
const SYSERR_ENAMETOOLONG: usize = myos_abi::MYOS_SYSERR_ENAMETOOLONG;
/// A rename from one mount to another (EXDEV, `myos_abi::MYOS_SYSERR_EXDEV`).
const SYSERR_EXDEV: usize = myos_abi::MYOS_SYSERR_EXDEV;
/// The first process, from the initramfs.
const INIT_PATH: &str = "/bin/custom/init";

static USERS_ALIVE: AtomicUsize = AtomicUsize::new(0);

static DID_SPAWN: AtomicBool = AtomicBool::new(false);


/// Enable user mode on the BSP.
pub fn init() {
    crate::arch::user_init();
}

/// Per-CPU user-mode enable.
pub fn ap_init() {
    crate::arch::user_ap_init();
}

/// Load `/bin/custom/init` from rootfs and spawn it.
pub fn spawn_init() {
    let Some(elf) = crate::fs::lookup(INIT_PATH) else {
        panic!("no {INIT_PATH}: the initramfs carries init");
    };
    let base = image_base(elf).expect("init ELF");
    let (aspace, entry, span, off) = load_user_elf(elf, base, true).expect("init ELF");
    let (rsp, argv) = build_argv_stack(aspace, base, off, &[], &[], &[], &[]).expect("init stack");
    task::spawn_user(aspace, entry, rsp, base, span, off, 0, argv);
    USERS_ALIVE.fetch_add(1, Ordering::SeqCst);
    DID_SPAWN.store(true, Ordering::SeqCst);
}

/// Scratch for `load_user_elf` / `reload_user_elf` / `expand_user_elf`.
///
/// Backed by bump-allocator frames (HHDM-contiguous), not kernel `.bss`.
/// Putting `MAX_ELF_PAGES` pages in BSS grew the Limine-loaded image by ~1.5
/// MiB and let the frame bump walk into the kernel physical range on AArch64.
///
/// Allocate only as many contiguous frames as this call needs (grow on demand
/// up to [`MAX_ELF_PAGES`]). Always grabbing the max made UEFI init fail
/// (a 3072-page cap for feat_common_core uutils).
const ELF_SCRATCH_BYTES: usize = MAX_ELF_PAGES * PAGE;
// Image, stack, heap and mmap window must fit the per-process span.
const _: () = assert!(
    MAX_ELF_PAGES + USER_STACK_PAGES + HEAP_PAGES + MMAP_AREA_PAGES <= crate::arch::USER_SPAN_PAGES
);

pub fn both_exited() -> bool {
    DID_SPAWN.load(Ordering::SeqCst) && USERS_ALIVE.load(Ordering::SeqCst) == 0
}

pub fn note_exit() {
    USERS_ALIVE.fetch_sub(1, Ordering::SeqCst);
}

pub fn note_fork() {
    USERS_ALIVE.fetch_add(1, Ordering::SeqCst);
}

const S_IFDIR: u32 = 0o040000;
