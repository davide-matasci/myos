//! The process block: what the threads of a process share, kept on the heap
//! and reached through the leader's slot. The scheduler's own record of a
//! thread is the (small, `Copy`) [`Task`]; this is the large, per-process
//! part — the fd table, the address-space layout, cwd and namespace, mmap
//! regions, job control, signal dispositions and the security context —
//! allocated when a process starts and freed when its slot is recycled.

use alloc::boxed::Box;
use alloc::vec::Vec;

use super::*;

/// Per-process state (see the module doc). Only the leader slot of a
/// process has one; its threads reach it through `Task::tgid`.
pub(super) struct Process {
    pub fds: [FdEntry; MAX_FDS],
    /// Fd `i` closes at exec (`FD_CLOEXEC`). Inherited on fork; false for
    /// a free fd (`fd::fd_close` and `fd_dup2` clear it).
    pub cloexec: [bool; MAX_FDS],
    /// Fd `i`, free still, is an open's under way (`fd::fd_open`): no other
    /// gets it ([`Process::free_fd`]). Not the child's on fork.
    pub opening: [bool; MAX_FDS],
    pub user_base: u64,
    pub image_span: usize,
    pub stack_off: u64,
    pub user_argc: usize,
    pub user_argv: usize,
    /// Current program break (end of heap).
    pub brk_cur: u64,
    /// Basename from the last successful exec (multicall argv[0] fallback).
    pub exec_name: [u8; 32],
    pub exec_name_len: u8,
    /// The real path of the program it runs, the file its last exec
    /// loaded (a script's interpreter): `/proc/self/exe`. Empty before an
    /// exec and for a kernel thread.
    pub exe: alloc::string::String,
    /// The name that exec was given, in the process's own view of the
    /// tree: the one `/proc/self/exe` answers with in a namespace where
    /// several bindings lead to the file (an app's tools that are links
    /// to one program).
    pub exe_name: alloc::string::String,
    /// The cwd's directory (`task::cwd`), which it follows wherever it moves;
    /// `None` for one a namespace makes up. Survives exec; shared on fork.
    pub cwd_node: Option<crate::fs::Vnode>,
    /// The cwd as an absolute path in the process's view when it was set:
    /// what it is without a node. Starts with `/`; empty for `/` itself (a
    /// fresh process, before its first `chdir`).
    pub cwd: alloc::string::String,
    /// The mmap regions (in the window after the brk heap), sorted by
    /// address, none empty; at most [`MAX_MMAP_REGIONS`].
    pub mmap: Vec<MmapRegion>,
    /// The files the regions page in from, at most [`MAX_MAPPED_FILES`]
    /// (grown as files are mapped); an entry no region names is let go
    /// when a mapping goes (`vm::prune_files`), at exec and at exit.
    pub mapped_files: Vec<Option<crate::fs::Vnode>>,
    /// Session id (slot of the session leader). Inherited on fork. New
    /// spawns start as their own session (`sid == slot`); `setsid` creates a
    /// fresh session for a forked child.
    pub sid: usize,
    /// Process group id (slot of the group leader). Inherited on fork. New
    /// spawns start in their own group (`pgid == slot`); `setsid` also puts
    /// the caller in a new group (`pgid = pid`).
    pub pgid: usize,
    /// It has exec'd since it was forked: its parent may no longer move it
    /// to another process group (`setpgid`: `EACCES`).
    pub execd: bool,
    /// Controlling terminal attached (phase-1: system console only).
    /// Inherited on fork; set by TIOCSCTTY; cleared by SYS_SETSID.
    pub has_ctty: bool,
    /// Ignored signals bitmask (SIGKILL cannot be ignored). See `signal`.
    pub sig_ignored: u32,
    /// The signal it gets when its parent ends (Linux's
    /// `PR_SET_PDEATHSIG`, `task::set_pdeath_signal`); 0: none. Kept across
    /// exec; a forked child starts without one.
    pub pdeath_sig: u8,
    /// What the process can name (`None`: the whole tree). Inherited on
    /// fork, kept across exec; `cwd` is a path in it. Never changed in
    /// place: a syscall works on the one it took a reference to
    /// (`task::with_ns`), off the task table's lock.
    pub ns: Option<alloc::sync::Arc<super::ns::Namespace>>,
    /// The user and domain it runs as (`crate::sec`). Inherited on fork;
    /// exec and `setuser` change it.
    pub ctx: crate::sec::Ctx,
    /// Nanoseconds of CPU time of its threads that have ended (`acct`).
    pub ended_cpu_ns: u64,
    /// The page faults of its threads that have ended (`acct`).
    pub ended_faults: u64,
    /// Nanoseconds of CPU time of its children it has reaped, theirs
    /// included (`wait`).
    pub child_cpu_ns: u64,
    /// Its POSIX timers (`timer_create`, `sched::ptimer_create`). Neither
    /// inherited on fork nor kept across exec.
    pub timers: [PTimer; MAX_PTIMERS],
}

/// The POSIX timers a process may have at once.
pub const MAX_PTIMERS: usize = 16;

/// A POSIX timer (`used`: not a free entry): the signal it sends (0:
/// none, `SIGEV_NONE`) to the thread `tid` (the leader for one directed at
/// the process) at monotonic ns `at` (0: disarmed), then every `every` ns
/// (0: once); `overrun` counts the expiries the last signal stood for
/// beyond its own (`timer_getoverrun`).
#[derive(Clone, Copy)]
pub struct PTimer {
    pub used: bool,
    pub sig: u8,
    pub tid: u16,
    pub overrun: u32,
    pub at: u64,
    pub every: u64,
}

impl PTimer {
    pub const FREE: PTimer = PTimer { used: false, sig: 0, tid: 0, overrun: 0, at: 0, every: 0 };
}

impl Process {
    /// The lowest fd from `min` up that is free to give out.
    pub fn free_fd(&self, min: usize) -> Option<usize> {
        (min..MAX_FDS).find(|&i| self.fds[i] == FdEntry::Empty && !self.opening[i])
    }
}

/// A fresh process: no fds, cwd `/`, no chroot, its own session and group
/// (set by the spawner).
static EMPTY_PROC: Process = Process {
    fds: [FdEntry::Empty; MAX_FDS],
    cloexec: [false; MAX_FDS],
    opening: [false; MAX_FDS],
    user_base: 0,
    image_span: 0,
    stack_off: 0,
    user_argc: 0,
    user_argv: 0,
    brk_cur: 0,
    exec_name: [0; 32],
    exec_name_len: 0,
    exe: alloc::string::String::new(),
    exe_name: alloc::string::String::new(),
    cwd_node: None,
    cwd: alloc::string::String::new(),
    mmap: Vec::new(),
    mapped_files: Vec::new(),
    sid: 0,
    pgid: 0,
    execd: false,
    has_ctty: false,
    sig_ignored: 0,
    pdeath_sig: 0,
    ns: None,
    ctx: crate::sec::Ctx::BOOT,
    ended_cpu_ns: 0,
    ended_faults: 0,
    child_cpu_ns: 0,
    timers: [PTimer::FREE; MAX_PTIMERS],
};

/// A new, empty process block (heap; never staged on the kernel stack: a
/// `Process` is several KiB). The bitwise copy of [`EMPTY_PROC`] is sound:
/// its owning fields, the empty `mmap`, `ns`, `mapped_files`, `exe`, `cwd`
/// and `cwd_node`, own nothing.
pub(super) fn new_process() -> Box<Process> {
    let mut b = Box::<Process>::new_uninit();
    unsafe {
        core::ptr::copy_nonoverlapping(&EMPTY_PROC, b.as_mut_ptr(), 1);
        b.assume_init()
    }
}

/// A forked child's process block: a copy of `src` with the fds re-opened
/// (shared file positions and pipes), the exec name cleared.
pub(super) fn fork_process(src: &Process) -> Box<Process> {
    let mut b = Box::<Process>::new_uninit();
    let mut b = unsafe {
        let p = b.as_mut_ptr();
        core::ptr::copy_nonoverlapping(src, p, 1);
        // The bitwise copy shares `src`'s region list, namespace, mapped
        // files and cwd: give the child its own.
        core::ptr::write(&raw mut (*p).mmap, src.mmap.clone());
        core::ptr::write(&raw mut (*p).ns, src.ns.clone());
        core::ptr::write(&raw mut (*p).mapped_files, src.mapped_files.clone());
        core::ptr::write(&raw mut (*p).cwd_node, src.cwd_node.clone());
        core::ptr::write(&raw mut (*p).exe, src.exe.clone());
        core::ptr::write(&raw mut (*p).exe_name, src.exe_name.clone());
        core::ptr::write(&raw mut (*p).cwd, src.cwd.clone());
        b.assume_init()
    };
    for fd in b.fds.iter_mut() {
        *fd = fd_clone(*fd);
    }
    b.opening = [false; MAX_FDS];
    b.exec_name = [0; 32];
    b.exec_name_len = 0;
    b.execd = false;
    b.pdeath_sig = 0;
    b.ended_cpu_ns = 0;
    b.ended_faults = 0;
    b.child_cpu_ns = 0;
    b.timers = [PTimer::FREE; MAX_PTIMERS];
    b
}

/// The task table under the `TASKS` lock: every slot's scheduler record and
/// the process block of the slots that lead a process.
pub(super) struct TaskTable {
    tasks: [Task; MAX_TASKS],
    procs: [Option<Box<Process>>; MAX_TASKS],
    /// Changes whenever a slot is freed for another task. Code that drops
    /// `TASKS` while referring to a task uses this to reject a recycled slot.
    generations: [u64; MAX_TASKS],
    /// One past the highest slot ever changed: the slots above it were
    /// never used, and the scans of every task stop there ([`Self::slots`]).
    high: usize,
}

impl TaskTable {
    pub const fn new() -> Self {
        Self {
            tasks: [EMPTY; MAX_TASKS],
            procs: [const { None }; MAX_TASKS],
            generations: [0; MAX_TASKS],
            high: 0,
        }
    }

    /// The slots that may hold a task: the ones up to the highest ever
    /// used. A scan of every task needs no more.
    pub fn slots(&self) -> core::ops::Range<usize> {
        0..self.high
    }

    pub fn iter(&self) -> core::slice::Iter<'_, Task> {
        self.tasks.iter()
    }

    pub fn iter_mut(&mut self) -> core::slice::IterMut<'_, Task> {
        self.tasks.iter_mut()
    }

    /// The lifetime of the task currently occupying `slot`.
    pub fn generation(&self, slot: usize) -> u64 {
        self.generations[slot]
    }

    /// The process block of leader slot `pid` (a user process).
    pub fn proc(&self, pid: usize) -> &Process {
        match self.procs[pid].as_deref() {
            Some(p) => p,
            None => self.no_proc(pid),
        }
    }

    /// The process block of slot `pid`, if it leads a process.
    pub fn proc_opt_mut(&mut self, pid: usize) -> Option<&mut Process> {
        self.procs.get_mut(pid).and_then(|p| p.as_deref_mut())
    }

    pub fn proc_mut(&mut self, pid: usize) -> &mut Process {
        if self.procs[pid].is_none() {
            self.no_proc(pid);
        }
        self.procs[pid].as_deref_mut().unwrap()
    }

    /// A slot that leads no process was asked for its block: a kernel
    /// thread, an idle task and a non-leader thread have none, a recycled
    /// slot lost its; say which and who was running.
    fn no_proc(&self, pid: usize) -> ! {
        let t = &self.tasks[pid];
        panic!(
            "task slot {pid} has no process block (state {} user_rip {:#x} tgid {} ppid {}; current slot {} on cpu {})",
            t.state as u8,
            t.user_rip,
            t.tgid,
            t.ppid,
            super::current_slot(),
            crate::smp::cpu_id(),
        )
    }

    /// The process block of slot `pid`, if it leads a process (kernel
    /// threads, idle tasks and non-leader threads have none).
    pub fn proc_opt(&self, pid: usize) -> Option<&Process> {
        self.procs.get(pid).and_then(|p| p.as_deref())
    }

    /// Give slot `slot` the process block `p` (it becomes a process leader).
    pub fn install_proc(&mut self, slot: usize, p: Box<Process>) {
        self.high = self.high.max(slot + 1);
        self.procs[slot] = Some(p);
    }

    /// Ignored-signal mask of the process led by `pid` (0 for a slot that
    /// leads none).
    pub fn sig_ignored(&self, pid: usize) -> u32 {
        self.proc_opt(pid).map_or(0, |p| p.sig_ignored)
    }

    /// Free slot `slot` for reuse: back to [`EMPTY`] (keeping its kernel
    /// stack, see `claim_slot`) and without a process block.
    pub fn recycle(&mut self, slot: usize) {
        let stack_base = self.tasks[slot].stack_base;
        self.generations[slot] = self.generations[slot]
            .checked_add(1)
            .expect("task slot generation overflow");
        self.tasks[slot] = EMPTY;
        self.tasks[slot].stack_base = stack_base;
        self.procs[slot] = None;
        super::sched::forget_frame(slot);
        super::sched::unqueue(slot);
    }
}

impl core::ops::Index<usize> for TaskTable {
    type Output = Task;
    fn index(&self, i: usize) -> &Task {
        &self.tasks[i]
    }
}

impl core::ops::IndexMut<usize> for TaskTable {
    fn index_mut(&mut self, i: usize) -> &mut Task {
        self.high = self.high.max(i + 1);
        &mut self.tasks[i]
    }
}
