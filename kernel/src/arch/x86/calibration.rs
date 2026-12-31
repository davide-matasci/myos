//! Boot timer measurements. Test on the host with
//! rustc --edition 2024 --test kernel/src/arch/x86/calibration.rs

/// The actual interval lies between the inner and outer timestamps.
/// Reject a combined uncertainty above 2% even when several delayed
/// samples agree. Zero is a missing vote in `pit_rate`.
pub(crate) fn pit_ticks(start: u64, armed: u64, last_low: u64, end: u64) -> u64 {
    let ticks = end.wrapping_sub(start);
    let inner = last_low.wrapping_sub(armed);
    if ticks.wrapping_sub(inner) > ticks / 50 {
        return 0;
    }
    ticks
}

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
    fn pit_rejects_delays_at_either_edge_before_voting() {
        // A 2.1 GHz TSC over 10 ms. Three similarly late observations
        // would otherwise outvote the two good samples at the start.
        let sample = |end| pit_ticks(0, 1_000, 20_999_000, end) * 100;
        let mut votes = [21_000_000, 21_010_000, 25_070_000, 25_160_000, 25_370_000].map(sample);
        assert_eq!(pit_rate(votes), None);
        votes[2] = sample(21_000_000);
        assert_eq!(pit_rate(votes), Some(2_100_000_000));
        assert_eq!(pit_ticks(0, 4_000_000, 24_999_000, 25_000_000), 0);
        assert_eq!(pit_ticks(0, 100, 9_900, 10_000), 10_000);
        assert_eq!(pit_ticks(0, 100, 9_899, 10_000), 0);
    }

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
