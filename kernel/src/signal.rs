//! Process signals.
//!
//! Per-task state (pending / ignored / blocked bits, caught handlers) lives in
//! [`crate::task`]; this module holds the policy:
//!
//! - **Numbers** are newlib's (BSD-style: `SIGCHLD = 20`, `SIGUSR1 = 30`),
//!   which libgloss, the ports and rustix_compat are all built against.
//! - **Default actions**: terminate, except the signals POSIX says to ignore
//!   (`SIGCHLD`, `SIGURG`, `SIGWINCH`, `SIGCONT`). There is no job control,
//!   so the stop signals are ignored too.
//! - **Delivery** happens on the way out of a syscall ([`on_syscall_exit`]).
//!   For a caught signal the kernel writes a [`frame`](FRAME_WORDS) below the
//!   user stack pointer and resumes at the libc trampoline registered with
//!   `sigaction`. The trampoline saves every other register (integer and
//!   FP), calls the handler, restores them and calls `SYS_SIGRETURN`, which
//!   puts back the signal mask, PC, SP and the interrupted syscall's result.
//! - **Blocking syscalls** stop waiting when a signal would act
//!   ([`interrupt_wait`]) and return `EINTR`, or restart for `SA_RESTART`.
//!
//! - **Faults** (an undefined instruction, a bad access, a divide by zero)
//!   raise `SIGILL`, `SIGSEGV`, `SIGBUS`, `SIGFPE` or `SIGTRAP` at once, from
//!   the trap's own registers ([`on_fault`]); the handler returns to the
//!   faulting instruction.
//!
//! A task looping in user mode without making syscalls gets its signals
//! when an interrupt preempts it, from the interrupt's trap frame
//! ([`on_user_interrupt`]); the sender IPIs the CPU running it so that the
//! interrupt comes at once.

use core::sync::atomic::{AtomicUsize, Ordering};

use crate::task::{self, SigNext};
use crate::user::SyscallRegs;

pub const SIGHUP: u32 = 1;
pub const SIGINT: u32 = 2;
pub const SIGILL: u32 = 4;
pub const SIGTRAP: u32 = 5;
/// Not raised on riscv64, whose arithmetic does not trap.
#[allow(dead_code)]
pub const SIGFPE: u32 = 8;
pub const SIGKILL: u32 = 9;
pub const SIGBUS: u32 = 10;
pub const SIGSEGV: u32 = 11;
/// A write to a pipe or FIFO every reader has closed (`EPIPE` with it).
pub const SIGPIPE: u32 = 13;
pub const SIGALRM: u32 = 14;
pub const SIGTERM: u32 = 15;
pub const SIGURG: u32 = 16;
pub const SIGSTOP: u32 = 17;
pub const SIGTSTP: u32 = 18;
pub const SIGCONT: u32 = 19;
pub const SIGCHLD: u32 = 20;
pub const SIGTTIN: u32 = 21;
pub const SIGTTOU: u32 = 22;
pub const SIGWINCH: u32 = 28;

/// `SIG_DFL`.
pub const HANDLER_DFL: usize = 0;
/// `SIG_IGN` (refused for `SIGKILL` / `SIGSTOP`).
pub const HANDLER_IGN: usize = 1;

/// `sa_flags` bits (myos `<sys/signal.h>`; Linux values except `SA_SIGINFO`,
/// which is newlib's). Handlers always get `(signo, &siginfo, NULL)`, so
/// `SA_SIGINFO` needs no special casing.
pub const SA_RESTART: u32 = 0x1000_0000;
pub const SA_NODEFER: u32 = 0x4000_0000;
pub const SA_RESETHAND: u32 = 0x8000_0000;
/// On `SIGCHLD`: children leave no zombie (the kernel reaps them, as when
/// `SIGCHLD` is ignored). Not Linux's 2, which is newlib's `SA_SIGINFO`.
pub const SA_NOCLDWAIT: u32 = myos_abi::MYOS_SA_NOCLDWAIT;

/// The `si_code` of a fault's signal (POSIX's names, Linux's values, which
/// the myos headers of newlib and mlibc take too). Each arch raises some.
#[allow(dead_code)]
pub mod code {
    pub const ILL_ILLOPC: u32 = 1;
    pub const ILL_ILLOPN: u32 = 2;
    pub const FPE_INTDIV: u32 = 1;
    pub const FPE_FLTDIV: u32 = 3;
    pub const FPE_FLTOVF: u32 = 4;
    pub const FPE_FLTUND: u32 = 5;
    pub const FPE_FLTRES: u32 = 6;
    pub const FPE_FLTINV: u32 = 7;
    /// An FP exception whose cause the hardware does not say.
    pub const FPE_FLTUNK: u32 = 14;
    pub const SEGV_MAPERR: u32 = 1;
    pub const SEGV_ACCERR: u32 = 2;
    pub const BUS_ADRALN: u32 = 1;
    pub const TRAP_BRKPT: u32 = 1;
    pub const TRAP_TRACE: u32 = 2;
    /// Raised by the kernel for no reason the codes above name (x86 `#GP`).
    pub const SI_KERNEL: u32 = 0x80;
}

/// Returned by a syscall interrupted by a caught signal (libgloss: `EINTR`).
pub const SYSERR_EINTR: usize = usize::MAX - 3;

/// Default action of `sig`: true = terminate, false = ignore.
pub fn default_terminates(sig: u32) -> bool {
    !matches!(
        sig,
        SIGURG | SIGSTOP | SIGTSTP | SIGCONT | SIGCHLD | SIGTTIN | SIGTTOU | SIGWINCH
    )
}

/// Task id currently blocked in [`crate::input::read`], or `usize::MAX` if none.
///
/// Phase-1 foreground for `^C`: prefer this task's process group; if nobody is
/// in a console read, fall back to the last console reader's process group
/// (so `^C` still reaches a foreground child while the shell is blocked in
/// `wait`), then to every live user task with `has_ctty`.
static INPUT_READER: AtomicUsize = AtomicUsize::new(usize::MAX);

/// Process group of the last task that blocked in `input::read`, or `usize::MAX`
/// if none so far. Kept across [`leave_input_read`] so a `^C` typed while a
/// foreground child runs (nobody is reading the console) still interrupts
/// the shell's process group — the shell ignores SIGINT (interactive oksh) and
/// the child dies, exactly like a real tty foreground job.
static LAST_INPUT_PGID: AtomicUsize = AtomicUsize::new(usize::MAX);

/// Mark the current task as blocked in console `input::read` (for `^C` fg).
pub fn enter_input_read() {
    let id = task::current_pid();
    INPUT_READER.store(id, Ordering::SeqCst);
    if let Some(pgid) = task::task_pgid(id) {
        LAST_INPUT_PGID.store(pgid, Ordering::SeqCst);
    }
}

/// Clear the console-read marker. [`LAST_INPUT_PGID`] persists so `^C` keeps
/// working while a foreground child runs (see its doc comment).
pub fn leave_input_read() {
    INPUT_READER.store(usize::MAX, Ordering::SeqCst);
}

/// An interrupt that preempted user mode is about to return there, to the
/// registers in its trap frame `regs`: the task's pending signals act now,
/// as at a syscall's exit. A thread spinning in user mode never reaches
/// one, and the signal would wait for its next syscall (a `kill` of a
/// `sleep` still starting up slept its whole 300 s in CI #2315): one whose
/// action is to terminate ends the task, a caught one runs its handler
/// from the frame, and the handler's return resumes the interrupted
/// instruction with its registers, as after a fault ([`on_fault`]). The
/// sender kicks the CPU the task runs on so that this happens at once
/// (`task::signal_send`), not at its next tick.
pub fn on_user_interrupt(regs: &mut SyscallRegs) {
    let id = task::current_id();
    match task::signal_next(id) {
        SigNext::None => {}
        SigNext::Terminate(sig) => terminate(sig),
        SigNext::Deliver {
            sig,
            from,
            act,
            tramp,
            old_blocked,
        } => {
            let info = Info { sig, code: 0, addr: 0, from };
            let ret = deliver(regs, info, &act, tramp, old_blocked, regs.pc(), regs.ret());
            regs.set_ret(ret);
        }
    }
}

/// True if the current task has a pending signal that would terminate it or
/// run a handler (so a blocking wait should end).
pub fn current_should_wake() -> bool {
    task::signal_wakeable(task::current_id())
}

/// For a blocking syscall's wait loop: true if a signal should end the wait,
/// in which case the syscall is marked interrupted and its (no-progress)
/// result becomes `EINTR` or a restart in [`on_syscall_exit`].
pub fn interrupt_wait() -> bool {
    let id = task::current_id();
    if task::signal_wakeable(id) {
        task::signal_mark_interrupted(id);
        true
    } else {
        false
    }
}

/// Send `sig` according to POSIX-ish pid rules:
/// - `pid > 0`: that task id
/// - `pid == 0`: current process group
/// - `pid < 0`: process group `-pid`
///
/// Returns `false` if `sig` is invalid or no matching live user task was found.
/// Signal 0 sends nothing: it only asks whether a target exists.
pub fn kill(pid: isize, sig: u32) -> bool {
    if sig > 31 {
        return false;
    }
    if sig == 0 {
        return match pid {
            1.. => task::signal_target(pid as usize)
                .is_some_and(|target| may_signal(&target) && task::signal_target_live(target)),
            0 => true,
            _ => {
                let pgid = pid.unsigned_abs();
                (0..task::task_slots()).any(|id| {
                    task::signal_group_target(id, pgid)
                        .is_some_and(|target| may_signal(&target) && task::signal_target_live(target))
                })
            }
        };
    }
    if pid > 0 {
        return task::signal_target(pid as usize)
            .is_some_and(|target| may_signal(&target) && task::signal_send_target(target, sig));
    }
    let pgid = if pid == 0 {
        let Some(pgid) = task::current_pgid() else {
            return false;
        };
        pgid
    } else {
        // pid < 0 → process group -pid
        pid.unsigned_abs()
    };
    // The members the caller may signal (docs/security.md: `proc(user)`).
    let mut any = false;
    for id in 0..task::task_slots() {
        if let Some(target) = task::signal_group_target(id, pgid) {
            if may_signal(&target) && task::signal_send_target(target, sig) {
                any = true;
            }
        }
    }
    any
}

/// The caller may signal task `id` (a process, or a thread of one: the
/// process's rules apply): itself, or one whose user's `proc(user)` label
/// its domain has `signal` on. A task that is no process's is nobody's to
/// signal.
fn may_signal(target: &task::SignalTarget) -> bool {
    // The policy is asked about the process by its number, so that it reads
    // the process's user under its own lock (a reload renumbers them); the
    // send then finds out whether that process is still the one resolved.
    target.tgid == task::current_pid() || crate::sec::may_signal(target.tgid)
}

/// Deliver `sig` to every live user task in process group `pgid`.
pub fn kill_pg(pgid: usize, sig: u32) -> bool {
    if sig == 0 || sig > 31 {
        return false;
    }
    let mut any = false;
    for id in 0..task::task_slots() {
        if let Some(target) = task::signal_group_target(id, pgid) {
            if task::signal_send_target(target, sig) {
                any = true;
            }
        }
    }
    any
}

fn send_one(id: usize, sig: u32) -> bool {
    task::signal_target(id).is_some_and(|target| task::signal_send_target(target, sig))
}

/// `^C` (byte `0x03`) from the console: `SIGINT` to the phase-1 foreground group.
///
/// Foreground choice (documented): pgid of the task blocked in `input::read`
/// when one exists; otherwise every live user task with a controlling tty.
pub fn handle_ctrl_c() {
    let reader = INPUT_READER.load(Ordering::SeqCst);
    if reader != usize::MAX {
        if let Some(pgid) = task::task_pgid(reader) {
            let _ = kill_pg(pgid, SIGINT);
            return;
        }
    }
    let last = LAST_INPUT_PGID.load(Ordering::SeqCst);
    if last != usize::MAX {
        // Foreground child phase: nobody is blocked on the console (the shell
        // sits in `wait`, the child in a socket/pipe poll). Interrupt the
        // shell's group — the shell ignores SIGINT, the child dies.
        let _ = kill_pg(last, SIGINT);
        return;
    }
    for id in 0..task::task_slots() {
        if task::task_has_ctty(id) {
            let _ = send_one(id, SIGINT);
        }
    }
}

// --- Delivery -------------------------------------------------------------

/// Signal frame the kernel writes below the user stack pointer, as `u64`
/// words. The libc trampoline starts with `sp` pointing at word 0 and must
/// call `SYS_SIGRETURN` with `sp` back at word 0.
const FRAME_WORDS: usize = 20;
const F_MAGIC: usize = 0;
/// Signal number (first handler argument).
const F_SIGNO: usize = 1;
/// Handler address.
const F_HANDLER: usize = 2;
/// Blocked mask to restore.
const F_MASK: usize = 3;
/// Interrupted context: where the syscall (or the faulting instruction)
/// returns to, its stack pointer, the result register's value, and the
/// syscall-number register (`x8` / `a7`).
const F_PC: usize = 4;
const F_SP: usize = 5;
const F_RET: usize = 6;
const F_NR_REG: usize = 7;
/// `siginfo_t` (newlib: `int si_signo; int si_code; union sigval si_value;
/// void *si_addr; pid_t si_pid; uid_t si_uid`), passed as the handler's
/// second argument; words 10..13.
const F_SIGINFO: usize = 10;
/// The registers the return path takes from the block that the trampoline
/// cannot put back ([`SyscallRegs::kept`]); words 16..19.
const F_KEPT: usize = 16;
const FRAME_MAGIC: u64 = u64::from_le_bytes(*b"MYOSSIG1");
/// Skipped below the interrupted stack pointer: the x86-64 SysV red zone,
/// where a leaf syscall wrapper may keep locals. Harmless elsewhere.
const RED_ZONE: usize = 128;
/// newlib `si_code` for a signal sent by `kill`/`raise`.
const SI_USER: u64 = 1;

/// Why a handler runs: a signal sent (`code` 0) by `from` (`pid | uid <<
/// 32`, 0: the kernel), or a fault's (`code` and the address `addr`, see
/// [`code`]).
#[derive(Clone, Copy)]
pub struct Info {
    pub sig: u32,
    pub code: u32,
    pub addr: usize,
    pub from: u64,
}

/// Who a signal sent from here comes from: the current process, its pid
/// and uid as `pid | uid << 32`; 0 from the kernel's own threads (an
/// interrupt's, the console's `^C`).
pub fn sender() -> u64 {
    if task::current_user_pc_sp().is_none() {
        return 0;
    }
    let uid = match crate::sec::current_uid() {
        u32::MAX => 0,
        uid => uid,
    };
    task::current_pid() as u64 | u64::from(uid) << 32
}

/// Act on the current task's pending signals as its syscall `nr` (first
/// argument `a0`) returns `ret` to user mode. Returns the value for the
/// result register; `regs` may be redirected to a handler. Does not return
/// if a signal terminates the task.
pub fn on_syscall_exit(regs: &mut SyscallRegs, nr: usize, a0: usize, ret: usize) -> usize {
    let id = task::current_id();
    let interrupted = task::signal_take_interrupted(id);
    // Re-executing the syscall: back to its instruction, with the register
    // that carried the number / first argument restored.
    let restart_pc = regs.pc().wrapping_sub(SyscallRegs::INSN_LEN);
    let restart_ret = SyscallRegs::restart_value(nr, a0);
    let suspend_mask = task::signal_take_suspend_mask(id);
    match task::signal_next(id) {
        SigNext::None => {
            if let Some(m) = suspend_mask {
                task::signal_set_blocked_mask(id, m);
            }
            if interrupted {
                // Whatever woke the wait no longer acts (e.g. it got ignored):
                // restart transparently, as if never interrupted.
                regs.set_pc(restart_pc);
                return restart_ret;
            }
            ret
        }
        SigNext::Terminate(sig) => terminate(sig),
        SigNext::Deliver {
            sig,
            from,
            act,
            tramp,
            old_blocked,
        } => {
            let (pc, ret) = if !interrupted {
                (regs.pc(), ret)
            } else if act.flags & SA_RESTART != 0 {
                (restart_pc, restart_ret)
            } else {
                (regs.pc(), SYSERR_EINTR)
            };
            // After sigsuspend, the handler returns to the caller's mask.
            let restore_mask = suspend_mask.unwrap_or(old_blocked);
            let info = Info { sig, code: 0, addr: 0, from };
            deliver(regs, info, &act, tramp, restore_mask, pc, ret)
        }
    }
}

/// A synchronous fault in user mode, at the instruction `regs` resumes:
/// `info.sig` is `SIGILL`, `SIGSEGV`, `SIGBUS`, `SIGFPE` or `SIGTRAP`. A
/// handler the program installed runs now, and its return resumes the
/// faulting instruction, which runs again: the handler fixes the cause (an
/// `mprotect`) or leaves with `siglongjmp`. False when the signal is not
/// caught or is blocked: the caller ends the task, as the default action
/// would (Linux also kills a task whose fault signal is blocked).
pub fn on_fault(regs: &mut SyscallRegs, info: Info) -> bool {
    let Some((act, tramp, old_blocked)) = task::signal_catch_fault(task::current_id(), info.sig) else {
        return false;
    };
    let ret = deliver(regs, info, &act, tramp, old_blocked, regs.pc(), regs.ret());
    regs.set_ret(ret);
    true
}

/// `SIGSEGV`'s code for an access at `addr` refused: `SEGV_ACCERR` when a
/// page is there (`page`) or a mapping covers it (a `PROT_NONE` region: its
/// pages are never entered), as on Linux, else `SEGV_MAPERR`.
pub fn segv_code(addr: usize, page: bool) -> u32 {
    if page || task::mmap_backing(addr).is_some() { code::SEGV_ACCERR } else { code::SEGV_MAPERR }
}

/// Redirect `regs` to the handler `act` through the trampoline `tramp`,
/// with a frame that resumes `pc` with `ret` in the result register and
/// the blocked mask `restore_mask`. Returns the result register's value.
/// Does not return if the frame does not fit.
fn deliver(regs: &mut SyscallRegs, info: Info, act: &task::SigAction, tramp: usize, restore_mask: u32, pc: usize, ret: usize) -> usize {
    // A foreign-personality task gets its own frame (Linux `rt_sigframe`).
    match crate::personality::deliver(regs, info, act, tramp, restore_mask, pc, ret) {
        crate::personality::Deliver::Native => {}
        crate::personality::Deliver::Done(v) => return v,
        crate::personality::Deliver::Failed => terminate(SIGSEGV),
    }
    let sp = regs.sp();
    let frame_va = (sp.wrapping_sub(RED_ZONE + FRAME_WORDS * 8)) & !15;
    let mut frame = [0u64; FRAME_WORDS];
    frame[F_MAGIC] = FRAME_MAGIC;
    frame[F_SIGNO] = info.sig as u64;
    frame[F_HANDLER] = act.handler as u64;
    frame[F_MASK] = restore_mask as u64;
    frame[F_PC] = pc as u64;
    frame[F_SP] = sp as u64;
    frame[F_RET] = ret as u64;
    frame[F_NR_REG] = regs.nr_reg() as u64;
    let code = if info.code == 0 { SI_USER } else { info.code as u64 };
    frame[F_SIGINFO] = info.sig as u64 | (code << 32);
    frame[F_SIGINFO + 2] = info.addr as u64;
    frame[F_SIGINFO + 3] = info.from;
    for (i, w) in regs.kept().into_iter().enumerate() {
        frame[F_KEPT + i] = w;
    }
    if !write_frame(frame_va, &frame) {
        // No room on the user stack: what Linux does too.
        terminate(SIGSEGV);
    }
    // The trampoline is returned to directly (x86 `sysretq` loads it into
    // RIP): a non-canonical address there would #GP in ring 0 on real
    // hardware. It must be a mapped user address.
    if !crate::user::buffer_ok(tramp, 1) {
        terminate(SIGSEGV);
    }
    regs.set_pc(tramp);
    regs.set_sp(frame_va);
    regs.enter_handler();
    ret
}

fn write_frame(va: usize, frame: &[u64; FRAME_WORDS]) -> bool {
    let mut bytes = [0u8; FRAME_WORDS * 8];
    for (i, w) in frame.iter().enumerate() {
        bytes[i * 8..i * 8 + 8].copy_from_slice(&w.to_le_bytes());
    }
    crate::user::buffer_ok(va, bytes.len())
        && crate::user::copy_to_user(task::current_aspace(), va, &bytes)
}

pub(crate) fn terminate(sig: u32) -> ! {
    // `user_exit_signal` never returns to the trap epilogue that clears
    // `SYSCALL_FRAME`; drop it here so a later fork/exec cannot read a
    // dangling frame on the dying task's kernel stack.
    crate::user::set_syscall_frame(core::ptr::null_mut());
    task::user_exit_signal(sig);
}

/// `SYS_SIGRETURN`: the trampoline is done with the frame at the user stack
/// pointer. Restore the mask and the interrupted context; returns the
/// interrupted syscall's result.
pub fn sigreturn(regs: &mut SyscallRegs) -> usize {
    let va = regs.sp();
    let mut bytes = [0u8; FRAME_WORDS * 8];
    if !crate::user::buffer_ok(va, bytes.len())
        || !crate::user::copy_from_user(task::current_aspace(), va, &mut bytes)
    {
        terminate(SIGSEGV);
    }
    let word = |i: usize| u64::from_le_bytes(bytes[i * 8..i * 8 + 8].try_into().unwrap());
    if word(F_MAGIC) != FRAME_MAGIC {
        terminate(SIGSEGV);
    }
    task::signal_set_blocked_mask(task::current_id(), word(F_MASK) as u32);
    // The restored PC is returned to directly (x86 `sysretq` loads it into
    // RIP): a forged non-canonical value would #GP in ring 0 on real
    // hardware. Require a mapped user address; kill the task otherwise.
    let pc = word(F_PC) as usize;
    if !crate::user::buffer_ok(pc, 1) {
        terminate(SIGSEGV);
    }
    regs.set_pc(pc);
    regs.set_sp(word(F_SP) as usize);
    regs.set_nr_reg(word(F_NR_REG) as usize);
    let mut kept = [0u64; SyscallRegs::KEPT_MAX];
    for (i, w) in kept.iter_mut().enumerate() {
        *w = word(F_KEPT + i);
    }
    regs.set_kept(&kept);
    word(F_RET) as usize
}

// --- sigpending / sigsuspend / sigwait -------------------------------------------

/// `sigpending`: the pending set (signals that arrived while blocked).
pub fn sigpending() -> usize {
    task::signal_pending(task::current_id()) as usize
}

/// `sigsuspend(mask)`: wait with `mask` as the blocked set until a signal
/// terminates the task or runs a handler; the handler runs on the way out
/// and then the previous mask is back. Always "fails" with `EINTR`.
pub fn sigsuspend(mask: u32) -> usize {
    let id = task::current_id();
    task::signal_save_suspend_mask(id, task::signal_blocked(id));
    task::signal_set_blocked_mask(id, mask);
    loop {
        let seq = task::wait_seq();
        if task::signal_wakeable(id) {
            break;
        }
        // Woken by `signal_send` (`wake_task`), not by any key.
        task::block_until(task::KEY_SIGNAL, seq, 0);
    }
    SYSERR_EINTR
}

/// `sigwait(set)`: wait for a signal in `set` (normally blocked) and consume
/// it instead of delivering it. Returns its number, or `EINTR` if another
/// signal acts first (libgloss retries).
pub fn sigwait(set: u32) -> usize {
    let id = task::current_id();
    loop {
        let seq = task::wait_seq();
        if let Some((sig, _)) = task::signal_take_from(id, set) {
            return sig as usize;
        }
        if task::signal_wakeable(id) {
            return SYSERR_EINTR;
        }
        task::block_until(task::KEY_SIGNAL, seq, 0);
    }
}

// --- sigaction / sigprocmask ------------------------------------------------

/// `sigprocmask(how, set, oset)` — per-task blocked-signal mask.
/// `SIG_BLOCK=1` ors, `SIG_SETMASK=0` replaces, `SIG_UNBLOCK=2` clears.
/// `SIGKILL`/`SIGSTOP` can never be blocked. libgloss packs `sigset_t` as one
/// `u32`. A pending signal unblocked here is delivered before the call
/// returns (at syscall exit), as POSIX requires.
pub fn sigprocmask(how: usize, set: Option<usize>, oset: Option<usize>) -> bool {
    let id = task::current_id();
    if !task::is_live_user(id) {
        return false;
    }
    let cur = task::signal_blocked(id);
    if let Some(out) = oset {
        if !crate::user::buffer_ok(out, 4) || !crate::user::copy_to_user(task::current_aspace(), out, &cur.to_le_bytes()) {
            return false;
        }
    }
    if let Some(inp) = set {
        let mut buf = [0u8; 4];
        if !crate::user::buffer_ok(inp, 4) || !crate::user::copy_from_user(task::current_aspace(), inp, &mut buf) {
            return false;
        }
        let mask = u32::from_le_bytes(buf);
        let new = match how {
            0 => mask,        // SIG_SETMASK
            1 => cur | mask,  // SIG_BLOCK
            2 => cur & !mask, // SIG_UNBLOCK
            _ => return false,
        };
        task::signal_set_blocked_mask(id, new);
    }
    true
}

/// `sigaction(sig, act, oact)` on libgloss's packed struct of `usize` words
/// `{handler, flags, mask, trampoline}`: the trampoline (libgloss's
/// `__myos_sigtramp`) runs a function handler, so without one (0) only
/// `SIG_DFL` (0) / `SIG_IGN` (1) are accepted. `oact` gets the first three
/// words.
pub fn sigaction(sig: u32, act: Option<usize>, oact: Option<usize>) -> bool {
    if sig == 0 || sig > 31 {
        return false;
    }
    let id = task::current_id();
    if !task::is_live_user(id) {
        return false;
    }
    if let Some(out) = oact {
        let (handler, flags, mask) = task::signal_get_action(id, sig);
        let words = [handler, flags as usize, mask as usize];
        let mut bytes = [0u8; 3 * 8];
        for (i, w) in words.iter().enumerate() {
            bytes[i * 8..i * 8 + 8].copy_from_slice(&(*w as u64).to_le_bytes());
        }
        if !crate::user::buffer_ok(out, bytes.len()) || !crate::user::copy_to_user(task::current_aspace(), out, &bytes) {
            return false;
        }
    }
    if let Some(inp) = act {
        let mut bytes = [0u8; 4 * 8];
        if !crate::user::buffer_ok(inp, bytes.len()) || !crate::user::copy_from_user(task::current_aspace(), inp, &mut bytes) {
            return false;
        }
        let word = |i: usize| u64::from_le_bytes(bytes[i * 8..i * 8 + 8].try_into().unwrap()) as usize;
        let (handler, flags, mask, tramp) = (word(0), word(1), word(2), word(3));
        if !task::signal_set_action(id, sig, handler, flags as u32, mask as u32, tramp) {
            return false;
        }
    }
    true
}
