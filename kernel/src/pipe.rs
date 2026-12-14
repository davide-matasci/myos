//! In-kernel pipe ring buffers for `pipe(2)`.

use alloc::boxed::Box;
use core::sync::atomic::{AtomicU64, Ordering};
use spin::Mutex;

/// Anonymous `pipe()` slots, system-wide: `0..ANON_PIPES`. A process
/// spawned with its output captured takes two, and builds nest them
/// (cargo, rustc, the linker; `make`, the compiler, the assembler).
const ANON_PIPES: usize = 64;
/// Named FIFOs (tmpfs `mkfifo`) hold a slot for as long as the node exists,
/// so they get their own pool (`ANON_PIPES..MAX_PIPES`) and can never starve
/// `pipe()` for shells and dropbear sessions.
const MAX_PIPES: usize = ANON_PIPES + 24;
/// Ring size per pipe. 512 made every `cat | cat` byte stream a 128-byte
/// syscall ping-pong, and 4 KiB still held half of a writer's
/// `FILE_IO_TMP` chunk: the writer blocked on every chunk and the reader
/// woke it for each, a task switch and an IPI per 4 KiB (a stream between
/// two CPUs moved 50 MiB/s under TCG). 64 KiB, Linux's pipe size, lets the
/// two run side by side (430 MiB/s).
const PIPE_BUF: usize = 65536;

struct Pipe {
    /// The ring, on the heap while the pipe exists.
    data: Box<[u8]>,
    head: usize,
    len: usize,
    readers: u8,
    writers: u8,
    write_closed: bool,
    /// Backs a named FIFO: the slot outlives its open ends and is only
    /// released by [`fifo_unlink`] once nothing has it open.
    named: bool,
    /// Opens ever attached to this FIFO as reader / writer. A blocked
    /// `open()` waits for the other side's count to move, so a peer that
    /// opened and closed again before we were scheduled still releases it.
    read_opens: u32,
    write_opens: u32,
}

static PIPES: Mutex<[Option<Pipe>; MAX_PIPES]> = Mutex::new([const { None }; MAX_PIPES]);
/// Per pipe, how many times it changed (a write, a read, an end closed):
/// what an `et` wait set member on either end is reported against
/// (`crate::evfd`). Kept across the slot's reuse.
static CHANGES: [AtomicU64; MAX_PIPES] = [const { AtomicU64::new(0) }; MAX_PIPES];

pub fn free(id: usize) {
    let mut pipes = PIPES.lock();
    if let Some(slot) = pipes.get_mut(id) {
        *slot = None;
    }
}

pub fn alloc() -> Option<usize> {
    alloc_in(0, ANON_PIPES, false)
}

fn alloc_in(from: usize, to: usize, named: bool) -> Option<usize> {
    let mut pipes = PIPES.lock();
    for (i, slot) in pipes.iter_mut().enumerate().take(to).skip(from) {
        if slot.is_none() {
            *slot = Some(Pipe {
                data: alloc::vec![0; PIPE_BUF].into_boxed_slice(),
                head: 0,
                len: 0,
                readers: 0,
                writers: 0,
                write_closed: false,
                named,
                read_opens: 0,
                write_opens: 0,
            });
            return Some(i);
        }
    }
    None
}

pub fn add_reader(id: usize) -> bool {
    let mut pipes = PIPES.lock();
    let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
        return false;
    };
    p.readers = p.readers.saturating_add(1);
    true
}

pub fn add_writer(id: usize) -> bool {
    let mut pipes = PIPES.lock();
    let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
        return false;
    };
    p.writers = p.writers.saturating_add(1);
    true
}

/// One fd on the read end closed; true when it was the last.
pub fn drop_reader(id: usize) -> bool {
    let last;
    {
        let mut pipes = PIPES.lock();
        let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
            return false;
        };
        p.readers = p.readers.saturating_sub(1);
        last = p.readers == 0;
        if last {
            p.write_closed = true;
        }
        release_if_idle(&mut pipes, id);
    }
    // Blocked writers see EPIPE / FIFO openers see the reader count move.
    notify(id);
    last
}

/// One fd on the write end closed; true when it was the last.
pub fn drop_writer(id: usize) -> bool {
    let last;
    {
        let mut pipes = PIPES.lock();
        let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
            return false;
        };
        p.writers = p.writers.saturating_sub(1);
        last = p.writers == 0;
        if last {
            p.write_closed = true;
        }
        release_if_idle(&mut pipes, id);
    }
    // Blocked readers see EOF; pollers see POLLHUP.
    notify(id);
    last
}

/// Wake tasks blocked on this pipe and any poller. Called after the PIPES
/// lock is released so the woken side can take it at once.
fn notify(id: usize) {
    changed(id);
    // The pollers that may watch a pipe too (`task::wake`).
    crate::task::wake(crate::task::key_pipe(id));
}

/// The pipe changed: its count moves, for the `et` members on it.
fn changed(id: usize) {
    if let Some(c) = CHANGES.get(id) {
        c.fetch_add(1, Ordering::SeqCst);
    }
}

/// How many times pipe `id` changed so far ([`notify`]).
pub fn changes(id: usize) -> u64 {
    CHANGES.get(id).map_or(0, |c| c.load(Ordering::SeqCst))
}

/// Last end closed: free an anonymous pipe; a named FIFO keeps its slot but
/// drops unread data (POSIX discards FIFO contents on last close).
fn release_if_idle(pipes: &mut [Option<Pipe>; MAX_PIPES], id: usize) {
    let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
        return;
    };
    if p.readers != 0 || p.writers != 0 {
        return;
    }
    if p.named {
        p.head = 0;
        p.len = 0;
        p.write_closed = false;
    } else {
        pipes[id] = None;
    }
}

/// Allocate the pipe behind a new named FIFO.
pub fn alloc_named() -> Option<usize> {
    alloc_in(ANON_PIPES, MAX_PIPES, true)
}

/// The FIFO node was unlinked: free its pipe now, or when the last open end
/// closes.
pub fn fifo_unlink(id: usize) {
    let mut pipes = PIPES.lock();
    let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
        return;
    };
    p.named = false;
    if p.readers == 0 && p.writers == 0 {
        pipes[id] = None;
    }
}

/// Open state of a named FIFO: `(readers, writers, read_opens, write_opens)`,
/// or `None` if the pipe is gone.
pub fn fifo_ends(id: usize) -> Option<(u8, u8, u32, u32)> {
    let pipes = PIPES.lock();
    pipes
        .get(id)
        .and_then(|s| s.as_ref())
        .map(|p| (p.readers, p.writers, p.read_opens, p.write_opens))
}

/// Attach one open of a named FIFO. Readers see EOF only once every writer
/// is gone, so (re)opening a writer clears the "closed" state. Returns the
/// FIFO's state with this open in it, as [`fifo_ends`] gives it, taken
/// under the same lock: whether the peer is there at that moment is what
/// the open goes by (`task::fd_open_fifo`).
pub fn fifo_attach(id: usize, read: bool, write: bool) -> Option<(u8, u8, u32, u32)> {
    let ends;
    {
        let mut pipes = PIPES.lock();
        let p = pipes.get_mut(id).and_then(|s| s.as_mut())?;
        if read {
            p.readers = p.readers.saturating_add(1);
            p.read_opens = p.read_opens.wrapping_add(1);
        }
        if write {
            p.writers = p.writers.saturating_add(1);
            p.write_opens = p.write_opens.wrapping_add(1);
        }
        p.write_closed = p.writers == 0;
        ends = (p.readers, p.writers, p.read_opens, p.write_opens);
    }
    // A blocked FIFO open on the other side waits for this count to move.
    notify(id);
    Some(ends)
}

/// Read what the pipe holds into `out`: the bytes read, 0 at the end (empty,
/// every writer gone), `None` when it is empty but a writer may still
/// write (the reader waits), `usize::MAX` for no such pipe. Both decided
/// under one lock: a write landing between an empty read and a separate
/// check made an empty read look like the end.
pub fn read(id: usize, out: &mut [u8]) -> Option<usize> {
    let n = {
        let mut pipes = PIPES.lock();
        let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
            return Some(usize::MAX);
        };
        if p.len == 0 {
            return p.write_closed.then_some(0);
        }
        let was_full = p.len >= PIPE_BUF;
        let n = out.len().min(p.len);
        let first = n.min(PIPE_BUF - p.head);
        out[..first].copy_from_slice(&p.data[p.head..p.head + first]);
        out[first..n].copy_from_slice(&p.data[..n - first]);
        p.head = (p.head + n) % PIPE_BUF;
        p.len -= n;
        if !was_full {
            return Some(n);
        }
        n
    };
    // Space freed in a full pipe: a blocked writer can continue.
    notify(id);
    Some(n)
}

pub fn write(id: usize, data: &[u8]) -> usize {
    let (n, was_empty) = {
        let mut pipes = PIPES.lock();
        let Some(p) = pipes.get_mut(id).and_then(|s| s.as_mut()) else {
            return usize::MAX;
        };
        if p.readers == 0 {
            return usize::MAX;
        }
        let was_empty = p.len == 0;
        let room = PIPE_BUF - p.len;
        let n = data.len().min(room);
        let tail = (p.head + p.len) % PIPE_BUF;
        let first = n.min(PIPE_BUF - tail);
        p.data[tail..tail + first].copy_from_slice(&data[..first]);
        p.data[..n - first].copy_from_slice(&data[first..n]);
        p.len += n;
        if n == 0 {
            return n;
        }
        (n, was_empty)
    };
    if was_empty {
        // Data landed in an empty pipe: a blocked reader / poller can
        // continue.
        notify(id);
    } else {
        // More data: no reader is blocked, but new data is an edge for an
        // `et` member, and its poller may wait for it (Linux wakes a polled
        // pipe's readers on every write too).
        changed(id);
        crate::task::wake_any_pipe(id);
    }
    n
}

/// How many bytes the pipe holds when it is full (`F_GETPIPE_SZ`), or
/// `None` for no such pipe.
pub fn capacity(id: usize) -> Option<usize> {
    let pipes = PIPES.lock();
    pipes.get(id).and_then(|s| s.as_ref()).map(|p| p.data.len())
}

pub fn read_closed(id: usize) -> bool {
    let pipes = PIPES.lock();
    pipes
        .get(id)
        .and_then(|s| s.as_ref())
        .is_some_and(|p| p.write_closed)
}

/// Every reader closed: a write fails (`EPIPE`).
pub fn readers_gone(id: usize) -> bool {
    let pipes = PIPES.lock();
    pipes.get(id).and_then(|s| s.as_ref()).is_some_and(|p| p.readers == 0)
}

pub fn write_would_block(id: usize) -> bool {
    let pipes = PIPES.lock();
    pipes
        .get(id)
        .and_then(|s| s.as_ref())
        .is_some_and(|p| p.len >= PIPE_BUF && !p.write_closed)
}

pub fn read_would_block(id: usize) -> bool {
    let pipes = PIPES.lock();
    pipes
        .get(id)
        .and_then(|s| s.as_ref())
        .is_some_and(|p| p.len == 0 && !p.write_closed)
}
