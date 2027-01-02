//! Admission to netd's shared queue of incomplete and waiting connections.

pub const SYN_BACKLOG: usize = 64;
const RESERVE: usize = 8;

/// Leave the last few places to quiet ports. Count by local port so that
/// IPv4, IPv6 and SO_REUSEPORT listeners share the same allowance.
pub fn admits(ports: impl ExactSizeIterator<Item = u16>, port: u16) -> bool {
    let used = ports.len();
    used < SYN_BACKLOG - RESERVE
        || (used < SYN_BACKLOG && ports.filter(|&p| p == port).nth(1).is_none())
}

/// Give ordinary bursts (including clients behind one NAT) the first
/// quarter of the queue without a source limit. After that, count only
/// unfinished handshakes, across all listeners on the destination port.
pub fn admits_source<A: Eq>(
    used: usize,
    port: u16,
    source: A,
    pending: impl Iterator<Item = (u16, A)>,
) -> bool {
    used < SYN_BACKLOG / 4
        || pending
            .filter(|(p, a)| *p == port && *a == source)
            .nth(1)
            .is_none()
}

/// Sample once per pass so that removing the first stale entry doesn't
/// give the rest of the same batch a longer lifetime.
pub fn timeout_secs(used: usize) -> u64 {
    if used >= SYN_BACKLOG / 2 { 4 } else { 15 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_web_ports_leave_room_for_ssh() {
        let mut ports = Vec::new();
        for port in [80, 443].into_iter().cycle().take(SYN_BACKLOG * 2) {
            if admits(ports.iter().copied(), port) {
                ports.push(port);
            }
        }
        assert_eq!(ports.len(), SYN_BACKLOG - RESERVE);
        for _ in 0..2 {
            assert!(admits(ports.iter().copied(), 2222));
            ports.push(2222);
        }
        assert!(!admits(ports.iter().copied(), 2222));
        ports.pop();
        assert!(admits(ports.iter().copied(), 2222));
    }

    #[test]
    fn distinct_ports_cannot_exceed_the_global_bound() {
        let ports = (1..=SYN_BACKLOG as u16).collect::<Vec<_>>();
        assert!(admits(ports[..SYN_BACKLOG - 1].iter().copied(), 443));
        assert!(!admits(ports.iter().copied(), 443));
    }

    #[test]
    fn source_limit_preserves_other_clients_and_ports() {
        let mut pending = Vec::new();
        for source in 0..7 {
            for port in [80, 443] {
                for _ in 0..32 {
                    let entries = pending.iter().copied();
                    if admits(entries.clone().map(|(p, _)| p), port)
                        && admits_source(pending.len(), port, source, entries)
                    {
                        pending.push((port, source));
                    }
                }
            }
        }
        for (port, source) in [(443, 7), (2222, 0)] {
            let entries = pending.iter().copied();
            assert!(admits(entries.clone().map(|(p, _)| p), port));
            assert!(admits_source(pending.len(), port, source, entries));
        }
    }

    #[test]
    fn source_limit_only_counts_pending_pairs_under_pressure() {
        let peer = [1u8; 16];
        let pending = [(443, peer), (80, peer), (443, [2; 16]), (443, peer)];
        assert!(admits_source(15, 443, peer, pending.into_iter()));
        assert!(!admits_source(16, 443, peer, pending.into_iter()));
        assert!(admits_source(16, 443, peer, pending[..3].iter().copied()));
    }

    #[test]
    fn timeout_tracks_queue_pressure() {
        assert_eq!(timeout_secs(31), 15);
        assert_eq!(timeout_secs(32), 4);
        assert_eq!(timeout_secs(SYN_BACKLOG), 4);
        assert_eq!(timeout_secs(0), 15);
    }
}
