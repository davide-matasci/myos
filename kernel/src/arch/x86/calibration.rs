//! Boot timer measurements. Test on the host with
//! rustc --edition 2024 --test kernel/src/arch/x86/calibration.rs

/// Require three measurements within 5% of one another. A VM
/// descheduled during a port access can report a very short or long
/// interval. A missing sample is zero and never votes.
pub(crate) fn pit_rate<const N: usize>(mut samples: [u64; N]) -> Option<u64> {
    samples.sort_unstable();
    samples.windows(3)
        .filter(|w| w[0] >= 50_000_000 && w[2] <= 20_000_000_000 && w[2] - w[0] <= w[0] / 20)
        .min_by_key(|w| w[2] - w[0])
        .map(|w| w[1])
}

/// Use the actual interval: a vCPU may resume well after the requested
/// end of the measurement. A one-shot that expired has lost counts.
pub(crate) fn lapic_rate(counts: u32, ns: u64) -> Option<u64> {
    if counts == 0 || counts == u32::MAX || ns == 0 {
        return None;
    }
    Some(u64::from(counts) * 1_000_000_000 / ns)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pit_ignores_early_and_late_samples() {
        let mhz = |values: [u64; 5]| pit_rate(values.map(|v| v * 1_000_000));
        assert_eq!(mhz([98, 2602, 2598, 2954, 2600]), Some(2_600_000_000));
        assert_eq!(mhz([0, 2600, 2600, 2600, 0]), Some(2_600_000_000));
        assert_eq!(mhz([0, 0, 0, 2600, 2600]), None);
        assert_eq!(mhz([98, 99, 2200, 2600, 2954]), None);
        let noisy = [98, 2600, 5000, 3800, 7100, 2602, 2603, 6300, 0, 0];
        assert_eq!(pit_rate(noisy.map(|v| v * 1_000_000)), Some(2_602_000_000));
        assert_eq!(mhz([1; 5]), None);
        assert_eq!(mhz([21000; 5]), None);
    }

    #[test]
    fn lapic_accounts_for_oversleep_and_stalled_counters() {
        assert_eq!(lapic_rate(20_000_000, 20_000_000), Some(1_000_000_000));
        assert_eq!(lapic_rate(34_000_000, 34_000_000), Some(1_000_000_000));
        assert_eq!(lapic_rate(0, 20_000_000), None);
        assert_eq!(lapic_rate(u32::MAX, 20_000_000), None);
        assert_eq!(lapic_rate(100, 0), None);
    }
}
