//! Clock sources: the TSC (its rate from CPUID, else calibrated against
//! the PIT) and the CMOS RTC.


/// Nanoseconds since some point before boot (TSC, calibrated in [`init`]).
pub fn monotonic_ns() -> u64 {
    x86clock::now_ns()
}

/// Find the TSC rate: CPUID leaf 15H/16H when the CPU states it, else
/// calibrated against the PIT. Once, on the BSP, before anything sleeps.
pub fn init() {
    x86clock::init();
    let hz = x86clock::tsc_hz();
    if hz == 0 {
        crate::console::status_warn("tsc: uncalibrated, assuming 1 GHz");
        return;
    }
    crate::console::status_info(&alloc::format!(
        "tsc: {} MHz ({})",
        hz / 1_000_000,
        x86clock::source()
    ));
}

/// Calibrated clock rate for diagnostics (TSC Hz; 0 until calibrated).
pub fn clock_hz() -> u64 {
    x86clock::tsc_hz()
}

/// The counter user mode reads the time from (`rdtsc`: `CR4.TSD` is
/// clear): its value at nanosecond 0 and its rate, once calibrated.
pub fn user_counter() -> Option<(u64, u64)> {
    let hz = x86clock::tsc_hz();
    (hz != 0).then(|| (x86clock::tsc_base(), hz))
}

/// Unix seconds from the platform RTC.
pub fn rtc_unix_seconds() -> Option<i64> {
    cmos::unix_seconds()
}

mod x86clock {
    use core::sync::atomic::{AtomicU64, AtomicU8, Ordering};

    /// TSC ticks per second; 0 until calibrated (then `now_ns` falls back to a
    /// nominal 1 GHz; timeouts may be inaccurate without calibration).
    static TSC_HZ: AtomicU64 = AtomicU64::new(0);
    static TSC_BASE: AtomicU64 = AtomicU64::new(0);
    /// Where the rate came from, for the boot log.
    static SOURCE: AtomicU8 = AtomicU8::new(0);
    const SOURCES: [&str; 3] = ["nominal", "cpuid", "pit"];

    pub fn source() -> &'static str {
        SOURCES[SOURCE.load(Ordering::Relaxed) as usize]
    }

    /// The TSC rate the CPU states: CPUID leaf 15H gives the core crystal
    /// clock and the TSC/crystal ratio; when the crystal's rate is not
    /// filled in (Intel before Ice Lake), leaf 16H's processor base
    /// frequency is the TSC's nominal rate. AMD has neither leaf.
    fn cpuid_tsc_hz() -> Option<u64> {
        let (max_leaf, ..) = super::super::cpu::cpuid(0, 0);
        if max_leaf < 0x15 {
            return None;
        }
        let (den, num, crystal_hz, _) = super::super::cpu::cpuid(0x15, 0);
        if den == 0 || num == 0 {
            return None;
        }
        if crystal_hz != 0 {
            return Some(u64::from(crystal_hz) * u64::from(num) / u64::from(den));
        }
        if max_leaf < 0x16 {
            return None;
        }
        let (base_mhz, ..) = super::super::cpu::cpuid(0x16, 0);
        (base_mhz != 0).then(|| u64::from(base_mhz) * 1_000_000)
    }

    #[inline]
    fn rdtsc() -> u64 {
        let lo: u32;
        let hi: u32;
        unsafe {
            core::arch::asm!("lfence", "rdtsc", out("eax") lo, out("edx") hi,
                options(nomem, nostack, preserves_flags));
        }
        ((hi as u64) << 32) | lo as u64
    }

    #[inline]
    fn outb(port: u16, v: u8) {
        unsafe {
            core::arch::asm!("out dx, al", in("dx") port, in("al") v,
                options(nomem, nostack, preserves_flags));
        }
    }

    #[inline]
    fn inb(port: u16) -> u8 {
        let v: u8;
        unsafe {
            core::arch::asm!("in al, dx", in("dx") port, out("al") v,
                options(nomem, nostack, preserves_flags));
        }
        v
    }

    pub fn now_ns() -> u64 {
        let hz = TSC_HZ.load(Ordering::Relaxed);
        let t = rdtsc().wrapping_sub(TSC_BASE.load(Ordering::Relaxed));
        if hz == 0 {
            return t; // ~1 ns per tick on QEMU's nominal 1 GHz TSC
        }
        crate::time::counter_to_ns(t, hz)
    }

    /// The CPU's stated rate, else a measurement against PIT channel 2
    /// (1.193182 MHz) over 10 ms, mode 0 one-shot: OUT goes high when the
    /// count reaches zero. A PC without a PIT keeps the nominal scale.
    pub fn init() {
        if let Some(hz) = cpuid_tsc_hz() {
            TSC_HZ.store(hz, Ordering::Relaxed);
            SOURCE.store(1, Ordering::Relaxed);
            TSC_BASE.store(rdtsc(), Ordering::Relaxed);
            return;
        }
        let port61 = inb(0x61);
        // A busy host can delay several consecutive edges. Stop as soon
        // as three vetted samples agree, but bound even a missing PIT.
        let mut samples = [0; 32];
        let mut rate = None;
        for i in 0..samples.len() {
            samples[i] = pit_sample(port61);
            if samples[i] != 0 {
                rate = super::super::calibration::pit_rate(samples);
                if rate.is_some() {
                    break;
                }
            }
        }
        outb(0x61, port61);
        if let Some(hz) = rate {
            TSC_HZ.store(hz, Ordering::Relaxed);
            SOURCE.store(2, Ordering::Relaxed);
        } else {
            crate::console::status_warn(&alloc::format!("pit: no consistent TSC rate (Hz): {samples:?}"));
        }
        TSC_BASE.store(rdtsc(), Ordering::Relaxed);
    }

    /// Bracket the final count write and gate opening together: some
    /// virtual PITs start counting at the write, others at the gate.
    fn pit_sample(port61: u8) -> u64 {
        const PIT_HZ: u64 = 1_193_182;
        const COUNT: u16 = (PIT_HZ / 100) as u16;
        outb(0x61, port61 & !0x03);
        outb(0x43, 0xB0);
        outb(0x42, COUNT as u8);
        let start = rdtsc();
        outb(0x42, (COUNT >> 8) as u8);
        outb(0x61, (port61 & !0x02) | 0x01);
        let armed = rdtsc();
        let mut last_low = armed;
        if inb(0x61) & 0x20 != 0 {
            return 0;
        }
        // Timestamp *before* each low read: a VM can pause during the
        // read itself or between that read and the first high one.
        for _ in 0..1_000_000 {
            let before = rdtsc();
            if inb(0x61) & 0x20 != 0 {
                let ticks = super::super::calibration::pit_ticks(start, armed, last_low, rdtsc());
                return ticks.saturating_mul(PIT_HZ) / u64::from(COUNT);
            }
            last_low = before;
            // Beyond 200M ticks the sample would exceed 20 GHz.
            if before.wrapping_sub(start) > 200_000_000 {
                break;
            }
            core::hint::spin_loop();
        }
        0
    }

    pub fn tsc_base() -> u64 {
        TSC_BASE.load(Ordering::Relaxed)
    }

    pub fn tsc_hz() -> u64 {
        TSC_HZ.load(Ordering::Relaxed)
    }
}

/// Days from civil (y, m, d) to Unix epoch day (Howard Hinnant).
fn days_from_civil(mut y: i64, m: u32, d: u32) -> i64 {
    y -= if m <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as u64;
    let mp = if m > 2 { m - 3 } else { m + 9 };
    let doy = (153 * mp + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy as u64;
    era * 146097 + doe as i64 - 719468
}

fn ymd_hms_to_unix(y: i64, mo: u32, d: u32, h: u32, mi: u32, s: u32) -> i64 {
    let days = days_from_civil(y, mo, d);
    days * 86400 + (h as i64) * 3600 + (mi as i64) * 60 + s as i64
}

mod cmos {
    use super::ymd_hms_to_unix;

    const CMOS_ADDR: u16 = 0x70;
    const CMOS_DATA: u16 = 0x71;

    #[inline]
    fn outb(port: u16, value: u8) {
        unsafe {
            core::arch::asm!(
                "out dx, al",
                in("dx") port,
                in("al") value,
                options(nomem, nostack, preserves_flags)
            );
        }
    }

    #[inline]
    fn inb(port: u16) -> u8 {
        let value: u8;
        unsafe {
            core::arch::asm!(
                "in al, dx",
                in("dx") port,
                out("al") value,
                options(nomem, nostack, preserves_flags)
            );
        }
        value
    }

    fn cmos_read(reg: u8) -> u8 {
        // NMI disable bit = 0x80; keep clear for QEMU.
        outb(CMOS_ADDR, reg);
        inb(CMOS_DATA)
    }

    fn bcd_to_bin(v: u8) -> u8 {
        (v & 0x0f) + ((v >> 4) * 10)
    }

    /// Held across a read of the clock: CMOS is an index port and a data
    /// port, and two CPUs reading at once read each other's registers.
    static CMOS: spin::Mutex<()> = spin::Mutex::new(());

    pub fn unix_seconds() -> Option<i64> {
        let flags = crate::arch::irq_save();
        crate::arch::irq_off();
        let held = CMOS.lock();
        let t = read_clock();
        drop(held);
        crate::arch::irq_restore(flags);
        t
    }

    /// The time registers (seconds, minutes, hours, day, month, year,
    /// century) and status B, one read each.
    fn read_regs() -> [u8; 8] {
        [
            cmos_read(0x00),
            cmos_read(0x02),
            cmos_read(0x04),
            cmos_read(0x07),
            cmos_read(0x08),
            cmos_read(0x09),
            cmos_read(0x32),
            cmos_read(0x0b),
        ]
    }

    fn read_clock() -> Option<i64> {
        // UIP wait: keep this tiny. Under QEMU TCG each `in`/`out` is
        // expensive; the old 10_000-iteration spin dominated every
        // gettimeofday when UIP looked set (or when callers hammered us).
        // A few polls is enough — if UIP is still set we read anyway.
        for _ in 0..32 {
            if cmos_read(0x0a) & 0x80 == 0 {
                break;
            }
        }
        // The registers are read one at a time, and the clock may tick
        // between two of them (QEMU computes each from the host's time as
        // it is read): a seconds field of the new second with the minutes
        // of the old one is a minute off, and such a torn read moved the
        // wall clock by a second (issue #435). Two reads in a row have to
        // agree.
        let mut regs = read_regs();
        for _ in 0..4 {
            let again = read_regs();
            if again == regs {
                break;
            }
            regs = again;
        }
        let [s, mi, h, d, mo, y, century, status_b] = regs;

        let (sec, min, hour, day, month, year, cent) = if status_b & 0x04 != 0 {
            // Binary mode
            (s, mi, h, d, mo, y, century)
        } else {
            (
                bcd_to_bin(s),
                bcd_to_bin(mi),
                bcd_to_bin(h),
                bcd_to_bin(d),
                bcd_to_bin(mo),
                bcd_to_bin(y),
                bcd_to_bin(century),
            )
        };

        if month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || min > 59 || sec > 60 {
            return None;
        }
        let full_year = if cent != 0 {
            (cent as i64) * 100 + year as i64
        } else {
            // QEMU usually sets century; fall back to 2000+.
            2000 + year as i64
        };
        // Not a date (an RTC never set, or a read torn past the retries).
        if !(1970..2200).contains(&full_year) {
            return None;
        }
        Some(ymd_hms_to_unix(
            full_year,
            month as u32,
            day as u32,
            hour as u32,
            min as u32,
            sec as u32,
        ))
    }
}
