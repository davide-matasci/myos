//! User address spaces: per-arch page tables (create, map, translate,
//! copy for fork, free), the user VA layout, and TLB / I-cache maintenance.

use super::*;
use core::sync::atomic::{AtomicU64, Ordering};

/// The current process's address space for a forked child: a new root
/// that maps the same pages, image, stack, heap and mmap regions, without
/// copying them. A private page's frame is shared copy-on-write (`cow`):
/// both mappings lose write permission and carry `LEAF_COW`, and the
/// first store by either side faults and copies it (`cow_break`); a
/// shared mapping's and a device's pages are the same in both, writable
/// as before. `None` when the image is out of bounds.
pub fn copy_user_aspace(base: u64, span: usize, stack_off: u64, brk_cur: u64) -> Option<u64> {
    let n_pages = span.div_ceil(PAGE);
    if n_pages == 0 || n_pages > MAX_ELF_PAGES {
        return None;
    }
    let src = task::current_aspace();
    if src == 0 {
        return None;
    }
    let aspace = create_aspace(&[], &[], base, stack_off);
    let regions = task::mmap_regions();
    // The parent's other threads keep running: none may free, copy or
    // page in one of its pages while the walk shares them (a frame freed
    // by `munmap` between the read of its entry and its share would be the
    // child's and the allocator's at once). `FAULT_LOCK` is what every
    // such change takes (`free_mapped_page`, `fault_in`, `mprotect`).
    // Interrupts are off already (`fork_current`).
    let guard = FAULT_LOCK.lock();
    share_run(src, aspace, base, n_pages);
    share_run(src, aspace, base + stack_off, USER_STACK_PAGES);
    let heap_base = heap_base_va(base, stack_off);
    let heap_end = align_up_usize(brk_cur as usize, PAGE) as u64;
    if heap_end > heap_base {
        share_run(src, aspace, heap_base, ((heap_end - heap_base) / PAGE as u64) as usize);
    }
    share_mmap_pages(src, aspace, &regions);
    drop(guard);
    // The parent's pages lost their write permission: its translations go,
    // on this CPU and on any other running one of its threads (a shootdown
    // waits for every CPU, and a shell forks for each command: the whole
    // boot slowed down on riscv64 with one per fork). Off the lock: a peer
    // waiting for it with interrupts off could not answer the shootdown.
    if task::aspace_loaded_elsewhere(src) {
        flush_user_tlb();
    } else {
        TLB_FLUSHES.fetch_add(1, Ordering::Relaxed);
        crate::arch::flush_tlb_local();
    }
    cow::note_fork();
    Some(aspace)
}

/// `pages` pages from `va`: those mapped in `src` shared with `dst`.
fn share_run(src: u64, dst: u64, va: u64, pages: usize) {
    for i in 0..pages {
        share_page(src, dst, va + (i * PAGE) as u64);
    }
}

/// The page at `va` of `src`, if mapped, mapped in `dst` too: the page
/// cache's frame as it is (a private mapping shares it read-only until a
/// store, as before the fork); any other frame copy-on-write, read-only
/// in both with `LEAF_COW`, and `LEAF_COW_WRITE` when it was writable (a
/// read-only page's store stays a violation: the copy is for `mprotect`).
fn share_page(src: u64, dst: u64, va: u64) {
    use crate::arch::upaging::{leaf_mut, leaf_phys, leaf_with_write, leaf_writable, set_leaf, LEAF_COW, LEAF_COW_WRITE};
    let Some(p) = leaf_mut(src, va) else {
        return;
    };
    let pte = unsafe { *p };
    let phys = leaf_phys(pte);
    if fs::pagecache::share(phys) {
        set_leaf(dst, va, pte);
        return;
    }
    cow::share(phys);
    let write = if leaf_writable(pte) { LEAF_COW_WRITE } else { 0 };
    let shared = leaf_with_write(pte, false) | LEAF_COW | write;
    unsafe { *p = shared };
    set_leaf(dst, va, shared);
}

/// The mmap regions' pages mapped in `dst` as in `src`: a shared mapping's
/// and a device's the same (the cache counts a shared mapping's), a
/// private mapping's copy-on-write.
fn share_mmap_pages(src: u64, dst: u64, regions: &[task::MmapRegion]) {
    use crate::arch::upaging::{leaf_mut, leaf_phys, set_leaf};
    for r in regions.iter() {
        if r.pages == 0 {
            continue;
        }
        let same = r.prot & (task::MMAP_DEVICE | task::MMAP_SHARED) != 0;
        let mut va = r.va;
        let end = r.va.saturating_add(r.pages as u64 * PAGE as u64);
        while va < end {
            // Most of a large reservation was never touched: skip its
            // empty page tables (asked at each table's first page).
            if let Some(skip) = (va == r.va || va % TABLE_SPAN == 0).then(|| unmapped_span_end(src, va)).flatten() {
                va = skip;
                continue;
            }
            if same {
                if let Some(p) = leaf_mut(src, va) {
                    let pte = unsafe { *p };
                    if r.prot & task::MMAP_DEVICE != 0 || fs::pagecache::share(leaf_phys(pte)) {
                        set_leaf(dst, va, pte);
                    } else {
                        share_page(src, dst, va);
                    }
                }
            } else {
                share_page(src, dst, va);
            }
            va += PAGE as u64;
        }
    }
}

/// Whether `va` is in the user window, the part of an address space whose
/// page tables are the process's own: the arch's `upaging` writes none
/// outside it. The callers keep to it by their own bounds; one that does
/// not has a bug, which stops a debug kernel and costs a release one the
/// mapping, not a table of the kernel's.
pub fn in_user_window(va: u64) -> bool {
    let inside = va < super::USER_WINDOW;
    debug_assert!(inside, "user page table write at {va:#x}, outside the user window");
    inside
}

/// What the smallest page table maps (2 MiB on every arch): a page walk
/// that skips empty tables asks `unmapped_span_end` once per table.
const TABLE_SPAN: u64 = 1 << 21;

pub(super) fn heap_base_va(base: u64, stack_off: u64) -> u64 {
    base + stack_off + (USER_STACK_PAGES * PAGE) as u64
}

pub(super) fn heap_limit_va(base: u64, stack_off: u64) -> u64 {
    heap_base_va(base, stack_off) + (HEAP_PAGES * PAGE) as u64
}

pub(super) fn mmap_base_va(base: u64, stack_off: u64) -> u64 {
    heap_limit_va(base, stack_off)
}

pub(super) fn mmap_limit_va(base: u64, stack_off: u64) -> u64 {
    mmap_base_va(base, stack_off) + (MMAP_AREA_PAGES * PAGE) as u64
}

pub(super) fn align_up_usize(v: usize, align: usize) -> usize {
    (v + align - 1) & !(align - 1)
}

pub(super) use crate::arch::upaging::{create_aspace, free_user_page_tables, map_heap_page, map_user_code_page, map_user_stack_page, unmap_user_page, unmapped_span_end, virt_to_phys};
pub use crate::arch::upaging::{read_aspace, switch_aspace};
/// Frames unmapped from an address space, or replaced in it by a copy,
/// while another CPU has it loaded (a thread of the process runs there),
/// with that address space ([`release_unmapped`]): the next
/// [`flush_user_tlb`] of it frees them, once no CPU can reach them, or
/// [`retire_aspace`] when the address space itself goes.
static UNMAPPED: Mutex<alloc::vec::Vec<(u64, u64)>> = Mutex::new(alloc::vec::Vec::new());

/// After a change that only added mappings (none removed, narrowed or
/// moved): no CPU can hold a translation that is now wrong, as x86_64 and
/// aarch64 keep no missing ones, so nothing is flushed, on this CPU either
/// (a process maps memory and grows its heap all the time: under QEMU a
/// flush empties the whole software TLB, refilled by page walks). riscv64
/// may keep a missing translation: there it is [`flush_user_tlb`].
///
/// A multithreaded process grows its heap and maps memory all the time; a
/// shootdown each time waits for every CPU, some spinning on a lock with
/// interrupts off, and slowed the whole system to a crawl.
pub(super) fn flush_user_tlb_added() {
    if cfg!(target_arch = "riscv64") {
        flush_user_tlb();
    }
}

/// Flush the current address space's user translations (on every CPU that
/// has it loaded), then free the frames unmapped from it before.
pub(super) fn flush_user_tlb() {
    let aspace = task::current_aspace();
    flush_and_release(aspace, take_unmapped(aspace));
}

/// Flush the translations of `aspace`, the current address space, all of
/// them, and free `freed`, the frames [`take_unmapped`] gave for it before.
///
/// A CPU that runs another of the process's threads may also be in the
/// middle of a kernel copy to or from such a frame, which it looked up
/// before the frame was unmapped (`uaccess::each_user_page`, interrupts
/// off): it must answer before the frame goes. x86_64's and riscv64's
/// flush is a shootdown then, which waits for it; aarch64's `tlbi`
/// broadcasts and waits for no CPU's code, so a shootdown follows it, only
/// when there are frames to free (issue #907).
///
/// A shootdown gives up on a CPU that does not answer, one whose vCPU the
/// host has paused say, which may be in such a copy: the frames wait for
/// the next flush then, or for [`retire_aspace`].
fn flush_and_release(aspace: u64, freed: alloc::vec::Vec<u64>) {
    TLB_FLUSHES.fetch_add(1, Ordering::Relaxed);
    let mut answered = crate::arch::upaging::flush_user_tlb();
    if cfg!(target_arch = "aarch64") && !freed.is_empty() && task::aspace_loaded_elsewhere(aspace) {
        answered = crate::smp::tlb_shootdown();
    }
    if !answered {
        let flags = crate::arch::irq_save();
        crate::arch::irq_off();
        UNMAPPED.lock().extend(freed.into_iter().map(|frame| (aspace, frame)));
        crate::arch::irq_restore(flags);
        return;
    }
    for frame in freed {
        release_frame(frame);
    }
}

/// [`flush_user_tlb`] after the pages `[va, va + pages)` were unmapped or
/// narrowed and nothing else: when they are few, their translations alone
/// go, on x86_64 one at a time here and the whole TLB on a CPU that also
/// runs the process, on aarch64 one at a time on every CPU (`tlbi ...is`).
/// A whole-TLB flush costs QEMU every translation it cached and the page
/// walks to get them back, and an allocator gives memory back a few pages
/// at a time (`madvise`, `munmap`): most of a build's flushes. riscv64
/// keeps the whole flush (its `flush_user_tlb`, on this hart and on those
/// that have the address space loaded).
///
/// With frames to free the whole address space is flushed: they are all it
/// had deferred, those another thread unmapped and has not flushed yet
/// among them, whose pages are not in this range (issue #907).
pub(super) fn flush_user_pages(va: usize, pages: usize) {
    const FEW: usize = 32;
    if pages > FEW || cfg!(target_arch = "riscv64") {
        return flush_user_tlb();
    }
    let aspace = task::current_aspace();
    let freed = take_unmapped(aspace);
    if !freed.is_empty() {
        return flush_and_release(aspace, freed);
    }
    for i in 0..pages {
        flush_page(va + i * PAGE);
    }
    if cfg!(target_arch = "x86_64") && task::aspace_loaded_elsewhere(aspace) {
        TLB_FLUSHES.fetch_add(1, Ordering::Relaxed);
        crate::smp::tlb_shootdown();
    }
}

/// The frames unmapped from `aspace` while it was loaded elsewhere, to be
/// released once its translations are flushed. Taken before the flush: it
/// covers only what was unmapped by then.
fn take_unmapped(aspace: u64) -> alloc::vec::Vec<u64> {
    let mut freed = alloc::vec::Vec::new();
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    UNMAPPED.lock().retain(|&(a, frame)| {
        if a == aspace {
            freed.push(frame);
        }
        a != aspace
    });
    crate::arch::irq_restore(flags);
    freed
}

/// A user frame no mapping of this one uses any more: back to the page
/// cache when it is one of its frames, counted out of a fork's share when
/// it is shared (`cow`), freed otherwise.
pub(super) fn release_frame(frame: u64) {
    if !fs::pagecache::release(frame) && !cow::release(frame) {
        mm::free_frame(frame);
    }
}

/// [`release_frame`] for a frame whose last entry in `aspace` was just
/// removed or changed to another frame: at once when no other CPU can hold
/// a translation to it, else with the next flush ([`UNMAPPED`]). True when
/// it waits for that flush.
fn release_unmapped(aspace: u64, frame: u64) -> bool {
    if !task::aspace_loaded_elsewhere(aspace) {
        release_frame(frame);
        return false;
    }
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    UNMAPPED.lock().push((aspace, frame));
    crate::arch::irq_restore(flags);
    true
}

/// Unmap and free anonymous mmap pages for `aspace` (table entries are left
/// to the caller); a device's pages are only unmapped. Shared by in-place
/// exec and [`reclaim_user_aspace`].
pub(super) fn free_mmap_regions(aspace: u64, mmap: &[task::MmapRegion]) {
    for r in mmap.iter() {
        if r.pages == 0 || r.va == 0 {
            continue;
        }
        // Concurrent SMP float once saw a torn/corrupt region and
        // `va + i*PAGE` overflow-panicked in debug. Bound + checked math.
        let pages = (r.pages as usize).min(MMAP_AREA_PAGES);
        let Some(end) = r.va.checked_add((pages * PAGE) as u64) else {
            continue;
        };
        let mut va = r.va;
        while va < end {
            // Most of a large reservation was never touched: skip its
            // empty page tables (asked at each table's first page).
            if let Some(skip) = (va == r.va || va % TABLE_SPAN == 0).then(|| unmapped_span_end(aspace, va)).flatten() {
                va = skip;
                continue;
            }
            release_mmap_page(aspace, va, r.prot & task::MMAP_DEVICE != 0);
            va += PAGE as u64;
        }
    }
}

/// Unmap the mmap pages `[va, va + pages)` as `mmap` (the table before the
/// range was removed from it) describes them: freed, or a device's left to it.
pub(super) fn release_mmap_range(aspace: u64, mmap: &[task::MmapRegion], va: u64, pages: usize) {
    let end = va + (pages * PAGE) as u64;
    let mut page_va = va;
    while page_va < end {
        // Most pages of a lazy mapping were never touched: skip its empty
        // page tables (asked at each table's first page), and the pages of
        // the others that are not mapped.
        if let Some(skip) = (page_va == va || page_va % TABLE_SPAN == 0).then(|| unmapped_span_end(aspace, page_va)).flatten() {
            page_va = skip;
            continue;
        }
        let this = page_va;
        page_va += PAGE as u64;
        if virt_to_phys(aspace, this).is_none() {
            continue;
        }
        let page_va = this;
        let device = mmap.iter().any(|r| {
            r.pages != 0
                && r.prot & task::MMAP_DEVICE != 0
                && r.va <= page_va
                && page_va < r.va + r.pages as u64 * PAGE as u64
        });
        release_mmap_page(aspace, page_va, device);
    }
}

/// `madvise(MADV_DONTNEED)`'s pages of `[lo, hi)` (`syscall::mmap_discard`):
/// every mapped page freed, the empty page tables of a lazy mapping
/// skipped as [`release_mmap_range`] skips them (an allocator gives back
/// gigabytes it mostly never touched). The other CPUs' TLB shootdowns are
/// answered along the way: the syscall runs with interrupts off, and they
/// would wait for its end.
pub(super) fn discard_range(aspace: u64, lo: u64, hi: u64) {
    let mut va = lo;
    let mut n = 0u32;
    while va < hi {
        if let Some(skip) = (va == lo || va % TABLE_SPAN == 0).then(|| unmapped_span_end(aspace, va)).flatten() {
            va = skip;
            continue;
        }
        free_mapped_page(aspace, va);
        va += PAGE as u64;
        n = n.wrapping_add(1);
        if n % 1024 == 0 {
            crate::smp::tlb_service();
        }
    }
}

fn release_mmap_page(aspace: u64, va: u64, device: bool) {
    if device {
        unmap_user_page(aspace, va);
    } else {
        free_mapped_page(aspace, va);
    }
}

/// Free user data frames for `aspace` (code / stack / heap / mmap), then the
/// private page tables that owned them.
///
/// Used on process exit and when `load_user_elf` abandons a prior aspace so
/// `/heap` can fork+exec large ELFs repeatedly without freelist exhaustion
/// (riscv64 `sepc=0` after find+cat+ls). Leaving Sv39 mid/leaf/root tables
/// allocated used to leak several frames per fork forever — the remaining
/// "random" riscv OOM class after data-page reclaim was patched. x86 likewise
/// leaked its private PML4[1] PDPT/PD/PT tree (and any orphan leaves outside
/// the windowed walks) until `free_user_page_tables_x86` mirrored that teardown.
pub fn reclaim_user_aspace(
    aspace: u64,
    base: u64,
    image_span: usize,
    stack_off: u64,
    brk_cur: u64,
    mmap: &[task::MmapRegion],
) {
    if aspace == 0 || base == 0 {
        return;
    }
    // Must not free pages while they may still be walked via this aspace.
    task::unload_user_aspace(aspace);
    let n_code = image_span.div_ceil(PAGE).min(MAX_ELF_PAGES);
    for i in 0..n_code {
        let Some(va) = base.checked_add((i * PAGE) as u64) else {
            break;
        };
        free_mapped_page(aspace, va);
    }
    for i in 0..USER_STACK_PAGES {
        let Some(va) = base
            .checked_add(stack_off)
            .and_then(|s| s.checked_add((i * PAGE) as u64))
        else {
            break;
        };
        free_mapped_page(aspace, va);
    }
    let heap_base = heap_base_va(base, stack_off);
    let heap_end = if brk_cur > heap_base {
        align_up_u64(brk_cur, PAGE as u64)
    } else {
        heap_base
    };
    let heap_lim = heap_limit_va(base, stack_off);
    // Heap pages only exist below brk (sys_brk frees on shrink; nothing maps
    // the rest of the window), so stop there: walking all HEAP_PAGES
    // on every exit was most of the exit cost in the debug kernel.
    let mut va = heap_base;
    while va < heap_end.min(heap_lim) {
        free_mapped_page(aspace, va);
        va += PAGE as u64;
    }
    free_mmap_regions(aspace, mmap);
    flush_user_tlb();
    retire_aspace(aspace);
}

/// The pages of `aspace` mapped now (`/proc/self/statm`), over the ranges
/// [`reclaim_user_aspace`] frees: the image, the stack, the heap below the
/// break and the mmap regions, whose empty page tables are skipped as
/// [`free_mmap_regions`] skips them (a reservation of gigabytes, most of
/// it never touched). For the running process only: another's tables may
/// go away under the walk.
pub(super) fn resident_pages(
    aspace: u64,
    base: u64,
    image_span: usize,
    stack_off: u64,
    brk_cur: u64,
    mmap: &[task::MmapRegion],
) -> u64 {
    if aspace == 0 || base == 0 {
        return 0;
    }
    let mut n = 0u64;
    let mut count = |lo: u64, hi: u64| {
        let mut va = lo;
        while va < hi {
            if let Some(skip) = (va == lo || va % TABLE_SPAN == 0).then(|| unmapped_span_end(aspace, va)).flatten() {
                va = skip;
                continue;
            }
            if virt_to_phys(aspace, va).is_some() {
                n += 1;
            }
            va += PAGE as u64;
        }
    };
    let code = image_span.div_ceil(PAGE).min(MAX_ELF_PAGES) as u64;
    count(base, base.saturating_add(code * PAGE as u64));
    let stack = base.saturating_add(stack_off);
    count(stack, stack.saturating_add((USER_STACK_PAGES * PAGE) as u64));
    let heap_base = heap_base_va(base, stack_off);
    let heap_end = align_up_u64(brk_cur, PAGE as u64).min(heap_limit_va(base, stack_off));
    if heap_end > heap_base {
        count(heap_base, heap_end);
    }
    for r in mmap.iter().filter(|r| r.pages != 0 && r.va != 0) {
        let pages = (r.pages as usize).min(MMAP_AREA_PAGES);
        if let Some(end) = r.va.checked_add((pages * PAGE) as u64) {
            count(r.va, end);
        }
    }
    n
}

/// Reclaimed address spaces some CPU still had loaded (`unload_user_aspace`
/// stopped waiting for it): what is left of them is freed by a later
/// [`retire_aspace`], once no CPU has them loaded.
static RETIRED: Mutex<alloc::vec::Vec<u64>> = Mutex::new(alloc::vec::Vec::new());

/// Free what is left of the reclaimed `aspace`, its data frames deferred in
/// [`UNMAPPED`] and its page tables, once no CPU has it loaded: at once in
/// the usual case, else at a later reclaim. A CPU that has an address space
/// loaded may walk its tables at any time (speculatively too): tables freed
/// under it were recycled while it still read them (a kernel data abort in
/// `finish_switch` on aarch64). The process's own task no longer names it
/// (`die`, exec), so no CPU loads it again.
fn retire_aspace(aspace: u64) {
    let mut ready = alloc::vec::Vec::new();
    let mut frames = alloc::vec::Vec::new();
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    {
        let mut retired = RETIRED.lock();
        retired.push(aspace);
        retired.retain(|&a| {
            if task::aspace_loaded_anywhere(a) {
                return true;
            }
            ready.push(a);
            false
        });
    }
    UNMAPPED.lock().retain(|&(a, frame)| {
        if ready.contains(&a) {
            frames.push(frame);
            return false;
        }
        true
    });
    crate::arch::irq_restore(flags);
    for a in ready {
        free_user_page_tables(a);
    }
    for frame in frames {
        release_frame(frame);
    }
}

/// The frames whose release waits for a CPU to drop their address space
/// ([`UNMAPPED`]) and the reclaimed address spaces some CPU still has
/// loaded ([`RETIRED`]), for `/proc/meminfo`.
pub fn deferred_counts() -> (usize, usize) {
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    let n = (UNMAPPED.lock().len(), RETIRED.lock().len());
    crate::arch::irq_restore(flags);
    n
}

/// How a fault touched a page.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum Access {
    Read,
    Write,
    Exec,
}

/// Two threads of a process touching the same new page must not both map it.
pub(super) static FAULT_LOCK: Mutex<()> = Mutex::new(());

/// Pages a file-backed fault maps at once, the faulting one included: the
/// following ones of the region that the page cache already holds (Linux
/// maps 16 around a fault). A program's code and constant data are mostly
/// in the cache by its second run, so they are paged in a few faults
/// instead of one per page.
const FAULT_AROUND: usize = 16;

/// Faults handled (`/proc/meminfo`), the pages the fault-around mapped on
/// top of the faulting ones, and the flushes of a whole user address
/// space's translations (`flush_user_tlb`) and of one page's.
static FAULTS: AtomicU64 = AtomicU64::new(0);
/// Changes of a region's protection (`sys_mprotect`, under `FAULT_LOCK`):
/// a fault that read a region's protection before one and takes the lock
/// after it reads the protection again.
pub(super) static PROT_GEN: AtomicU64 = AtomicU64::new(0);
static FAULT_AROUND_PAGES: AtomicU64 = AtomicU64::new(0);
static TLB_FLUSHES: AtomicU64 = AtomicU64::new(0);
static TLB_PAGE_FLUSHES: AtomicU64 = AtomicU64::new(0);

/// How many page faults were handled, how many pages the fault-around
/// mapped besides, and how many user TLB flushes there were, of the whole
/// address space and of one page (`/proc/meminfo`).
pub fn fault_counts() -> (u64, u64, u64, u64) {
    (
        FAULTS.load(Ordering::Relaxed),
        FAULT_AROUND_PAGES.load(Ordering::Relaxed),
        TLB_FLUSHES.load(Ordering::Relaxed),
        TLB_PAGE_FLUSHES.load(Ordering::Relaxed),
    )
}

/// Drop this CPU's translation of the user page at `va`.
fn flush_page(va: usize) {
    TLB_PAGE_FLUSHES.fetch_add(1, Ordering::Relaxed);
    crate::arch::flush_tlb_page_local(va);
}

/// The page at `page` of `aspace`, mapped read-only because a fork shares
/// its frame (`LEAF_COW` in its entry `p`): the process's own from now on,
/// with the write permission it had before the share (`LEAF_COW_WRITE`), a
/// copy of the frame unless this mapping is its last (`cow::claim`). Under
/// `FAULT_LOCK`. Whether the caller must flush the address space once it
/// dropped the lock (other CPUs may still translate the page to the frame
/// it was copied from), or `None` when no frame could be had.
///
/// The process stays counted in the old frame's share until the copy is
/// made and that flush is done. Counted out before, it left the frame to
/// the fork's other side, which stored to it as its own while this
/// process's threads still read it: a parent's thread read the child's
/// thread id as its own and left a lock it held locked (issue #886).
fn cow_break(aspace: u64, page: usize, p: *mut u64) -> Option<bool> {
    use crate::arch::upaging::{leaf_executable, leaf_phys, leaf_with_phys, leaf_with_write, LEAF_COW, LEAF_COW_WRITE};
    let pte = unsafe { *p };
    let phys = leaf_phys(pte);
    let copied = !cow::claim(phys);
    let own = if copied {
        let own = mm::try_alloc_frame_user(2)?;
        unsafe { core::ptr::copy_nonoverlapping(mm::hhdm(phys), mm::hhdm(own), PAGE) };
        if leaf_executable(pte) {
            sync_icache(mm::hhdm(own) as usize, PAGE);
        }
        cow::note_copy();
        own
    } else {
        phys
    };
    let write = pte & LEAF_COW_WRITE != 0;
    unsafe { *p = leaf_with_write(leaf_with_phys(pte, own), write) & !(LEAF_COW | LEAF_COW_WRITE) };
    flush_page(page);
    Some(copied && release_unmapped(aspace, phys))
}

/// [`cow_break`] for `mprotect`, which makes a shared page writable, under
/// the fault lock like it; the other CPUs' translations are dropped by the
/// caller's flush, and the old frame with them. False when no frame could
/// be had.
pub(super) fn user_cow_break(aspace: u64, page: usize, p: *mut u64) -> bool {
    cow_break(aspace, page, p).is_some()
}

/// The frame at `va` of `aspace`, the process's own: a frame a fork shares
/// is replaced by a fresh one (exec writes a new image over the pages it
/// keeps: the other side of the share keeps the old bytes). The frame
/// mapped there, or none.
pub(super) fn own_frame(aspace: u64, va: u64) -> Option<u64> {
    use crate::arch::upaging::{leaf_mut, leaf_phys, leaf_with_phys, leaf_with_write, LEAF_COW, LEAF_COW_WRITE};
    let p = leaf_mut(aspace, va)?;
    let pte = unsafe { *p };
    if pte & LEAF_COW == 0 {
        return Some(leaf_phys(pte));
    }
    let phys = leaf_phys(pte);
    let own = if cow::claim(phys) {
        phys
    } else {
        mm::alloc_frame_site(1)
    };
    unsafe { *p = leaf_with_write(leaf_with_phys(pte, own), true) & !(LEAF_COW | LEAF_COW_WRITE) };
    if own != phys {
        release_unmapped(aspace, phys);
    }
    Some(own)
}

/// Page in the mmap page at `va` of the current process on its first touch,
/// from userspace (a page fault) or from a kernel copy: a zeroed frame,
/// filled from the file that backs the region; the same for a page of the
/// main thread's stack below the top an exec maps. False when `va` is in
/// neither or the region's protection forbids `access`: a real fault.
///
/// A private mapping of a file shares the cache's frame for a page, mapped
/// read-only, until the first store to it: that store faults (a protection
/// fault from userspace, or the kernel copy's check), and the page becomes
/// the process's own copy, writable (copy-on-write). A shared mapping's
/// page is the file's: its first store makes it dirty.
pub fn fault_in(va: usize, access: Access) -> bool {
    // Nothing above the user window is a program's to page in. Without
    // this a program's jump or store to a kernel address whose entry the
    // checks below take for its own (x86 shares the kernel's half of the
    // tables: a 4 KiB page of the direct map, executable or writable
    // there) was "resolved" and retried for ever instead of raising
    // SIGSEGV.
    if va >= super::USER_WINDOW as usize {
        return false;
    }
    let page = va & !(PAGE - 1);
    // A store to a page mapped read-only because a fork shares its frame:
    // the page is copied (or taken) for this process, whatever region it
    // is in (the image, stack and heap are in none), when it was writable
    // before the share. A store to a page another thread just made
    // writable needs nothing more.
    if access == Access::Write {
        use crate::arch::upaging::{leaf_mut, leaf_writable, LEAF_COW, LEAF_COW_WRITE};
        let aspace = task::current_aspace();
        let flags = crate::arch::irq_save();
        crate::arch::irq_off();
        let guard = FAULT_LOCK.lock();
        // Handled here: whether the store may go on, and whether the other
        // CPUs' translations of a copied page have to go first.
        let done = match leaf_mut(aspace, page as u64) {
            Some(p) => {
                let pte = unsafe { *p };
                if pte & LEAF_COW != 0 {
                    FAULTS.fetch_add(1, Ordering::Relaxed);
                    crate::task::count_fault();
                    if pte & LEAF_COW_WRITE == 0 {
                        Some((false, false))
                    } else {
                        Some(cow_break(aspace, page, p).map_or((false, false), |flush| (true, flush)))
                    }
                } else if leaf_writable(pte) {
                    Some((true, false))
                } else {
                    None
                }
            }
            None => None,
        };
        drop(guard);
        crate::arch::irq_restore(flags);
        if let Some((ok, flush)) = done {
            // The other CPUs running this process may still translate the
            // page to the old frame: dropped off the lock (a peer waiting
            // for it with interrupts off could not answer the shootdown),
            // before the store the fault retries, and the old frame let go
            // after it. A stale read-only entry for the same frame only
            // costs a fault that finds it writable.
            if flush {
                flush_user_tlb();
            }
            return ok;
        }
    }
    // A fetch from a page whose entry allows it: a translation this CPU
    // cached before another thread made the page executable (`mprotect`
    // flushes the other CPUs after its change; a shootdown gives up on a
    // CPU that does not answer), so the translation goes and the fetch is
    // retried. An entry that forbids it goes on below: the region's
    // protection is applied to the page again when it allows the access
    // (a page faulted in with an older protection), else it is a real
    // violation. A load's stale translation takes the same way below.
    if access == Access::Exec {
        use crate::arch::upaging::{leaf_executable, leaf_mut};
        let aspace = task::current_aspace();
        let flags = crate::arch::irq_save();
        crate::arch::irq_off();
        let guard = FAULT_LOCK.lock();
        let stale = leaf_mut(aspace, page as u64).is_some_and(|p| leaf_executable(unsafe { *p }));
        if stale {
            flush_page(page);
        }
        drop(guard);
        crate::arch::irq_restore(flags);
        if stale {
            FAULTS.fetch_add(1, Ordering::Relaxed);
            crate::task::count_fault();
            return true;
        }
    }
    let prot_gen = PROT_GEN.load(Ordering::SeqCst);
    // The main thread's stack below its mapped top is paged in like an
    // anonymous mapping, zeroed.
    let stack = || {
        task::main_stack()
            .is_some_and(|(lo, end)| (lo..end).contains(&page))
            .then_some(((PROT_READ | PROT_WRITE) as u32, None, 1))
    };
    let Some((prot, file, left)) = task::mmap_backing(page).or_else(stack) else {
        return false;
    };
    // A device's pages are mapped with the region, never paged in.
    if prot & task::MMAP_DEVICE != 0 {
        return false;
    }
    let shared = prot & task::MMAP_SHARED != 0;
    let prot = prot as usize;
    let allowed = match access {
        Access::Read => prot != 0,
        Access::Write => prot & PROT_WRITE != 0,
        Access::Exec => prot & PROT_EXEC != 0,
    };
    if !allowed {
        return false;
    }
    let aspace = task::current_aspace();
    // The new page is filled before the lock is taken: a file read is a
    // disk request, which every other fault would wait for.
    //
    // A writable (anonymous or private) page is the memory a hog grows without
    // bound, so it comes from `try_alloc_frame_user`: once that would eat into
    // the kernel's reserve it returns None, and the fault fails (SIGSEGV to the
    // faulting process) instead of letting the frame allocator abort the whole
    // kernel. The read-only shared page is a program's code/rodata, bounded by
    // its size and kept safe by that same reserve; a shared mapping's page
    // is the file's, bounded by the files mapped.
    let fresh = if virt_to_phys(aspace, page as u64).is_none() {
        let frame = match &file {
            Some((node, off)) if shared => fs::pagecache::map_shared(node, off / PAGE, prot & PROT_WRITE != 0),
            // Read, or not writable at all: the cached page itself. A
            // private mapping's store to it copies it below.
            Some((node, off)) if prot & PROT_WRITE == 0 || access != Access::Write => fs::pagecache::map(node, off / PAGE),
            // A private copy of it (zero past the end of the file).
            Some((node, off)) => {
                let Some(frame) = mm::try_alloc_frame_user(4) else {
                    return false;
                };
                let dst = unsafe { core::slice::from_raw_parts_mut(mm::hhdm(frame), PAGE) };
                fs::pagecache::copy(node, off / PAGE, dst);
                frame
            }
            None => match mm::try_alloc_frame_user(4) {
                Some(frame) => frame,
                None => return false,
            },
        };
        if prot & PROT_EXEC != 0 {
            sync_icache(mm::hhdm(frame) as usize, PAGE);
        }
        Some(frame)
    } else {
        None
    };
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    let guard = FAULT_LOCK.lock();
    // An `mprotect` changed a region's protection since it was read: read
    // it again (the fresh frame given back).
    if PROT_GEN.load(Ordering::SeqCst) != prot_gen {
        drop(guard);
        crate::arch::irq_restore(flags);
        if let Some(frame) = fresh {
            release_frame(frame);
        }
        return fault_in(va, access);
    }
    // Another thread may have paged it in meanwhile: then only the
    // protection is (re)applied.
    let present = virt_to_phys(aspace, page as u64);
    let was_mapped = present.is_some();
    let (frame, copied) = match (present, fresh) {
        (Some(mapped), fresh) => {
            if let Some(frame) = fresh {
                release_frame(frame);
            }
            let cached = fs::pagecache::is_cached(mapped);
            if access == Access::Write && cached && file.is_some() && !shared {
                // The first store to a page the cache shares: the
                // process's own copy from now on.
                let Some(own) = mm::try_alloc_frame_user(4) else {
                    drop(guard);
                    crate::arch::irq_restore(flags);
                    return false;
                };
                unsafe { core::ptr::copy_nonoverlapping(mm::hhdm(mapped), mm::hhdm(own), PAGE) };
                free_mapped_page_locked(aspace, page as u64);
                (Some(own), true)
            } else {
                if access == Access::Write && cached && shared {
                    fs::pagecache::dirtied(mapped);
                }
                (Some(mapped), false)
            }
        }
        (None, fresh) => (fresh, false),
    };
    if let Some(frame) = frame {
        // A private mapping's cached page stays read-only (its store
        // copies it, above), and so does a page a fork shares (its store
        // copies it, `cow_break`); the process's own pages take the region's.
        use crate::arch::upaging::{leaf_mut, map_user_page_prot, LEAF_COW, LEAF_COW_WRITE};
        let cow = leaf_mut(aspace, page as u64).map_or(0, |p| unsafe { *p } & (LEAF_COW | LEAF_COW_WRITE));
        let writable = prot & PROT_WRITE != 0
            && cow & LEAF_COW == 0
            && (shared || file.is_none() || !fs::pagecache::is_cached(frame));
        map_user_page_prot(aspace, page as u64, frame, writable, prot & PROT_EXEC != 0);
        if cow != 0 {
            if let Some(p) = leaf_mut(aspace, page as u64) {
                unsafe { *p |= cow };
            }
        }
        // The page was not mapped before, or mapped read-only: no other CPU
        // can hold a translation that lets it write (one that faults on it
        // meanwhile flushes its own here), so this CPU's entry for it is all
        // there is to drop now; a copy drops the others' below. A page that
        // was not mapped has no entry to drop on x86_64 and aarch64, which
        // keep no missing translation (riscv64 may).
        if was_mapped || cfg!(target_arch = "riscv64") {
            flush_page(page);
        }
        FAULTS.fetch_add(1, Ordering::Relaxed);
        crate::task::count_fault();
        if let Some((node, off)) = &file {
            fault_around(aspace, page, prot, node, *off, left);
        }
    }
    drop(guard);
    crate::arch::irq_restore(flags);
    // The other CPUs running this process still read the page the copy
    // replaced: the same bytes, until this CPU's store, which follows the
    // flush. Off the lock: a peer waiting for it with interrupts off could
    // not answer the shootdown.
    if copied && task::aspace_loaded_elsewhere(aspace) {
        flush_user_tlb();
    }
    // Mapped when looked at first and gone by the lock (unmapped by
    // another thread): look again.
    frame.is_some() || fault_in(va, access)
}

/// Map the pages after `page` of its region (`left` pages from it on) that
/// the cache holds for `node` (the file offset `off` at `page`), read-only
/// (a store faults and takes the region's protection: a shared mapping's
/// page dirty, a private one copied), up to [`FAULT_AROUND`] in all. Under
/// `FAULT_LOCK`, interrupts off.
fn fault_around(aspace: u64, page: usize, prot: usize, node: &fs::Vnode, off: usize, left: usize) {
    for i in 1..left.min(FAULT_AROUND) {
        let va = page + i * PAGE;
        if virt_to_phys(aspace, va as u64).is_some() {
            continue;
        }
        let Some(frame) = fs::pagecache::map_cached(node, off / PAGE + i) else {
            continue;
        };
        if prot & PROT_EXEC != 0 {
            sync_icache(mm::hhdm(frame) as usize, PAGE);
        }
        if !crate::arch::upaging::map_user_page_prot(aspace, va as u64, frame, false, prot & PROT_EXEC != 0) {
            release_frame(frame);
            return;
        }
        // Not mapped before: no entry to drop, but on riscv64 (as above).
        if cfg!(target_arch = "riscv64") {
            flush_page(va);
        }
        FAULT_AROUND_PAGES.fetch_add(1, Ordering::Relaxed);
    }
}

pub(super) fn free_mapped_page(aspace: u64, va: u64) {
    // Under the fault lock: a fork walking the address space (`copy_user_aspace`)
    // must see the page mapped and share its frame, or see it gone.
    let flags = crate::arch::irq_save();
    crate::arch::irq_off();
    let guard = FAULT_LOCK.lock();
    free_mapped_page_locked(aspace, va);
    drop(guard);
    crate::arch::irq_restore(flags);
}

/// [`free_mapped_page`] for a caller that holds `FAULT_LOCK`.
pub(super) fn free_mapped_page_locked(aspace: u64, va: u64) {
    let Some(phys) = virt_to_phys(aspace, va) else {
        return;
    };
    unmap_user_page(aspace, va);
    // If unmap failed to clear, refuse to free — avoids freelist double-free when
    // reclaim walks overlapping VA ranges (code span vs heap/mmap).
    if virt_to_phys(aspace, va).is_some() {
        return;
    }
    release_unmapped(aspace, phys);
}

fn align_up_u64(x: u64, a: u64) -> u64 {
    (x + a - 1) & !(a - 1)
}

/// Map the page at `va` with `prot`. False with nothing mapped when `va` is
/// outside the user window ([`in_user_window`]).
pub(super) fn map_user_page_prot(aspace: u64, va: u64, pa: u64, prot: usize) -> bool {
    crate::arch::upaging::map_user_page_prot(aspace, va, pa, prot & PROT_WRITE != 0, prot & PROT_EXEC != 0)
}

/// [`map_user_page_prot`], or a device's registers (`uncached`: never
/// executable).
pub(super) fn map_user_page_kind(aspace: u64, va: u64, pa: u64, prot: usize, kind: u32) -> bool {
    if kind & task::MMAP_UNCACHED != 0 {
        crate::arch::upaging::map_user_device_page(aspace, va, pa, prot & PROT_WRITE != 0)
    } else if kind & task::MMAP_NOCACHE != 0 {
        crate::arch::upaging::map_user_nocache_page(aspace, va, pa, prot & PROT_WRITE != 0)
    } else if kind & task::MMAP_WRITE_COMBINE != 0 {
        crate::arch::upaging::map_user_wc_page(aspace, va, pa, prot & PROT_WRITE != 0)
    } else {
        map_user_page_prot(aspace, va, pa, prot)
    }
}

/// Make freshly written user code visible to instruction fetch.
pub(super) fn sync_icache(start: usize, size: usize) {
    crate::arch::sync_icache(start, size);
}
