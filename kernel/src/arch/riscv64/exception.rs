//! Fault reporting for this arch's trap handlers (on top of `crate::exception`).

use alloc::format;

use crate::exception::{fatal_line, task_ctx};

pub fn riscv64_trap(code: u64, sepc: u64, stval: u64) -> ! {
    // A fault on an address (an access or a page fault, 1, 5, 7, 12, 13,
    // 15): what the tables hold for it, and the PCI function whose
    // registers it is, if it is one's.
    let memory = matches!(code, 1 | 5 | 7 | 12 | 13 | 15);
    let walk = if memory { super::paging::walk_text(stval) } else { alloc::string::String::new() };
    let device = if memory { super::pci::owner_text(stval) } else { alloc::string::String::new() };
    fatal_line(&format!(
        "trap scause={code:#x} sepc={sepc:#x} stval={stval:#x}{ctx};{walk}{device}",
        ctx = task_ctx(),
    ));
}
