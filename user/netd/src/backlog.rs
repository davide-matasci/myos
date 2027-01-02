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
}
