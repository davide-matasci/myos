//! IDT + the local APIC timer, IPIs and MSI-X vectors.
//!
//! The local APIC is driven in x2APIC mode (its registers are MSRs
//! 0x800..) when the CPU has one (CPUID.01H:ECX[21]: every PC of the last
//! fifteen years), in xAPIC mode (the registers memory-mapped at the
//! IA32_APIC_BASE address, mapped here at HHDM+phys) otherwise. QEMU's TCG
//! has no x2APIC ("TCG doesn't support requested feature:
//! CPUID.01H:ECX.x2apic", CI #51), so CI runs the xAPIC path; real hardware
//! takes the other. PIC IRQ0 never arrives under Limine: the timer is the
//! LAPIC's.

use core::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use spin::Once;
use x86_64::VirtAddr;
use x86_64::structures::idt::{InterruptDescriptorTable, InterruptStackFrame, PageFaultErrorCode};

use super::gdt;
use crate::limine_boot;

const TIMER_VECTOR: u8 = 32;
const IPI_TLB_VECTOR: u8 = 33;
const IPI_RESCHED_VECTOR: u8 = 34;
const SPURIOUS_VECTOR: u8 = 0xFF;
const IA32_APIC_BASE: u32 = 0x1B;
const IA32_TSC_AUX: u32 = 0xC000_0103;
const APIC_EN: u64 = 1 << 11;
const APIC_EXTD: u64 = 1 << 10;

const SVR: u32 = 0xF0;
const TPR: u32 = 0x80;
const EOI: u32 = 0xB0;
const ICR_LOW: u32 = 0x300;
const LVT_TIMER: u32 = 0x320;
const LVT_LINT0: u32 = 0x350;
const LVT_LINT1: u32 = 0x360;
const INIT_COUNT: u32 = 0x380;
const CUR_COUNT: u32 = 0x390;
const DIV: u32 = 0x3E0;

static IDT: Once<InterruptDescriptorTable> = Once::new();
static TIMER_FIRED: AtomicBool = AtomicBool::new(false);
/// The xAPIC registers' virtual address (0 in x2APIC mode).
static LAPIC: AtomicUsize = AtomicUsize::new(0);
/// x2APIC mode: registers through MSRs, decided once by the BSP.
static X2APIC: AtomicBool = AtomicBool::new(false);
/// The first x2APIC MSR; register `off` of the xAPIC page is MSR
/// `X2APIC_MSR_BASE + off / 16`.
const X2APIC_MSR_BASE: u32 = 0x800;

#[repr(align(4096))]
struct Table([u64; 512]);

static mut SCRATCH: [Table; 3] = [Table([0; 512]), Table([0; 512]), Table([0; 512])];
static mut SCRATCH_USED: usize = 0;

fn rdmsr(msr: u32) -> u64 {
    let lo: u32;
    let hi: u32;
    unsafe {
        core::arch::asm!(
            "rdmsr",
            in("ecx") msr,
            out("eax") lo,
            out("edx") hi,
            options(nomem, nostack, preserves_flags),
        );
    }
    ((hi as u64) << 32) | (lo as u64)
}

fn wrmsr(msr: u32, val: u64) {
    let lo = val as u32;
    let hi = (val >> 32) as u32;
    unsafe {
        core::arch::asm!(
            "wrmsr",
            in("ecx") msr,
            in("eax") lo,
            in("edx") hi,
            options(nostack, preserves_flags),
        );
    }
}

fn cr3_phys() -> u64 {
    let c: u64;
    unsafe {
        core::arch::asm!("mov {c}, cr3", c = out(reg) c, options(nomem, nostack, preserves_flags));
    }
    c & !0xfff
}

fn table_at(phys: u64) -> *mut [u64; 512] {
    (limine_boot::hhdm_offset() + phys) as *mut [u64; 512]
}

fn alloc_table() -> (u64, *mut [u64; 512]) {
    unsafe {
        let i = SCRATCH_USED;
        SCRATCH_USED += 1;
        assert!(i < 3, "lapic map: out of scratch page tables");
        let p = core::ptr::addr_of_mut!(SCRATCH[i]);
        let phys = limine_boot::kernel_virt_to_phys(p as usize);
        (phys, core::ptr::addr_of_mut!((*p).0))
    }
}

fn ensure(entry: &mut u64) -> *mut [u64; 512] {
    if *entry & 1 != 0 {
        assert!(*entry & (1 << 7) == 0, "lapic map: huge page in the way");
        return table_at(*entry & !0xfff);
    }
    let (phys, ptr) = alloc_table();
    *entry = phys | 0b11;
    ptr
}

fn map_lapic(phys: u64) -> usize {
    let virt = limine_boot::hhdm_offset() + phys;
    let i4 = ((virt >> 39) & 0x1ff) as usize;
    let i3 = ((virt >> 30) & 0x1ff) as usize;
    let i2 = ((virt >> 21) & 0x1ff) as usize;
    let i1 = ((virt >> 12) & 0x1ff) as usize;
    unsafe {
        let pml4 = table_at(cr3_phys());
        let pdpt = ensure(&mut (*pml4)[i4]);
        let pd = ensure(&mut (*pdpt)[i3]);
        let pt = ensure(&mut (*pd)[i2]);
        // present, writable, PWT, PCD, NX: uncacheable MMIO
        (*pt)[i1] = phys | 0b11 | (1 << 3) | (1 << 4) | (1u64 << 63);
        core::arch::asm!("invlpg [{v}]", v = in(reg) virt, options(nostack, preserves_flags));
    }
    virt as usize
}

fn lapic_w(off: u32, val: u32) {
    if X2APIC.load(Ordering::Relaxed) {
        wrmsr(X2APIC_MSR_BASE + off / 16, u64::from(val));
        return;
    }
    let b = LAPIC.load(Ordering::SeqCst);
    unsafe {
        core::ptr::write_volatile((b + off as usize) as *mut u32, val);
    }
}

/// Enable this CPU's local APIC, in x2APIC mode when the BSP chose it, and
/// map the xAPIC registers otherwise (once: every CPU sees the same page).
fn enable_lapic() {
    let mut base = rdmsr(IA32_APIC_BASE) | APIC_EN;
    if X2APIC.load(Ordering::Relaxed) {
        base |= APIC_EXTD;
        wrmsr(IA32_APIC_BASE, base);
        return;
    }
    base &= !APIC_EXTD;
    wrmsr(IA32_APIC_BASE, base);
    if LAPIC.load(Ordering::SeqCst) == 0 {
        let va = map_lapic(base & 0xffff_f000);
        LAPIC.store(va, Ordering::SeqCst);
    }
}

/// This CPU's local APIC on (`apic`, the interrupt controller): enabled,
/// every priority accepted, the spurious vector set, LINT0/1 masked.
pub(super) fn lapic_init_cpu() {
    enable_lapic();
    lapic_w(SVR, 0x100 | u32::from(SPURIOUS_VECTOR));
    lapic_w(TPR, 0);
    lapic_w(LVT_LINT0, 1 << 16);
    lapic_w(LVT_LINT1, 1 << 16);
}

/// The end of the interrupt this CPU is handling.
pub(super) fn lapic_eoi() {
    lapic_w(EOI, 0);
}

pub fn init() {
    // Keep IF clear through I/O APIC and FPU setup. Start the BSP timer
    // immediately before checking its delivery in wait_for_interrupt_proof.
    x86_64::instructions::interrupts::disable();
    super::gdt::init();

    let idt = IDT.call_once(|| {
        let mut idt = InterruptDescriptorTable::new();
        // The exceptions a userspace instruction can raise: from ring 3 a
        // stub saves the registers and raises the fault's signal
        // (`x86_user_trap`), from the kernel the stub goes on to the
        // handler named. The others would hit a non-present IDT gate and
        // escalate to a double fault; those that are not a program's
        // signal kill the faulting task when it came from ring 3.
        let addr = |stub: unsafe extern "C" fn()| VirtAddr::new(stub as usize as u64);
        unsafe {
            // `int3` from ring 3 too (a gate userspace may use): SIGTRAP.
            idt.breakpoint
                .set_handler_addr(addr(trap_breakpoint))
                .set_privilege_level(x86_64::PrivilegeLevel::Ring3);
            idt.page_fault.set_handler_addr(addr(trap_page_fault));
            idt.general_protection_fault.set_handler_addr(addr(trap_general_protection));
            idt.divide_error.set_handler_addr(addr(trap_divide_error));
            idt.debug.set_handler_addr(addr(trap_debug));
            idt.overflow.set_handler_addr(addr(trap_overflow));
            idt.bound_range_exceeded.set_handler_addr(addr(trap_bound_range));
            idt.invalid_opcode.set_handler_addr(addr(trap_invalid_opcode));
            idt.x87_floating_point.set_handler_addr(addr(trap_x87_fp));
            idt.alignment_check.set_handler_addr(addr(trap_alignment_check));
            idt.simd_floating_point.set_handler_addr(addr(trap_simd_fp));
        }
        idt.device_not_available.set_handler_fn(device_not_available);
        idt.invalid_tss.set_handler_fn(invalid_tss);
        idt.segment_not_present.set_handler_fn(segment_not_present);
        idt.stack_segment_fault.set_handler_fn(stack_segment);
        unsafe {
            idt.double_fault
                .set_handler_fn(double_fault)
                .set_stack_index(gdt::DOUBLE_FAULT_IST_INDEX);
            idt.non_maskable_interrupt.set_handler_fn(nmi).set_stack_index(gdt::NMI_IST_INDEX);
        }
        // The timer and the reschedule IPI from ring 3 save the user
        // registers too: the signals a reschedule delivers need them.
        unsafe {
            idt[TIMER_VECTOR].set_handler_addr(addr(trap_timer));
            idt[IPI_RESCHED_VECTOR].set_handler_addr(addr(trap_ipi_resched));
        }
        idt[IPI_TLB_VECTOR].set_handler_fn(ipi_tlb);
        idt[SPURIOUS_VECTOR].set_handler_fn(spurious);
        // Device vectors (MSI-X messages, I/O APIC pins): one IDT stub per
        // vector, all funnelled into `irq::dispatch`.
        for (i, stub) in DEVICE_STUBS.into_iter().enumerate() {
            idt[DEVICE_VECTOR_BASE + i as u8].set_handler_fn(stub);
        }
        idt
    });
    idt.load();

    wrmsr(IA32_TSC_AUX, 0);
    super::user::load_percpu_gs(0);

    X2APIC.store(super::cpu::has_x2apic(), Ordering::SeqCst);
    let chip = crate::irqchip::root();
    chip.init_cpu();
    let mode = if X2APIC.load(Ordering::Relaxed) { "x2apic" } else { "xapic" };
    crate::console::status_info(&alloc::format!("{}: {mode}", chip.name()));
}

/// Scheduler tick rate: 100 Hz, as on aarch64 and riscv64 ([`timer_deadline`]
/// brings a sleep's wake-up forward). At 1 kHz the ticks and the vCPU exits
/// they cause cost a self-hosted core+alloc build 10-14% under TCG.
const TICK_HZ: u64 = 100;
// A nominal 1 GHz LAPIC at divide-by-one. The old 100_000 fallback
// could produce 10,000 interrupts/s on a VM with an uncalibrated TSC.
const FALLBACK_INIT_COUNT: u32 = (1_000_000_000 / TICK_HZ) as u32;
static INIT_COUNT_CACHED: AtomicUsize = AtomicUsize::new(0);

fn timer_init_count() -> u32 {
    INIT_COUNT_CACHED.load(Ordering::SeqCst) as u32
}

/// Masked one-shot at divide-by-one. Bound the spin independently of
/// the clock we are using, in case the TSC itself stops advancing.
fn measure_lapic() -> Option<u64> {
    lapic_w(LVT_TIMER, u32::from(TIMER_VECTOR) | (1 << 16));
    lapic_w(DIV, 0xB);
    lapic_w(INIT_COUNT, u32::MAX);
    let start = crate::time::monotonic_ns();
    let mut rate = None;
    for _ in 0..5_000_000 {
        let ns = crate::time::monotonic_ns().wrapping_sub(start);
        if ns >= 20_000_000 {
            let counts = u32::MAX - lapic_r(CUR_COUNT);
            let end = crate::time::monotonic_ns().wrapping_sub(start);
            // Discard a read delayed by more than 5% of the interval.
            if end.wrapping_sub(ns) <= ns / 20 {
                rate = super::calibration::lapic_rate(counts, end);
            }
            break;
        }
        core::hint::spin_loop();
    }
    lapic_w(INIT_COUNT, 0);
    rate
}

fn arm_timer(count: u32) {
    lapic_w(DIV, 0xB);
    lapic_w(LVT_TIMER, u32::from(TIMER_VECTOR) | (1 << 17)); // periodic
    lapic_w(INIT_COUNT, count);
}

fn start_bsp_timer() {
    // A delayed register read can spoil one sample on a busy host.
    let rate = measure_lapic().or_else(measure_lapic);
    let count = match rate {
        Some(hz) if (1_000..=u64::from(u32::MAX / 2)).contains(&(hz / TICK_HZ)) => {
            let count = (hz / TICK_HZ) as u32;
            let source = if crate::time::clock_hz() == 0 { "nominal TSC" } else { "TSC" };
            crate::console::status_info(&alloc::format!("lapic timer: {hz} Hz ({source}), initial count {count}"));
            count
        }
        _ => {
            crate::console::status_warn(&alloc::format!(
                "lapic timer: calibration failed, fallback initial count {FALLBACK_INIT_COUNT}"
            ));
            FALLBACK_INIT_COUNT
        }
    };
    INIT_COUNT_CACHED.store(count as usize, Ordering::SeqCst);
    arm_timer(count);
}

/// The CPUs whose current timer period [`cut_period`] cut short.
static SHORTENED: [AtomicBool; crate::smp::MAX_CPUS] = [const { AtomicBool::new(false) }; crate::smp::MAX_CPUS];

/// Fire this CPU's timer at `deadline_ns` (monotonic) when that comes before
/// its next tick: the one LAPIC timer stays periodic, its current period is
/// cut to end at the deadline, and the tick puts the normal period back
/// (cutting it again for a deadline still ahead).
pub fn timer_deadline(deadline_ns: u64) {
    if crate::time::clock_hz() == 0 {
        return; // no calibrated count per ns: wake on the tick
    }
    x86_64::instructions::interrupts::without_interrupts(|| {
        cut_period(crate::smp::cpu_id().min(crate::smp::MAX_CPUS - 1), deadline_ns);
    });
}

/// Cut this CPU's current timer period to end at `deadline_ns` if it would
/// end later, but not under 1% of a tick: the period repeats until the tick
/// handler puts the normal one back, and a period of a few counts (a
/// deadline that just passed) kept QEMU's main loop firing the timer, which
/// starved the serial input. Interrupts off.
fn cut_period(cpu: usize, deadline_ns: u64) {
    let left_ns = deadline_ns.saturating_sub(crate::time::monotonic_ns());
    let per_tick = u128::from(timer_init_count());
    let counts = (u128::from(left_ns) * per_tick * u128::from(TICK_HZ) / 1_000_000_000).max(per_tick / 100);
    if counts < u128::from(lapic_r(CUR_COUNT)) {
        SHORTENED[cpu].store(true, Ordering::Relaxed);
        lapic_w(INIT_COUNT, counts as u32);
    }
}

/// The CPUs whose tick [`timer_idle`] stopped.
static TICK_STOPPED: [AtomicBool; crate::smp::MAX_CPUS] = [const { AtomicBool::new(false) }; crate::smp::MAX_CPUS];

/// This CPU halts with nothing to run: stop its tick and fire its timer at
/// `wake_ns` (monotonic), but not under 1% of a tick from now (see
/// [`cut_period`]). The count is clamped to 32 bits: a fast LAPIC wakes
/// sooner than asked, never later. Interrupts off.
///
/// The timer stays periodic, with the time to `wake_ns` as its period:
/// whatever ends the halt puts the tick's period back ([`timer_resume`])
/// long before a second one. One write of the count each way; switching
/// the timer to one-shot and back was two more per halt, each a trip out
/// of the guest under KVM without APICv and a slow MMIO access under TCG.
pub fn timer_idle(wake_ns: u64) {
    if crate::time::clock_hz() == 0 {
        return; // no calibrated count per ns: keep the tick
    }
    let cpu = crate::smp::cpu_id().min(crate::smp::MAX_CPUS - 1);
    let left_ns = wake_ns.saturating_sub(crate::time::monotonic_ns());
    let per_tick = u128::from(timer_init_count());
    let counts = (u128::from(left_ns) * per_tick * u128::from(TICK_HZ) / 1_000_000_000)
        .clamp(per_tick / 100, u128::from(u32::MAX));
    SHORTENED[cpu].store(false, Ordering::Relaxed);
    TICK_STOPPED[cpu].store(true, Ordering::Relaxed);
    // Writing INIT_COUNT starts the new period.
    lapic_w(INIT_COUNT, counts as u32);
}

/// The periodic tick back on this CPU if [`timer_idle`] stopped it.
/// Interrupts off.
pub fn timer_resume() {
    let cpu = crate::smp::cpu_id().min(crate::smp::MAX_CPUS - 1);
    if !TICK_STOPPED[cpu].swap(false, Ordering::Relaxed) {
        return;
    }
    lapic_w(INIT_COUNT, timer_init_count());
}

/// At a tick: the normal period back after a cut one, then cut again for
/// the earliest sleep deadline still ahead (`task::next_deadline_ns`).
fn rearm_period() {
    let cpu = crate::smp::cpu_id().min(crate::smp::MAX_CPUS - 1);
    if SHORTENED[cpu].swap(false, Ordering::Relaxed) {
        lapic_w(INIT_COUNT, timer_init_count());
    }
    let deadline = crate::task::next_deadline_ns();
    if deadline != u64::MAX && deadline > crate::time::monotonic_ns() {
        cut_period(cpu, deadline);
    }
}

/// Secondary CPU: IDT already built by BSP; enable this CPU's local APIC timer.
pub fn ap_init(logical: usize) {
    x86_64::instructions::interrupts::disable();
    if let Some(idt) = IDT.get() {
        idt.load();
    }
    super::gdt::load_for_ap(logical);
    wrmsr(IA32_TSC_AUX, logical as u64);
    super::user::load_percpu_gs(logical);

    crate::irqchip::root().init_cpu();
    arm_timer(timer_init_count());
    // Leave IF clear — `task::ap_idle_loop` enables IRQs only after CURRENT
    // and the idle task exist (otherwise an early IPI/timer schedules with
    // CURRENT==0 and corrupts the BSP's task 0).
}

/// A halted BSP cannot notice a deadline when the timer never fires.
/// Poll with interrupts enabled, then retry once with a fresh calibration.
pub fn wait_for_interrupt_proof() {
    use x86_64::instructions::interrupts;

    for attempt in 1..=2 {
        start_bsp_timer();
        let start = crate::time::monotonic_ns();
        interrupts::enable();
        for _ in 0..20_000_000 {
            if TIMER_FIRED.load(Ordering::SeqCst) {
                return;
            }
            if crate::time::monotonic_ns().wrapping_sub(start) >= 1_000_000_000 {
                break;
            }
            core::hint::spin_loop();
        }
        interrupts::disable();
        if TIMER_FIRED.load(Ordering::SeqCst) {
            interrupts::enable();
            return;
        }
        // Snapshot before masking or reprogramming. Vector 32 is bit 0
        // of the second pending (IRR) and in-service (ISR) registers.
        crate::console::status_warn(&alloc::format!(
            "lapic timer: no tick (attempt {attempt}) lvt={:#x} div={:#x} initial={} current={} \
             svr={:#x} tpr={:#x} irr1={:#x} isr1={:#x}",
            lapic_r(LVT_TIMER), lapic_r(DIV), lapic_r(INIT_COUNT), lapic_r(CUR_COUNT),
            lapic_r(SVR), lapic_r(TPR), lapic_r(0x210), lapic_r(0x110),
        ));
    }
    crate::console::status_fail("interrupts: no LAPIC timer tick after retry");
    super::halt();
}

extern "x86-interrupt" fn breakpoint(frame: InterruptStackFrame) {
    validate_interrupt_return(&frame);
}

/// Validate the user part of an IDT frame before the handler's generated
/// `iretq`. Kernel frames contain a kernel stack pointer and are unchanged.
fn validate_interrupt_return(frame: &InterruptStackFrame) {
    if frame.code_segment.0 & 3 == 3 {
        super::user::validate_user_return(
            frame.instruction_pointer.as_u64() as usize,
            frame.stack_pointer.as_u64() as usize,
        );
    }
}

/// First LAPIC vector handed to devices (PCI MSI and MSI-X, I/O APIC
/// pins, the IOMMU's own interrupt).
const DEVICE_VECTOR_BASE: u8 = 48;
/// How many: vectors 48 to 111, priority classes 3 to 6 (above the timer
/// and the IPIs, below the spurious vector), one bit each in
/// [`DEVICE_VECTORS_USED`].
const DEVICE_VECTORS: u8 = 64;
/// The device vectors given out, a bit each (bit n: `DEVICE_VECTOR_BASE + n`).
static DEVICE_VECTORS_USED: AtomicU64 = AtomicU64::new(0);

/// A free device vector (its `irq::dispatch` number), the lowest, or
/// `None` when all are taken.
pub fn alloc_vector() -> Option<u8> {
    let mut used = DEVICE_VECTORS_USED.load(Ordering::SeqCst);
    loop {
        let n = (!used).trailing_zeros();
        if n >= u32::from(DEVICE_VECTORS) {
            return None;
        }
        match DEVICE_VECTORS_USED.compare_exchange(used, used | 1u64 << n, Ordering::SeqCst, Ordering::SeqCst) {
            Ok(_) => return Some(DEVICE_VECTOR_BASE + n as u8),
            Err(now) => used = now,
        }
    }
}

/// Give device vector `vector` back ([`alloc_vector`]).
pub fn free_vector(vector: u8) {
    if let Some(n) = vector.checked_sub(DEVICE_VECTOR_BASE).filter(|n| *n < DEVICE_VECTORS) {
        DEVICE_VECTORS_USED.fetch_and(!(1u64 << n), Ordering::SeqCst);
    }
}

/// The device vectors taken and how many there are, for
/// `/proc/interrupts`.
pub fn vectors() -> (u32, u32) {
    (DEVICE_VECTORS_USED.load(Ordering::Relaxed).count_ones(), u32::from(DEVICE_VECTORS))
}

/// The IDT stubs of the device vectors, `DEVICE_STUBS[n]` for vector
/// `DEVICE_VECTOR_BASE + n`: an x86 interrupt handler gets no vector
/// number, so each one has its own.
macro_rules! device_stubs {
    ($($n:literal)*) => {
        const DEVICE_STUBS: [extern "x86-interrupt" fn(InterruptStackFrame); DEVICE_VECTORS as usize] = [$({
            extern "x86-interrupt" fn stub(frame: InterruptStackFrame) {
                let vector = u32::from(DEVICE_VECTOR_BASE) + $n;
                crate::irq::dispatch(vector);
                crate::irqchip::root().complete(vector);
                validate_interrupt_return(&frame);
            }
            stub
        }),*];
    };
}
device_stubs!(
    0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15
    16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31
    32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47
    48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63
);

/// The local APICs run in x2APIC mode.
pub fn x2apic_mode() -> bool {
    X2APIC.load(Ordering::Relaxed)
}

/// The BSP's MSI message address. It names the destination in 8 bits: a
/// BSP with a larger x2APIC id needs interrupt remapping to be reached.
fn msi_address() -> Option<u32> {
    let apic_id = crate::smp::cpu_hw_id(0) as u32;
    (apic_id <= 0xFF).then_some(0xFEE0_0000 | (apic_id << 12))
}

/// The message (address, data) a PCI function sends to raise `vector` on
/// the BSP: through the IOMMU's interrupt remapping where there is one
/// (an entry of the function's own, named the unit's way), else the
/// LAPIC's address and the vector.
fn msi_message(bus: u8, slot: u8, func: u8, vector: u8) -> Option<(u32, u32)> {
    if let Some(message) = crate::iommu::remap_msi(bus, slot, func, vector) {
        return Some(message);
    }
    Some((msi_address()?, u32::from(vector)))
}

/// A fresh device vector and the MSI message address that raises it on the
/// BSP: what a device's own message register takes (the IOMMU's fault
/// event). `None` when the vectors are gone or the BSP needs remapping.
pub fn alloc_msi() -> Option<(u32, u32)> {
    let address = msi_address()?;
    Some((u32::from(alloc_vector()?), address))
}

/// A fresh LAPIC vector on the BSP for the PCI function, and the message
/// that raises it, programmed by `enable` (MSI-X or MSI): the vector
/// (`irq::dispatch` number). Nothing is kept when `enable` fails.
fn pci_message_setup(bus: u8, slot: u8, func: u8, enable: fn(u8, u8, u8, crate::msi::Message) -> bool) -> Option<u32> {
    let vector = alloc_vector()?;
    let Some((address, data)) = msi_message(bus, slot, func, vector) else {
        free_vector(vector);
        return None;
    };
    if !enable(bus, slot, func, crate::msi::Message { address: u64::from(address), data }) {
        crate::iommu::unremap_msi(bus, slot, func, vector);
        free_vector(vector);
        return None;
    }
    Some(u32::from(vector))
}

/// MSI-X table entry 0 of the PCI function raising a fresh LAPIC vector
/// on the BSP, MSI-X on (`msi::msix_enable`). Returns the vector. The
/// caller still has to point the device's queue at entry 0 (virtio:
/// `queue_msix_vector`).
pub fn pci_msix_setup(bus: u8, slot: u8, func: u8) -> Option<u32> {
    if !crate::msi::has_msix(bus, slot, func) {
        return None;
    }
    pci_message_setup(bus, slot, func, crate::msi::msix_enable)
}

/// A function with MSI and no MSI-X (QEMU's `edu`): its one message raises
/// a fresh LAPIC vector on the BSP. Returns the vector.
pub fn pci_msi_setup(bus: u8, slot: u8, func: u8) -> Option<u32> {
    if !crate::msi::has_msi(bus, slot, func) {
        return None;
    }
    pci_message_setup(bus, slot, func, crate::msi::msi_enable)
}

/// The function's MSI-X or MSI turned off, if one is on (what
/// [`pci_msix_setup`] or [`pci_msi_setup`] turned on, `msi::disable`), and
/// `vector` given back with the IOMMU's remapping entry for it: whether
/// one was on.
pub fn pci_msi_release(bus: u8, slot: u8, func: u8, vector: u8) -> bool {
    let on = crate::msi::disable(bus, slot, func);
    if on {
        crate::iommu::unremap_msi(bus, slot, func, vector);
        free_vector(vector);
    }
    on
}

extern "x86-interrupt" fn spurious(frame: InterruptStackFrame) {
    validate_interrupt_return(&frame);
}

fn read_cr2() -> u64 {
    let cr2: u64;
    unsafe {
        core::arch::asm!("mov {}, cr2", out(reg) cr2, options(nomem, nostack, preserves_flags));
    }
    cr2
}

/// An NMI: the stuck-CPU report's sample (`sample_cpu`). It says where
/// the CPU was: the interrupted address and, in the kernel, the words on
/// its stack that point into the kernel's code (likely return addresses:
/// the kernel keeps no frame pointers). It takes no lock and touches no
/// per-CPU state but the id register, since it may land anywhere.
extern "x86-interrupt" fn nmi(frame: InterruptStackFrame) {
    unsafe extern "C" {
        static __etext: u8;
    }
    crate::task::halt_if_panicked();
    let cpu = super::cpu::cpu_id_reg();
    let rip = frame.instruction_pointer.as_u64();
    let user = frame.code_segment.0 & 3 == 3;
    let mut calls = [0u64; crate::task::SAMPLE_CALLS];
    let sp0 = frame.stack_pointer.as_u64() & !7;
    // A kernel stack only: between `syscall` and the switch to it, and
    // before `sysret`, the stack is still the user's while CS says
    // kernel, and a page of it may be gone (another thread's munmap): a
    // fault here would be the kernel's.
    if !user && sp0 >= 0xffff_8000_0000_0000 {
        let text = 0xffff_ffff_8000_0000u64..core::ptr::addr_of!(__etext) as u64;
        let mut sp = sp0;
        let mut n = 0;
        // A short look: the words up to the end of the stack's page, at
        // most 512, so the read stays inside the interrupted stack.
        let end = (sp | 0xfff) + 1;
        while sp < end && sp - sp0 < 512 * 8 && n < calls.len() {
            let w = unsafe { core::ptr::read_volatile(sp as *const u64) };
            if text.contains(&w) {
                calls[n] = w;
                n += 1;
            }
            sp += 8;
        }
    }
    crate::task::lockup_sampled(cpu, rip, user, &calls);
}

/// Ask `cpu` where it is (an NMI, which interrupts it even with its
/// interrupts off): `nmi` answers through `task::lockup_sampled`.
pub fn sample_cpu(cpu: usize) -> bool {
    if cpu >= crate::smp::MAX_CPUS || !crate::smp::cpu_online(cpu) {
        return false;
    }
    let apic = crate::smp::cpu_hw_id(cpu) as u32;
    // Delivery mode NMI (100b): the vector is ignored.
    send_ipi_apic_mode(apic, 0, 0b100 << 8);
    true
}

extern "x86-interrupt" fn double_fault(frame: InterruptStackFrame, _code: u64) -> ! {
    super::exception::x86_double_fault(
        frame.instruction_pointer.as_u64(),
        frame.stack_pointer.as_u64(),
    );
}

/// A vector with no error code: kill the task with `$sig` if it faulted in
/// ring 3 (the vectors with a stub reach here from the kernel only).
macro_rules! user_exc {
    ($name:ident, $label:literal, $sig:ident) => {
        extern "x86-interrupt" fn $name(frame: InterruptStackFrame) {
            let user = frame.code_segment.0 & 3 == 3;
            super::exception::x86_exception(
                crate::signal::$sig,
                $label,
                frame.instruction_pointer.as_u64(),
                frame.stack_pointer.as_u64(),
                0,
                user,
            );
        }
    };
}
/// A vector that pushes an error code.
macro_rules! user_exc_code {
    ($name:ident, $label:literal, $sig:ident) => {
        extern "x86-interrupt" fn $name(frame: InterruptStackFrame, code: u64) {
            let user = frame.code_segment.0 & 3 == 3;
            super::exception::x86_exception(
                crate::signal::$sig,
                $label,
                frame.instruction_pointer.as_u64(),
                frame.stack_pointer.as_u64(),
                code,
                user,
            );
        }
    };
}
user_exc!(divide_error, "divide error", SIGFPE);
user_exc!(debug_exc, "debug", SIGTRAP);
user_exc!(overflow_exc, "overflow", SIGSEGV);
user_exc!(bound_range, "bound range exceeded", SIGSEGV);
user_exc!(invalid_opcode, "invalid opcode", SIGILL);
user_exc!(device_not_available, "device not available", SIGSEGV);
user_exc!(x87_fp, "x87 floating point", SIGFPE);
user_exc!(simd_fp, "simd floating point", SIGFPE);
user_exc_code!(invalid_tss, "invalid tss", SIGSEGV);
user_exc_code!(segment_not_present, "segment not present", SIGBUS);
user_exc_code!(stack_segment, "stack segment fault", SIGBUS);
user_exc_code!(alignment_check, "alignment check", SIGBUS);

/// The entry of a fault a program can raise. From the kernel: `$kernel`,
/// its `x86-interrupt` handler, with the stack as the CPU left it. From
/// ring 3: `x86_user_trap_common` with the vector and the error code (0
/// for a vector without one).
macro_rules! trap_stub {
    ($stub:ident, $vector:literal, $kernel:ident) => {
        trap_stub!(@ $stub, $vector, $kernel, "8", "push 0");
    };
    ($stub:ident, $vector:literal, $kernel:ident, code) => {
        trap_stub!(@ $stub, $vector, $kernel, "16", "");
    };
    (@ $stub:ident, $vector:literal, $kernel:ident, $cs:literal, $push_code:literal) => {
        core::arch::global_asm!(
            ".pushsection .text",
            concat!(".global ", stringify!($stub)),
            concat!(stringify!($stub), ":"),
            concat!("test byte ptr [rsp + ", $cs, "], 3"),
            "jz {kernel}",
            $push_code,
            concat!("push ", $vector),
            "jmp x86_user_trap_common",
            ".popsection",
            kernel = sym $kernel,
        );
        unsafe extern "C" {
            fn $stub();
        }
    };
}
trap_stub!(trap_divide_error, 0, divide_error);
trap_stub!(trap_debug, 1, debug_exc);
trap_stub!(trap_breakpoint, 3, breakpoint);
trap_stub!(trap_overflow, 4, overflow_exc);
trap_stub!(trap_bound_range, 5, bound_range);
trap_stub!(trap_invalid_opcode, 6, invalid_opcode);
trap_stub!(trap_general_protection, 13, general_protection, code);
trap_stub!(trap_page_fault, 14, page_fault, code);
trap_stub!(trap_x87_fp, 16, x87_fp);
trap_stub!(trap_alignment_check, 17, alignment_check, code);
trap_stub!(trap_simd_fp, 19, simd_fp);
// The interrupts that preempt a task (`x86_user_trap` runs their handler
// and then the task's signals, `signal::on_user_interrupt`).
trap_stub!(trap_timer, 32, timer);
trap_stub!(trap_ipi_resched, 34, ipi_resched);
const _: () = assert!(TIMER_VECTOR == 32 && IPI_RESCHED_VECTOR == 34);

// A fault from ring 3. The stack holds the vector, the error code, then the
// CPU's frame (rip, cs, rflags, rsp, ss); below them goes the block of user
// registers a syscall's is (`user::SyscallRegs`: rsp, rip, r8, r9, rflags,
// r10, rdx, rsi, rdi, rax, rcx, r11; rbx, rbp and r12-r15 the Rust code
// keeps), which `x86_user_trap` may redirect to a signal handler. The rip,
// rsp and rflags words go back into the CPU's frame for iretq.
core::arch::global_asm!(
    r#"
    .pushsection .text
    .global x86_user_trap_common
x86_user_trap_common:
    push r11
    push rcx
    push rax
    push rdi
    push rsi
    push rdx
    push r10
    push qword ptr [rsp + 88]   # rflags
    push r9
    push r8
    push qword ptr [rsp + 96]   # rip
    push qword ptr [rsp + 128]  # rsp
    mov rdi, [rsp + 96]         # vector
    mov rsi, [rsp + 104]        # error code
    mov rdx, rsp
    sub rsp, 8                  # the call's 16-byte alignment
    cld
    call {trap}
    add rsp, 8
    cli
    mov rax, [rsp]
    mov [rsp + 136], rax
    mov rax, [rsp + 8]
    mov [rsp + 112], rax
    mov rax, [rsp + 32]
    mov [rsp + 128], rax
    add rsp, 16
    pop r8
    pop r9
    add rsp, 8
    pop r10
    pop rdx
    pop rsi
    pop rdi
    pop rax
    pop rcx
    pop r11
    add rsp, 16                 # vector, error code
    iretq
    .popsection
    "#,
    trap = sym x86_user_trap,
);

/// A fault from ring 3 (vector `vector`, error code `code`), the user
/// registers in `block`: page in a page not touched yet; otherwise raise
/// the fault's signal, and end the task if the program does not catch it.
/// The timer and the reschedule IPI from ring 3 come here too: after their
/// handler the preempted task's pending signals act, from the block.
extern "C" fn x86_user_trap(vector: u64, code: u64, block: *mut u64) {
    use crate::signal::{code::*, *};
    let mut regs = crate::user::SyscallRegs::from_ptr(block);
    if vector == u64::from(TIMER_VECTOR) || vector == u64::from(IPI_RESCHED_VECTOR) {
        if vector == u64::from(TIMER_VECTOR) {
            timer_interrupt();
        } else {
            resched_interrupt();
        }
        on_user_interrupt(&mut regs);
        super::user::validate_user_return(regs.pc(), regs.sp());
        return;
    }
    let (rip, rsp) = (regs.pc() as u64, regs.sp() as u64);
    let mut raise = |sig, code, addr: u64| on_fault(&mut regs, Info { sig, code, addr: addr as usize, from: 0 });
    match vector {
        14 => {
            let cr2 = read_cr2();
            let pf = PageFaultErrorCode::from_bits_truncate(code);
            if crate::user::fault_in(cr2 as usize, pf_access(pf)) {
                super::user::validate_user_return(regs.pc(), regs.sp());
                return;
            }
            let si = segv_code(cr2 as usize, pf.contains(PageFaultErrorCode::PROTECTION_VIOLATION));
            if !raise(SIGSEGV, si, cr2) {
                super::exception::x86_page_fault(cr2, rip, rsp, code, true);
            }
        }
        13 => {
            if !raise(SIGSEGV, SI_KERNEL, 0) {
                super::exception::x86_general_protection(rip, rsp, code, 0, true);
            }
        }
        _ => {
            let (sig, si, addr, name) = match vector {
                0 => (SIGFPE, FPE_INTDIV, rip, "divide error"),
                1 => (SIGTRAP, TRAP_TRACE, rip, "debug"),
                3 => (SIGTRAP, TRAP_BRKPT, rip, "breakpoint"),
                4 => (SIGSEGV, SI_KERNEL, 0, "overflow"),
                5 => (SIGSEGV, SI_KERNEL, 0, "bound range exceeded"),
                6 => (SIGILL, ILL_ILLOPN, rip, "invalid opcode"),
                16 => (SIGFPE, fpe_code(x87_exceptions()), rip, "x87 floating point"),
                17 => (SIGBUS, BUS_ADRALN, 0, "alignment check"),
                _ => (SIGFPE, fpe_code(simd_exceptions()), rip, "simd floating point"),
            };
            if !raise(sig, si, addr) {
                super::exception::x86_exception(sig, name, rip, rsp, code, true);
            }
        }
    }
    super::user::validate_user_return(regs.pc(), regs.sp());
}

/// The `si_code` of an FP exception from its unmasked status bits (x87 and
/// SSE share them: invalid, denormal, divide by zero, overflow, underflow,
/// precision), the first in Linux's order; `FPE_FLTUNK` when none is (a
/// fault code all the same, not a signal sent's).
fn fpe_code(e: u32) -> u32 {
    use crate::signal::code::*;
    if e & 0x01 != 0 {
        FPE_FLTINV
    } else if e & 0x04 != 0 {
        FPE_FLTDIV
    } else if e & 0x08 != 0 {
        FPE_FLTOVF
    } else if e & 0x12 != 0 {
        FPE_FLTUND
    } else if e & 0x20 != 0 {
        FPE_FLTRES
    } else {
        FPE_FLTUNK
    }
}

/// The x87 exceptions raised and not masked.
fn x87_exceptions() -> u32 {
    let (mut sw, mut cw) = (0u16, 0u16);
    unsafe {
        core::arch::asm!("fnstsw [{}]", "fnstcw [{}]", in(reg) &mut sw, in(reg) &mut cw, options(nostack));
    }
    (sw & !cw & 0x3f) as u32
}

/// The SSE exceptions raised and not masked (MXCSR: flags in bits 0-5,
/// their masks in 7-12).
fn simd_exceptions() -> u32 {
    let mut mxcsr = 0u32;
    unsafe {
        core::arch::asm!("stmxcsr [{}]", in(reg) &mut mxcsr, options(nostack));
    }
    mxcsr & !(mxcsr >> 7) & 0x3f
}

extern "x86-interrupt" fn general_protection(frame: InterruptStackFrame, code: u64) {
    let user = frame.code_segment.0 & 3 == 3;
    // For a kernel #GP, the prologue's `push rbp` saved the faulting frame's
    // RBP at [rbp]; read it for SSE-alignment diagnosis. Not from ring 3: RBP
    // may still hold the user's value there (0 → a kernel page fault here).
    let mut saved_rbp: u64 = 0;
    if !user {
        unsafe {
            core::arch::asm!(
                "mov {}, [rbp]",
                out(reg) saved_rbp,
                options(nostack, preserves_flags),
            );
        }
    }
    super::exception::x86_general_protection(
        frame.instruction_pointer.as_u64(),
        frame.stack_pointer.as_u64(),
        code,
        saved_rbp,
        user,
    );
}

/// The access a page fault's error code says was refused.
fn pf_access(code: PageFaultErrorCode) -> crate::user::Access {
    if code.contains(PageFaultErrorCode::INSTRUCTION_FETCH) {
        crate::user::Access::Exec
    } else if code.contains(PageFaultErrorCode::CAUSED_BY_WRITE) {
        crate::user::Access::Write
    } else {
        crate::user::Access::Read
    }
}

extern "x86-interrupt" fn page_fault(frame: InterruptStackFrame, code: PageFaultErrorCode) {
    // A user mmap page not touched yet (a kernel copy of a user buffer;
    // ring 3's go to `x86_user_trap`): page it in and retry the access.
    let access = pf_access(code);
    // A page not mapped yet, or a protection fault from userspace: a store
    // to a present page the page cache or a fork shares read-only
    // (`fault_in` copies it), a fetch or a load a stale translation
    // refuses, or a page whose region was made executable after it was
    // mapped (`fault_in` fixes the entry, or says it is a real violation).
    let user = code.contains(PageFaultErrorCode::USER_MODE);
    if (!code.contains(PageFaultErrorCode::PROTECTION_VIOLATION) || user) && crate::user::fault_in(read_cr2() as usize, access) {
        return;
    }
    super::exception::x86_page_fault(
        read_cr2(),
        frame.instruction_pointer.as_u64(),
        frame.stack_pointer.as_u64(),
        code.bits() as u64,
        code.contains(PageFaultErrorCode::USER_MODE),
    );
}

fn lapic_r(off: u32) -> u32 {
    if X2APIC.load(Ordering::Relaxed) {
        return rdmsr(X2APIC_MSR_BASE + off / 16) as u32;
    }
    let b = LAPIC.load(Ordering::SeqCst);
    unsafe { core::ptr::read_volatile((b + off as usize) as *const u32) }
}

const ICR_HIGH: u32 = 0x310;

fn send_ipi_apic(apic_id: u32, vector: u8) {
    send_ipi_apic_mode(apic_id, vector, 0);
}

/// [`send_ipi_apic`] with the ICR's delivery mode bits (10:8): 0 fixed,
/// `0b100 << 8` NMI.
fn send_ipi_apic_mode(apic_id: u32, vector: u8, mode: u32) {
    if X2APIC.load(Ordering::Relaxed) {
        // One 64-bit ICR: the destination in bits 63:32, the delivery
        // mode, physical mode, assert; no delivery-status bit to wait on.
        wrmsr(
            X2APIC_MSR_BASE + ICR_LOW / 16,
            (u64::from(apic_id) << 32) | u64::from(mode) | u64::from(vector) | (1 << 14),
        );
        return;
    }
    if LAPIC.load(Ordering::SeqCst) == 0 {
        return;
    }
    while lapic_r(ICR_LOW) & (1 << 12) != 0 {
        core::hint::spin_loop();
    }
    // Destination in ICR high bits 31:24 (xAPIC).
    lapic_w(ICR_HIGH, apic_id << 24);
    // The delivery mode, physical mode, assert.
    lapic_w(ICR_LOW, mode | u32::from(vector) | (1 << 14));
    while lapic_r(ICR_LOW) & (1 << 12) != 0 {
        core::hint::spin_loop();
    }
}

fn send_ipi_others(vector: u8) {
    let self_id = crate::smp::cpu_id();
    for i in 0..crate::smp::MAX_CPUS {
        if i == self_id || !crate::smp::cpu_online(i) {
            continue;
        }
        let apic = crate::smp::cpu_hw_id(i) as u32;
        send_ipi_apic(apic, vector);
    }
}

/// An IPI (`apic`): one vector each, to one logical CPU (a reschedule
/// wakes it from `hlt`) or to every other.
pub(super) fn send_ipi(to: crate::irqchip::Target, ipi: crate::irqchip::Ipi) {
    use crate::irqchip::{Ipi, Target};
    let vector = match ipi {
        Ipi::Tlb => IPI_TLB_VECTOR,
        Ipi::Resched => IPI_RESCHED_VECTOR,
    };
    match to {
        Target::Cpu(cpu) => send_ipi_apic(crate::smp::cpu_hw_id(cpu) as u32, vector),
        Target::Others => send_ipi_others(vector),
    }
}

fn flush_tlb_local() {
    unsafe {
        core::arch::asm!(
            "mov {cr3}, cr3",
            "mov cr3, {cr3}",
            cr3 = out(reg) _,
            options(nostack, preserves_flags),
        );
    }
}

extern "x86-interrupt" fn ipi_tlb(frame: InterruptStackFrame) {
    flush_tlb_local();
    crate::smp::tlb_ipi_ack();
    lapic_w(EOI, 0);
    validate_interrupt_return(&frame);
}

/// The reschedule IPI: from the kernel here, from ring 3 through
/// `trap_ipi_resched` (`x86_user_trap`).
extern "x86-interrupt" fn ipi_resched(_frame: InterruptStackFrame) {
    resched_interrupt();
}

fn resched_interrupt() {
    lapic_w(EOI, 0);
    crate::task::schedule();
}

/// The timer: from the kernel here, from ring 3 through `trap_timer`
/// (`x86_user_trap`).
extern "x86-interrupt" fn timer(_frame: InterruptStackFrame) {
    timer_interrupt();
}

fn timer_interrupt() {
    TIMER_FIRED.store(true, Ordering::SeqCst);
    crate::time::note_tick();
    crate::rng::stir_tick();
    // The BSP stages UART input when the UART has no interrupt.
    if crate::smp::cpu_id() == 0 {
        crate::input::tick();
    }
    crate::task::timer_tick();
    rearm_period();
    lapic_w(EOI, 0);
    crate::task::schedule();
}
