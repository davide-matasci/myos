//! User address spaces on Sv39: a private root table cloned from the
//! kernel's, with private mid/leaf tables under the root's user slots
//! ([`USER_ROOT_SLOTS`] of them, from root[0]).

use crate::mm;
use crate::task;
use crate::user::{PAGE, USER_WINDOW};

use super::paging;

/// Root slots of the user window, from root[0]: 66 GiB, room for an image
/// at `DEFAULT_USER_BASE` (1 GiB) or at its link address below, its stack
/// and heap and the 64 GiB mmap window after them. The kernel maps the
/// devices of the window's range from `paging::RELOC_VA`, above it (the
/// low gigabyte's identity map in the kernel's own root is for early boot
/// only): nothing of the kernel's is in the window.
pub const USER_ROOT_SLOTS: usize = 66;
/// The first root slot of the user window.
const USER_ROOT_FIRST: usize = 0;

/// Whether `va` is in the user window, the one part of an address space
/// its tables are private in: the other root slots are the kernel's,
/// shared by every process and left alone by `free_user_page_tables`, and
/// an address past Sv39's 39 bits would be taken for the one its low bits
/// spell. The callers keep to the window by their own bounds; one that
/// does not has a bug, which costs it a mapping here (and stops a debug
/// build) instead of costing the kernel a table.
fn in_user_window(va: u64) -> bool {
    let inside = va < USER_WINDOW;
    debug_assert!(inside, "user map: {va:#x} is outside the user window");
    inside
}

/// Physical address of `va` in `aspace`, if mapped.
pub fn virt_to_phys(aspace: u64, va: u64) -> Option<u64> {
    virt_to_phys_riscv64(aspace, va)
}

fn satp_ppn(satp: u64) -> u64 {
    paging::satp_root_phys(satp)
}

fn make_satp(root_phys: u64) -> u64 {
    paging::make_satp(root_phys)
}

fn virt_to_phys_riscv64(satp: u64, va: u64) -> Option<u64> {
    let root_phys = satp_ppn(satp);
    let i2 = ((va >> 30) & 0x1ff) as usize;
    let i1 = ((va >> 21) & 0x1ff) as usize;
    let i0 = ((va >> 12) & 0x1ff) as usize;
    unsafe {
        let root = &*mm::table(root_phys);
        let mid_pte = root[i2];
        if mid_pte & paging::PTE_V == 0 {
            return None;
        }
        if mid_pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) != 0 {
            // A leaf mapping at L2 with a zeroed physical address is corruption
            // (never legitimate: phys 0 is not RAM we hand out). Reject it so
            // callers see a fault instead of dereferencing hhdm(0) in kernel.
            let phys = paging::pte_phys(mid_pte);
            if phys == 0 {
                return None;
            }
            // Sv39 L2 leaf = 1 GiB page: offset is VPN[1]|VPN[0]|page-off.
            return Some(phys | (va & 0x3FFF_FFFF));
        }
        let mid = &*mm::table(paging::pte_phys(mid_pte));
        let leaf_pte = mid[i1];
        if leaf_pte & paging::PTE_V == 0 {
            return None;
        }
        if leaf_pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) != 0 {
            // Same guard: V set with a zeroed physical address is a corrupt
            // descriptor; report unmapped so callers (sys_brk) re-map cleanly.
            let phys = paging::pte_phys(leaf_pte);
            if phys == 0 {
                return None;
            }
            // Sv39 L1 leaf = 2 MiB page: offset is VPN[0]|page-off.
            return Some(phys | (va & 0x1F_FFFF));
        }
        let leaf = &*mm::table(paging::pte_phys(leaf_pte));
        let pte = leaf[i0];
        if pte & paging::PTE_V == 0 {
            return None;
        }
        // Must be a leaf PTE (any of R/W/X). A table descriptor here would make
        // reclaim free_frame a page-table phys as if it were user data.
        if pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) == 0 {
            return None;
        }
        let phys = paging::pte_phys(pte);
        if phys == 0 {
            // V set with a zeroed physical address is never a legitimate user
            // mapping. Treat as absent so callers re-map cleanly instead of
            // the kernel dereferencing hhdm(0) (riscv64 CI kernel page fault).
            return None;
        }
        Some(phys)
    }
}

/// The end of the span around `va` that has no leaf table (a root or mid
/// entry absent, or a huge page): every page in it is unmapped. `None`
/// when `va`'s leaf table exists (the page itself may be unmapped).
/// Walking a range page by page skips its empty tables with this.
pub fn unmapped_span_end(aspace: u64, va: u64) -> Option<u64> {
    let i2 = ((va >> 30) & 0x1ff) as usize;
    let i1 = ((va >> 21) & 0x1ff) as usize;
    unsafe {
        let root = &*mm::table(satp_ppn(aspace));
        if !paging::pte_is_table(root[i2]) {
            return Some((va | ((1 << 30) - 1)) + 1);
        }
        let mid = &*mm::table(paging::pte_phys(root[i2]));
        if !paging::pte_is_table(mid[i1]) {
            return Some((va | ((1 << 21) - 1)) + 1);
        }
    }
    None
}

/// The address space currently loaded (`satp`).
pub fn read_aspace() -> u64 {
    unsafe {
        let t: u64;
        core::arch::asm!(
            "csrr {t}, satp",
            t = out(reg) t,
            options(nomem, nostack, preserves_flags)
        );
        t
    }
}

pub fn switch_aspace(aspace: u64) {
    unsafe {
        core::arch::asm!(
            "csrw satp, {a}",
            "sfence.vma",
            a = in(reg) aspace,
            options(nostack),
        );
    }
}

/// Free private user page tables for an abandoned aspace (data pages must
/// already be unmapped and freed).
pub fn free_user_page_tables(aspace: u64) {
    free_user_page_tables_riscv(aspace);
}

/// Tear down Sv39 tables owned by a user aspace.
///
/// `create_aspace_riscv64` clones the kernel root then clears the user
/// slots, and `ensure_riscv_leaf` allocates private mid/leaf tables under
/// them. Only that private tree is freed (leaf → mid → root). Other root
/// slots are value-copies of kernel PTEs and must not be freed.
fn free_user_page_tables_riscv(satp: u64) {
    let root_phys = paging::satp_root_phys(satp);
    if root_phys == 0 {
        return;
    }
    // Never free the live kernel root.
    if root_phys == paging::satp_root_phys(task::kernel_aspace()) {
        return;
    }
    unsafe {
        let root = &mut *mm::table(root_phys);
        for slot in root[USER_ROOT_FIRST..USER_ROOT_FIRST + USER_ROOT_SLOTS].iter_mut() {
            let mid_pte = *slot;
            if mid_pte & paging::PTE_V == 0 || !paging::pte_is_table(mid_pte) {
                continue;
            }
            let mid_phys = paging::pte_phys(mid_pte);
            let mid = &mut *mm::table(mid_phys);
            for i in 0..512 {
                let leaf_pte = mid[i];
                if leaf_pte & paging::PTE_V != 0 && paging::pte_is_table(leaf_pte) {
                    mm::free_frame(paging::pte_phys(leaf_pte));
                    mid[i] = 0;
                }
            }
            mm::free_frame(mid_phys);
            *slot = 0;
        }
        // Private root copy (kernel PTEs were value-copies into this frame).
        mm::free_frame(root_phys);
    }
}

/// A new address space with `code` mapped RWX at `base` and `stack` RW at
/// `base + stack_off`.
pub fn create_aspace(code: &[u64], stack: &[u64], base: u64, stack_off: u64) -> u64 {
    create_aspace_riscv64(code, stack, base, stack_off)
}

fn create_aspace_riscv64(code: &[u64], stack: &[u64], base: u64, stack_off: u64) -> u64 {
    let k_root_phys = paging::satp_root_phys(task::kernel_aspace());
    let root = mm::alloc_frame_site(5);

    unsafe {
        let k_root = &*mm::table(k_root_phys);
        let root_t = &mut *mm::table(root);
        root_t.copy_from_slice(k_root);
        // Clear any stale kernel entry in the user slots so ensure_riscv_leaf
        // owns mid/leaf allocation for this aspace.
        root_t[USER_ROOT_FIRST..USER_ROOT_FIRST + USER_ROOT_SLOTS].fill(0);
    }
    let satp = make_satp(root);
    // The loader placed the image and its stack inside the window
    // (`user::image_base`): none of these is refused.
    for (i, &phys) in code.iter().enumerate() {
        map_user_page_riscv64(satp, base + (i * PAGE) as u64, phys, true);
    }
    let stack_va = base + stack_off;
    for (i, &phys) in stack.iter().enumerate() {
        map_user_page_riscv64(satp, stack_va + (i * PAGE) as u64, phys, false);
    }
    satp
}

/// Map one user page with the given permissions (always readable). False,
/// with nothing mapped, when `va` is outside the user window; so for every
/// `map_*` below.
pub fn map_user_page_prot(aspace: u64, va: u64, pa: u64, w: bool, x: bool) -> bool {
    let mut flags = paging::PTE_V | paging::PTE_U | paging::PTE_A | paging::PTE_D | paging::PTE_R;
    if w {
        flags |= paging::PTE_W;
    }
    if x {
        flags |= paging::PTE_X;
    }
    write_leaf_riscv64(aspace, va, paging::pte_leaf_4k(pa, flags))
}

/// A device's registers at `pa` (a PCI BAR): an ordinary leaf, never
/// executable; without Svpbmt the platform's attributes for the address
/// (an I/O region) make it uncached.
pub fn map_user_device_page(aspace: u64, va: u64, pa: u64, w: bool) -> bool {
    map_user_page_prot(aspace, va, pa, w, false)
}

/// Memory at `pa` a device reads and writes: an ordinary leaf (riscv64imac
/// has no cache maintenance, its DMA is coherent), never executable.
pub fn map_user_nocache_page(aspace: u64, va: u64, pa: u64, w: bool) -> bool {
    map_user_page_prot(aspace, va, pa, w, false)
}

/// A framebuffer page at `pa` (`MYOS_MMAP_WRITE_COMBINE`): ordinary
/// memory, as the framebuffers here are RAM, never executable.
pub fn map_user_wc_page(aspace: u64, va: u64, pa: u64, w: bool) -> bool {
    map_user_page_prot(aspace, va, pa, w, false)
}

/// Unmap the page at `va`; nothing outside the user window.
pub fn unmap_user_page(aspace: u64, va: u64) {
    write_leaf_riscv64(aspace, va, 0);
}

/// A bit of a leaf entry reserved for software (RSW): the page's frame is
/// shared with another address space by a fork, copied before a store
/// (`user::cow`).
pub const LEAF_COW: u64 = 1 << 8;
/// The other RSW bit: the page was writable before the share (its copy is
/// again).
pub const LEAF_COW_WRITE: u64 = 1 << 9;

/// The leaf entry of `va` in `aspace`, if `va` is mapped by a 4 KiB page:
/// a pointer into the page table, for the `leaf_*` helpers to read and
/// change it in place. Allocates nothing. None outside the user window:
/// the entries there are the kernel's.
pub fn leaf_mut(aspace: u64, va: u64) -> Option<*mut u64> {
    if va >= USER_WINDOW {
        return None;
    }
    let root_phys = satp_ppn(aspace);
    let i2 = ((va >> 30) & 0x1ff) as usize;
    let i1 = ((va >> 21) & 0x1ff) as usize;
    let i0 = ((va >> 12) & 0x1ff) as usize;
    unsafe {
        let root = &*mm::table(root_phys);
        let mid_pte = root[i2];
        if mid_pte & paging::PTE_V == 0 || !paging::pte_is_table(mid_pte) {
            return None;
        }
        let mid = &*mm::table(paging::pte_phys(mid_pte));
        let leaf_pte = mid[i1];
        if leaf_pte & paging::PTE_V == 0 || !paging::pte_is_table(leaf_pte) {
            return None;
        }
        let leaf = &mut *mm::table(paging::pte_phys(leaf_pte));
        let pte = leaf[i0];
        if pte & paging::PTE_V == 0 || pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) == 0 {
            return None;
        }
        Some(&mut leaf[i0] as *mut u64)
    }
}

/// Set the leaf entry of `va` to `pte` as it is (the tables made as
/// needed); nothing outside the user window.
pub fn set_leaf(aspace: u64, va: u64, pte: u64) {
    write_leaf_riscv64(aspace, va, pte);
}

pub fn leaf_phys(pte: u64) -> u64 {
    paging::pte_phys(pte)
}

pub fn leaf_with_phys(pte: u64, phys: u64) -> u64 {
    paging::pte_leaf_4k(phys, pte & 0x3ff)
}

pub fn leaf_writable(pte: u64) -> bool {
    pte & paging::PTE_W != 0
}

pub fn leaf_with_write(pte: u64, w: bool) -> u64 {
    if w { pte | paging::PTE_W } else { pte & !paging::PTE_W }
}

pub fn leaf_executable(pte: u64) -> bool {
    pte & paging::PTE_X != 0
}

/// Map a code page: RW so the loader can fill it, and executable.
pub fn map_user_code_page(aspace: u64, va: u64, pa: u64) -> bool {
    map_user_page_riscv64(aspace, va, pa, true)
}

pub fn map_user_stack_page(aspace: u64, va: u64, pa: u64) -> bool {
    map_user_page_riscv64(aspace, va, pa, false)
}

pub fn flush_user_tlb() {
    unsafe {
        core::arch::asm!("sfence.vma zero, zero", options(nostack));
    }
    // The other harts only when one has this address space loaded (a
    // thread of the process runs there), as x86_64: a hart keeps no
    // translation of a root it has switched away from (`switch_aspace`
    // flushes; there are no ASIDs). A shootdown for every flush, the one
    // after each map among them (`flush_user_tlb_added`), interrupted
    // every running hart and waited for each of them, for every map and
    // unmap of every process: with four harts an exec's waits added up to
    // seconds when one was slow to answer (CI #2604).
    if crate::task::aspace_loaded_elsewhere(crate::task::current_aspace()) {
        crate::smp::tlb_shootdown();
    }
}

/// Allocate Sv39 mid/leaf tables as needed so user maps can spill past one
/// 2 MiB leaf (code + 256 stack + 256 heap pages exceeds 512 PTEs). None,
/// with nothing allocated, when `va` is outside the user window
/// ([`in_user_window`]).
fn ensure_riscv_leaf(satp: u64, va: u64) -> Option<*mut [u64; 512]> {
    if !in_user_window(va) {
        return None;
    }
    let root_phys = paging::satp_root_phys(satp);
    let i2 = ((va >> 30) & 0x1ff) as usize;
    let i1 = ((va >> 21) & 0x1ff) as usize;
    unsafe {
        let root = &mut *mm::table(root_phys);
        let mid_pte = root[i2];
        if mid_pte & paging::PTE_V == 0 {
            let mid = mm::alloc_frame_site(3);
            root[i2] = paging::pte_table(mid);
        } else {
            assert!(
                mid_pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) == 0,
                "riscv user map: huge page in the way at L2"
            );
        }
        let mid = &mut *mm::table(paging::pte_phys(root[i2]));
        let leaf_pte = mid[i1];
        if leaf_pte & paging::PTE_V == 0 {
            let leaf = mm::alloc_frame_site(3);
            mid[i1] = paging::pte_table(leaf);
        } else {
            assert!(
                leaf_pte & (paging::PTE_R | paging::PTE_W | paging::PTE_X) == 0,
                "riscv user map: huge page in the way at L1"
            );
        }
        Some(mm::table(paging::pte_phys(mid[i1])))
    }
}

/// Write `pte` as the leaf entry of `va` (the tables made as needed).
/// False, with nothing written, when `va` is outside the user window.
fn write_leaf_riscv64(satp: u64, va: u64, pte: u64) -> bool {
    let i0 = ((va >> 12) & 0x1ff) as usize;
    let Some(leaf) = ensure_riscv_leaf(satp, va) else {
        return false;
    };
    unsafe {
        (*leaf)[i0] = pte;
    }
    true
}

fn map_user_page_riscv64(satp: u64, va: u64, pa: u64, exec: bool) -> bool {
    let mut flags = paging::PTE_V
        | paging::PTE_R
        | paging::PTE_W
        | paging::PTE_U
        | paging::PTE_A
        | paging::PTE_D;
    if exec {
        flags |= paging::PTE_X;
    }
    write_leaf_riscv64(satp, va, paging::pte_leaf_4k(pa, flags))
}

pub fn map_heap_page(satp: u64, va: u64, pa: u64) -> bool {
    let flags = paging::PTE_V
        | paging::PTE_R
        | paging::PTE_W
        | paging::PTE_U
        | paging::PTE_A
        | paging::PTE_D;
    write_leaf_riscv64(satp, va, paging::pte_leaf_4k(pa, flags))
}
