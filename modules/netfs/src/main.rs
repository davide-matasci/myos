//! Plan 9 `/net` plus `/dev/netd` channel to userspace netd.
//!
//! Lookup always fails; bytes go through the ABI v7 `read`/`write` hooks.
//! Syscalls run with interrupts off — never busy-spin, never sleep.
//! `/net/unix` (local connections) is served here alone, see [`unix`].
//! `/net/ndb` shows netd's DHCP lease (address, gateway, DNS servers),
//! `/net/ifaddrs` its interfaces (`lo`, `net0`: address, netmask, flags).
//!
//! A udp conversation's datagrams carry a header (remote address, local
//! address, remote port, local port: [`UDP_HDR`]) between here and netd.
//! `data` leaves it out: a read gives the bare datagram, a write sends one
//! to the connected peer. `hdata`, the same datagrams, has it: a read gives
//! the sender, a write names the destination (the socket library's
//! sendto/recvfrom, through an fd of its own, so the socket's fd an exec'd
//! program inherits only ever has bare datagrams). An error netd reports
//! for the conversation (`refused`) fails its next write and leaves its
//! reads nothing (the kernel makes a failed read an empty one), makes
//! `poll` report POLLERR, and is what a read of its `ctl` returns (once).
//! A tcp conversation's `peek` reads what `data` would, leaving it there
//! (`recv` with `MSG_PEEK`), and its `ctl` says `reuseport` when the socket
//! has that option (`Conv::reuseport`).
//!
//! Module calls take no kernel lock: netd's replies (`/dev/netd` writes) land
//! on one CPU while a reader drains `data` on another, so every entry point
//! holds the lock on [`STATE`]. Without it a reply appended during a read
//! was lost (curl: "end of response with N bytes missing").

#![no_std]
#![no_main]
#![deny(unsafe_op_in_unsafe_fn)]

extern crate alloc;

use alloc::vec::Vec;

mod unix;

use core::alloc::{GlobalAlloc, Layout};

use myos_abi::{
    status_ok, ABI_VERSION, ApiCell, KernelApi, Lock, LockGuard, ModuleChrOps, ModuleVfsOps,
    VfsStatInfo, MYOS_POLLERR, MYOS_POLLHUP, MYOS_POLLIN, MYOS_POLLOUT, MYOS_WAIT_ANY,
};

const S_IFDIR: u32 = 0o040000;
const S_IFREG: u32 = 0o100000;
const S_IFCHR: u32 = 0o020000;

const PROTO_TCP: u8 = 1;
const PROTO_UDP: u8 = 2;
const PROTO_ICMP: u8 = 3;
const PROTO_UNIX: u8 = 4;

const REQ_CLONE: u8 = 1;
const REQ_CTL: u8 = 2;
const REQ_SEND: u8 = 3;
const REQ_CLOSE: u8 = 4;
/// Bytes the reader drained from a conv's `data` (u16 payload): netd may send
/// that much more. netd never sends more than `DATA_CAP` unacknowledged bytes,
/// so `append_data` never has to drop any.
const REQ_CREDIT: u8 = 5;

const REP_CLONE_OK: u8 = 1;
const REP_DATA: u8 = 2;
const REP_STATUS: u8 = 3;
const REP_ERR: u8 = 4;
/// Bytes of a TCP conv's sends that netd moved into its socket (u16
/// payload): the writers may queue that many more (`Conv::tx_room`).
const REP_TXCREDIT: u8 = 5;
/// netd's DHCP lease as `/net/ndb` text (empty: none); conv is unused.
const REP_NDB: u8 = 6;
/// An error for a udp conv's next read or write (`refused`): see the
/// module notes.
const REP_SOERR: u8 = 7;
/// netd's interfaces as `/net/ifaddrs` text; conv is unused.
const REP_IFADDRS: u8 = 8;
/// A udp conv's new peer (its address as in [`UDP_HDR`], its port
/// big-endian): its queued datagrams from anyone else go.
const REP_PEER: u8 = 9;
/// netd's conversation table as `/net/convs` text (docs/net.md).
const REP_CONVS: u8 = 10;
/// In a `REP_CONVS` status (the piece's offset): the table's last piece.
const CONVS_LAST: i32 = 1 << 30;
/// In a `REP_STATUS` status: an accepted connection nobody took is gone,
/// and netd keeps its index until the REQ_CLOSE.
const ORPHANED: i32 = 1;

/// The header of a udp conv's datagrams to and from netd: remote address,
/// local address (16 bytes each, an IPv4 one as `::ffff:a.b.c.d`), remote
/// port, local port (Plan 9's udp "headers" without its interface address).
const UDP_HDR: usize = 36;

const REQ_HDR: usize = 6;
const REP_HDR: usize = 9;
/// Most a request to netd takes; netd reads `/dev/netd` with a buffer this
/// size and gets one whole request per read (`RingBuf::pop`). TLS
/// ClientHello / cert fragments need more than the old 512-byte slots
/// (HTTPS handshake timed out in CI).
const MSG_CAP: usize = 2048;
const RING: usize = 128; /* SSH writev/kex burst; was 32 — riscv EIO */
/// How long a request waits for room in the ring before it is refused as
/// if netd were gone: netd drains the ring as it runs, in milliseconds,
/// and a burst of sends (a bulk write, a download's credits) fills it
/// faster than that on a loaded guest. A clone, a ctl command or a send
/// that found it full failed outright, and `socket()` with it (issue
/// #574: EIO on a listener's second `socket()`, two conversations into
/// the smoke); now they wait for netd's next read (`with_ring_room`).
const RING_WAIT_NS: u64 = 5_000_000_000;
const MAX_CONV: usize = 256; /* netd's, see its MAX_CONV */
/// The indices below this are given out here, one per `clone`
/// (`alloc_conv`); the others by netd, to the connections it accepts (its
/// CLONE_CONVS): with one owner to each, a `clone` and an accept at the
/// same time never get the same index (issue #887).
const CLONE_CONVS: usize = 128;
/// Per-conversation RX staging. Cert chains exceed 512; drop = TLS timeout.
const DATA_CAP: usize = 32768;
/// TCP bytes a conv's writers may have queued in netd at once: a write
/// takes what fits and a full conv refuses it (the writer waits for POLLOUT).
const TX_CAP: u16 = 32768;
/// A status line: two IPv6 endpoints fit (a udp conv's `#<n> ok` answer).
const STATUS_CAP: usize = 128;
/// `/net/ndb`: the address lines and a few `dns=` lines.
const NDB_CAP: usize = 512;
/// `/net/ifaddrs`: a line per address of each interface.
const IFADDRS_CAP: usize = 1024;
/// `/net/convs`: netd's table, a line per index in use and per handshake
/// in progress (256 + 64 lines of up to 130 bytes, more with IPv6
/// addresses: what does not fit is cut, never a `clone`'s index, which
/// `alloc_conv` looks for).
const CONVS_CAP: usize = 49152;

#[derive(Clone, Copy)]
struct Msg {
    len: u16,
    buf: [u8; MSG_CAP],
}

impl Msg {
    const EMPTY: Self = Self {
        len: 0,
        buf: [0; MSG_CAP],
    };
}

struct RingBuf {
    slots: [Msg; RING],
    head: u16,
    tail: u16,
    count: u16,
    /// Requests in and out so far: the change count `/dev/net/data`'s
    /// `poll` reports.
    ops: u64,
    /// A request queued since netd's pollers were last woken: the hook that
    /// queued it wakes them once it has let go of the lock (`take_wake`).
    wake: bool,
}

impl RingBuf {
    const EMPTY: Self = Self {
        slots: [Msg::EMPTY; RING],
        head: 0,
        tail: 0,
        count: 0,
        ops: 0,
        wake: false,
    };

    fn full(&self) -> bool {
        self.count as usize >= RING
    }

    fn push(&mut self, src: &[u8]) -> bool {
        if self.full() || src.is_empty() || src.len() > MSG_CAP {
            return false;
        }
        let i = self.head as usize % RING;
        self.slots[i].len = src.len() as u16;
        self.slots[i].buf[..src.len()].copy_from_slice(src);
        self.head = self.head.wrapping_add(1);
        self.count += 1;
        self.ops = self.ops.wrapping_add(1);
        self.wake = true;
        true
    }

    /// Whether a request was queued since the last call: netd, polling
    /// `/dev/netd/data`, is owed a wake. A reader's credit used to wait
    /// for whatever woke the pollers next, a second at most: a download
    /// whose reader kept up with it paused for that long each time the
    /// buffers filled.
    fn take_wake(&mut self) -> bool {
        core::mem::replace(&mut self.wake, false)
    }

    /// The oldest request into `dst`: whole, or not at all (`None` when
    /// `dst` is too small: a cut request is lost, netd drops it).
    fn pop(&mut self, dst: &mut [u8]) -> Option<usize> {
        if self.count == 0 {
            return Some(0);
        }
        let i = self.tail as usize % RING;
        let n = self.slots[i].len as usize;
        if n > dst.len() {
            return None;
        }
        dst[..n].copy_from_slice(&self.slots[i].buf[..n]);
        self.slots[i].len = 0;
        self.tail = self.tail.wrapping_add(1);
        self.count -= 1;
        self.ops = self.ops.wrapping_add(1);
        Some(n)
    }
}

struct Conv {
    used: bool,
    /// Client enqueued REQ_CLOSE; keep `used` until netd's hangup ack so the
    /// slot is not reused while a stale hangup reply can still land (that made
    /// the next outbound connect see status "hangup" → curl:7 / ECONNREFUSED,
    /// especially on slower UEFI TCG after a long https drain).
    closing: bool,
    /// A client clone only: after its CLONE_OK, ignore one in-flight
    /// hangup/error that still belongs to the previous occupant of this
    /// index. Cleared on first data or non-hangup status so real peer close
    /// still lands. Never for a conversation netd accepted: netd hands an
    /// index out only once its previous holder's REQ_CLOSE was answered, and
    /// its replies arrive in order, so a hangup after that CLONE_OK is this
    /// occupant's (a peer gone during the handshake: the process that
    /// accepts it must read the hangup, not wait for data until its timeout).
    suppress_stale_hangup: bool,
    /// A client clone netd has not answered yet (its CLONE_OK): whatever
    /// netd says about the index before that answer is about the previous
    /// occupant, whose connection netd may still be closing after it acked
    /// the REQ_CLOSE that freed the slot here (its peer's FIN then makes it
    /// report a hangup). Taken as the new conversation's, that hangup
    /// refused its connect (issue #473).
    cloning: bool,
    /// The holder closed it while the request ring to netd was full: its
    /// REQ_CLOSE goes out as soon as netd has taken a request (`chr_read`).
    /// Dropped, netd held the index on (`/net/convs` showed it `held`,
    /// never `released`) and the slot waited here for a reclaim.
    close_pending: bool,
    /// An fd is open on its `data` (`net_open`), until the last of them
    /// closes (`net_release`): the slot is not another conversation's
    /// before that. Given out again earlier, an fd left on the old one was
    /// on the new one, and its close could end that.
    opened: bool,
    /// Hung up through `ctl` with an fd still open: netd ended the
    /// conversation and keeps the index, as when the peer hangs up, for
    /// the REQ_CLOSE of the last close.
    hung: bool,
    proto: u8,
    /// The unread bytes: `data_len` of them from `data_off` on (a read
    /// moves the start instead of the rest of the buffer; an append that
    /// would run past the end moves what is left to the front first).
    data_off: u16,
    data_len: u16,
    /// `DATA_CAP` bytes once the first append grows it: 256 slots' worth
    /// in the module's static would not fit the 4 MiB a module may be.
    data: Vec<u8>,
    /// Drained bytes not yet returned to netd as REQ_CREDIT.
    credit: u16,
    status_len: u16,
    status: [u8; STATUS_CAP],
    /// Listener: the accept seq named by the socket library's last
    /// `taken <seq>` ([`NO_SEQ`] before any); a newer "accepted ... <seq>"
    /// status is a connection to accept (`poll`).
    taken: u32,
    /// TCP: `SO_REUSEPORT`, set by `reuseport` and `noreuseport` on `ctl`
    /// ([`set_reuseport`]) and nothing else, and read there. Kept here, for
    /// whoever has the socket (dup, fork, exec, an fd sent over a unix
    /// socket), and gone with it: a library that keeps it by the
    /// conversation's number gives it to the next socket on that number.
    /// The libraries put it in the `announce` netd gets.
    reuseport: bool,
    /// TCP: bytes the writers may still queue in netd (up to [`TX_CAP`]);
    /// REP_TXCREDIT gives back what netd moved into its socket.
    tx_room: u16,
    /// The uid of the user whose process opened `clone` (an accepted
    /// connection: the listener's), the only one whose processes may open
    /// its files; [`NO_OWNER`] until a connection netd offers is accepted
    /// (`accept_offer`).
    owner: u32,
    /// udp: the error netd reported, for the next read or write (empty:
    /// none).
    soerr: &'static [u8],
    /// `State::table_gen` when the slot was taken: a slot two generations
    /// of netd's table have not listed is one netd has freed (`alloc_conv`).
    table: u32,
}

/// [`Conv::owner`] of a conversation nobody may open yet.
const NO_OWNER: u32 = u32::MAX;

/// The uid of the user the calling process runs for.
fn uid() -> u32 {
    API.get().current_uid()
}

/// [`Conv::taken`] before the first `taken`.
const NO_SEQ: u32 = u32::MAX;

impl Conv {
    const EMPTY: Self = Self {
        used: false,
        closing: false,
        suppress_stale_hangup: false,
        cloning: false,
        close_pending: false,
        opened: false,
        hung: false,
        proto: 0,
        data_off: 0,
        data_len: 0,
        data: Vec::new(),
        credit: 0,
        status_len: 0,
        status: [0; STATUS_CAP],
        taken: NO_SEQ,
        reuseport: false,
        tx_room: TX_CAP,
        owner: NO_OWNER,
        soerr: b"",
        table: 0,
    };
}

struct State {
    req: RingBuf,
    convs: [Conv; MAX_CONV],
    /// Per conversation, how many times it changed (netd's replies, a read,
    /// a write, a hangup): the change count its `data`'s `poll` reports,
    /// what an edge-triggered wait set member is reported against. Beside
    /// the slot, so that its reuse does not reset it.
    changes: [u64; MAX_CONV],
    ndb_len: u16,
    ndb: [u8; NDB_CAP],
    ifaddrs_len: u16,
    ifaddrs: [u8; IFADDRS_CAP],
    table_len: u16,
    table: [u8; CONVS_CAP],
    /// How many tables netd sent whole (`REP_CONVS`'s last piece), and
    /// whether the current one is whole yet.
    table_gen: u32,
    table_complete: bool,
    /// The slots `alloc_conv` took back from conversations netd no longer
    /// listed (`/net/slots`).
    reclaimed: u32,
}

/// The request ring, the tcp, udp and icmp conversations and the lease.
static STATE: Lock<State> = Lock::new(State {
    req: RingBuf::EMPTY,
    convs: [Conv::EMPTY; MAX_CONV],
    changes: [0; MAX_CONV],
    ndb_len: 0,
    ndb: [0; NDB_CAP],
    ifaddrs_len: 0,
    ifaddrs: [0; IFADDRS_CAP],
    table_len: 0,
    table: [0; CONVS_CAP],
    table_gen: 0,
    table_complete: false,
    reclaimed: 0,
});

static API: ApiCell = ApiCell::new();

/// The kernel heap, through the ABI: the unix conversations and their
/// buffers grow as they are used (`unix`).
struct KernelHeap;

unsafe impl GlobalAlloc for KernelHeap {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        API.get().alloc(layout.size(), layout.align())
    }
    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { (API.get().dealloc)(ptr, layout.size(), layout.align()) }
    }
}

#[global_allocator]
static HEAP: KernelHeap = KernelHeap;

/// The kernel's calls (set at init).
fn api() -> &'static KernelApi {
    API.get()
}

/// Wake the kernel's pollers: readiness changed without a write or close
/// (a unix reader made room for its peer, a read or a poll queued a request
/// for netd).
fn wake_any() {
    if let Some(api) = API.try_get() {
        api.wake_any();
    }
}

/// Run `f` with the state locked once the request ring has room for a
/// request, or after [`RING_WAIT_NS`] without (`f` then finds it full and
/// fails as netd gone). netd's reads drain the ring and wake the waiters
/// (`chr_read`). Not with the lock held: netd takes it to read. Returns
/// `f`'s result and whether netd is owed a wake (`RingBuf::take_wake`), or
/// `None` when a signal ended the wait.
///
/// A signal is looked at only when the call is about to wait, and `f` does
/// not run after one: a call marked interrupted has its result replaced by
/// EINTR or a restart (`signal::on_syscall_exit`), so a send queued after
/// the mark was reported failed and the sender sent it again (dropbear: a
/// duplicated packet, the client's "Integrity error (bad packet size)").
fn with_ring_room<R>(mut f: impl FnMut(&mut State) -> R) -> Option<(R, bool)> {
    let api = api();
    let deadline = api.monotonic_ns() + RING_WAIT_NS;
    loop {
        let seq = api.wait_seq();
        let timed_out = api.monotonic_ns() >= deadline;
        {
            let st = &mut *lock();
            if !st.req.full() || timed_out {
                let r = f(st);
                return Some((r, st.req.take_wake()));
            }
        }
        if api.signal_interrupt_wait() {
            return None;
        }
        api.block_until(MYOS_WAIT_ANY, seq, deadline);
    }
}

/// Take [`STATE`] for the rest of an entry point. The unix conversations
/// have their own lock, taken inside this one, never the other way round.
fn lock() -> LockGuard<'static, State> {
    STATE.lock()
}

fn proto_name(p: u8) -> Option<&'static str> {
    match p {
        PROTO_TCP => Some("tcp"),
        PROTO_UDP => Some("udp"),
        PROTO_ICMP => Some("icmp"),
        PROTO_UNIX => Some("unix"),
        _ => None,
    }
}

fn parse_proto(s: &str) -> Option<u8> {
    match s {
        "tcp" => Some(PROTO_TCP),
        "udp" => Some(PROTO_UDP),
        "icmp" => Some(PROTO_ICMP),
        "unix" => Some(PROTO_UNIX),
        _ => None,
    }
}

/// A conversation's number in a path or a status. Not with a leading zero:
/// `05` would be a second name of 5's files, whose last close is not 5's.
fn parse_u16(s: &str) -> Option<u16> {
    if s.is_empty() || s.len() > 5 || (s.len() > 1 && s.starts_with('0')) {
        return None;
    }
    let mut n = 0u32;
    for b in s.bytes() {
        if !b.is_ascii_digit() {
            return None;
        }
        n = n.checked_mul(10)?.checked_add((b - b'0') as u32)?;
    }
    if n > 65535 { None } else { Some(n as u16) }
}

#[derive(Clone, Copy)]
enum Node {
    Root,
    /// `/net/ndb`: the network configuration, Plan 9 style.
    Ndb,
    /// `/net/ifaddrs`: the interfaces.
    Ifaddrs,
    /// `/net/convs`: netd's conversation table.
    Convs,
    /// `/net/slots`: this module's own table of the conversation slots.
    Slots,
    Proto(u8),
    Clone(u8),
    /// `/net/tcp/N.SEQ`: the connection listener N was offered as SEQ, to
    /// accept (`accept_offer`).
    Offer(u16, u32),
    ConvDir(u8, u16),
    Ctl(u8, u16),
    Data(u8, u16),
    Status(u8, u16),
    /// `/net/unix/N/listen`: connections waiting to be accepted.
    Listen(u8, u16),
    /// `/net/unix/N/rights`: the fds that came with the last read of
    /// `data` (`SCM_RIGHTS`).
    Rights(u8, u16),
    /// `/net/unix/N/from`: the pid of the writer of the last read of
    /// `data` (`SCM_CREDENTIALS`).
    From(u8, u16),
    /// `/net/unix/N/peer`: the uid that owns the peer endpoint.
    Peer(u8, u16),
    /// `/net/udp/N/hdata`: `data` with the datagrams' headers.
    Hdata(u16),
    /// `/net/tcp/N/peek`: what a read of `data` would give, left there.
    Peek(u8, u16),
}

impl Node {
    fn proto(self) -> Option<u8> {
        match self {
            Node::Root | Node::Ndb | Node::Ifaddrs | Node::Convs | Node::Slots => None,
            Node::Proto(p) | Node::Clone(p) => Some(p),
            Node::ConvDir(p, _)
            | Node::Ctl(p, _)
            | Node::Data(p, _)
            | Node::Status(p, _)
            | Node::Listen(p, _)
            | Node::Rights(p, _)
            | Node::From(p, _)
            | Node::Peer(p, _)
            | Node::Peek(p, _) => Some(p),
            Node::Hdata(_) => Some(PROTO_UDP),
            Node::Offer(_, _) => Some(PROTO_TCP),
        }
    }
}

fn parse_path(path: &str) -> Option<Node> {
    if path.is_empty() || path == "." || path == ".." {
        return Some(Node::Root);
    }
    if path == "ndb" {
        return Some(Node::Ndb);
    }
    if path == "ifaddrs" {
        return Some(Node::Ifaddrs);
    }
    if path == "convs" {
        return Some(Node::Convs);
    }
    if path == "slots" {
        return Some(Node::Slots);
    }
    let mut it = path.split('/');
    let a = it.next()?;
    let proto = parse_proto(a)?;
    match it.next() {
        None => Some(Node::Proto(proto)),
        Some("clone") => {
            if it.next().is_some() {
                None
            } else {
                Some(Node::Clone(proto))
            }
        }
        Some(id) => {
            if let Some((conv, seq)) = id.split_once('.').filter(|_| proto == PROTO_TCP) {
                let offer = Node::Offer(parse_u16(conv)?, parse_u32(seq.as_bytes())?);
                return it.next().is_none().then_some(offer);
            }
            let conv = parse_u16(id)?;
            match it.next() {
                None => Some(Node::ConvDir(proto, conv)),
                Some("ctl") if it.next().is_none() => Some(Node::Ctl(proto, conv)),
                Some("data") if it.next().is_none() => Some(Node::Data(proto, conv)),
                Some("hdata") if it.next().is_none() && proto == PROTO_UDP => {
                    Some(Node::Hdata(conv))
                }
                Some("status") if it.next().is_none() => Some(Node::Status(proto, conv)),
                Some("peek") if it.next().is_none() && proto == PROTO_TCP => {
                    Some(Node::Peek(proto, conv))
                }
                Some("listen") if it.next().is_none() && proto == PROTO_UNIX => {
                    Some(Node::Listen(proto, conv))
                }
                Some("rights") if it.next().is_none() && proto == PROTO_UNIX => {
                    Some(Node::Rights(proto, conv))
                }
                Some("from") if it.next().is_none() && proto == PROTO_UNIX => {
                    Some(Node::From(proto, conv))
                }
                Some("peer") if it.next().is_none() && proto == PROTO_UNIX => {
                    Some(Node::Peer(proto, conv))
                }
                _ => None,
            }
        }
    }
}

fn put_bytes(dst: &mut [u8], n: &mut usize, s: &[u8]) -> bool {
    let need = s.len() + 1;
    if *n + need > dst.len() {
        return false;
    }
    dst[*n..*n + s.len()].copy_from_slice(s);
    *n += s.len();
    dst[*n] = b'\n';
    *n += 1;
    true
}

fn put_dec(dst: &mut [u8], n: &mut usize, v: u16) -> bool {
    let mut tmp = [0u8; 6];
    let mut x = v;
    let mut i = tmp.len();
    if x == 0 {
        i -= 1;
        tmp[i] = b'0';
    } else {
        while x != 0 && i > 0 {
            i -= 1;
            tmp[i] = b'0' + (x % 10) as u8;
            x /= 10;
        }
    }
    put_bytes(dst, n, &tmp[i..])
}

fn encode_req(typ: u8, conv: u16, proto: u8, payload: &[u8], out: &mut [u8]) -> Option<usize> {
    let n = REQ_HDR + payload.len();
    if n > out.len() || payload.len() > MSG_CAP - REQ_HDR {
        return None;
    }
    out[0] = typ;
    out[1..3].copy_from_slice(&conv.to_le_bytes());
    out[3] = proto;
    out[4..6].copy_from_slice(&(payload.len() as u16).to_le_bytes());
    if !payload.is_empty() {
        out[6..n].copy_from_slice(payload);
    }
    Some(n)
}

fn enqueue_req(req: &mut RingBuf, typ: u8, conv: u16, proto: u8, payload: &[u8]) -> bool {
    let mut tmp = [0u8; MSG_CAP];
    let Some(n) = encode_req(typ, conv, proto, payload, &mut tmp) else {
        return false;
    };
    req.push(&tmp[..n])
}

/// `/net/slots`: this module's side of the conversations: a first line
/// `table gen G whole|partial reclaimed R` (netd's tables so far, whether
/// the current one is whole, the slots taken back from conversations netd
/// no longer listed), then a line per slot in use, `N tcp|udp|icmp FLAGS
/// status "..." data D tx T gen G owner U`. The
/// flags: `cloning` (netd's CLONE_OK still to come), `closing` (its
/// REQ_CLOSE went to netd, its hangup still to come), `close-pending`
/// (its REQ_CLOSE waits for room in the ring), `hung-up` (through its
/// `ctl`, an fd still open on it), `stale-hangup` (the next hangup is the
/// previous occupant's). netd's `/net/convs` is the other
/// side: a slot in use here that netd does not list is one nobody can
/// clone again, and 128 of them refuse every socket() with EIO (issue
/// #574).
fn slots_text(st: &State) -> Vec<u8> {
    let mut s = Vec::new();
    let mut line = [0u8; 160];
    let mut n = 0;
    // put_bytes and put_dec end what they put with a newline: dropped
    // between the fields of a line.
    let put = |line: &mut [u8; 160], n: &mut usize, b: &[u8]| {
        if put_bytes(line, n, b) {
            *n -= 1;
        }
    };
    let dec = |line: &mut [u8; 160], n: &mut usize, v: u16| {
        if put_dec(line, n, v) {
            *n -= 1;
        }
    };
    put(&mut line, &mut n, b"table gen ");
    dec(&mut line, &mut n, st.table_gen.min(u16::MAX as u32) as u16);
    put(&mut line, &mut n, if st.table_complete { b" whole reclaimed " } else { b" partial reclaimed " });
    dec(&mut line, &mut n, st.reclaimed.min(u16::MAX as u32) as u16);
    put(&mut line, &mut n, b"\n");
    s.extend_from_slice(&line[..n]);
    for (i, c) in st.convs.iter().enumerate() {
        if !c.used {
            continue;
        }
        n = 0;
        dec(&mut line, &mut n, i as u16);
        put(&mut line, &mut n, b" ");
        put(&mut line, &mut n, proto_name(c.proto).unwrap_or("?").as_bytes());
        for (flag, on) in [
            (" cloning", c.cloning),
            (" closing", c.closing),
            (" close-pending", c.close_pending),
            (" hung-up", c.hung),
            (" stale-hangup", c.suppress_stale_hangup),
        ] {
            if on {
                put(&mut line, &mut n, flag.as_bytes());
            }
        }
        put(&mut line, &mut n, b" status \"");
        put(&mut line, &mut n, &c.status[..(c.status_len as usize).min(48)]);
        put(&mut line, &mut n, b"\" data ");
        dec(&mut line, &mut n, c.data_len);
        put(&mut line, &mut n, b" tx ");
        dec(&mut line, &mut n, c.tx_room);
        put(&mut line, &mut n, b" gen ");
        dec(&mut line, &mut n, c.table.min(u16::MAX as u32) as u16);
        put(&mut line, &mut n, b" owner ");
        if c.owner == NO_OWNER {
            put(&mut line, &mut n, b"-");
        } else {
            dec(&mut line, &mut n, c.owner.min(u16::MAX as u32) as u16);
        }
        put(&mut line, &mut n, b"\n");
        s.extend_from_slice(&line[..n]);
    }
    s
}

fn status_is(c: &Conv, needle: &[u8]) -> bool {
    let s = &c.status[..c.status_len as usize];
    s.windows(needle.len()).any(|w| w == needle)
}

fn parse_u32(s: &[u8]) -> Option<u32> {
    if s.is_empty() || s.len() > 10 {
        return None;
    }
    let mut n = 0u32;
    for &b in s {
        if !b.is_ascii_digit() {
            return None;
        }
        n = n.checked_mul(10)?.checked_add((b - b'0') as u32)?;
    }
    Some(n)
}

/// The connection a listener's status offers ("accepted <N> ... <seq>"):
/// its index and the offer's number.
fn offer(c: &Conv) -> Option<(u16, u32)> {
    let s = &c.status[..c.status_len as usize];
    Some((accepted_id(s)?, s.rsplit(|&b| b == b' ').next().and_then(parse_u32)?))
}

/// A listener whose status offers a connection the socket library has not
/// taken yet.
fn accept_ready(c: &Conv) -> bool {
    offer(c).is_some_and(|(_, seq)| seq != c.taken)
}

/// The connection the caller's listener `id` offers as `seq`, if that is
/// what it offers and nobody has accepted it.
fn offered(convs: &[Conv; MAX_CONV], id: u16, seq: u32) -> Option<u16> {
    if !conv_ok(convs, id, PROTO_TCP) {
        return None;
    }
    let (n, _) = offer(&convs[id as usize]).filter(|&(_, now)| now == seq)?;
    let c = convs.get(n as usize)?;
    (c.used && c.proto == PROTO_TCP && c.owner == NO_OWNER && !c.closing && !c.close_pending).then_some(n)
}

/// Accept that connection: its listener's user's from now on, and held for
/// the fd that is about to be on its `data`. In one step with the check: an
/// `accept` that read the offer, and came to open the connection once its
/// listener was shut down, opened the one of another listener that had the
/// index by then, and two processes that accept from one listener could
/// both open the same.
fn accept_offer(convs: &mut [Conv; MAX_CONV], id: u16, seq: u32) -> Option<u16> {
    let n = offered(convs, id, seq)?;
    convs[n as usize].owner = convs[id as usize].owner;
    convs[n as usize].opened = true;
    Some(n)
}

/// A slot for a `clone`, of the indices that are netfs's to give out.
fn alloc_conv(st: &mut State, proto: u8) -> Option<u16> {
    let convs = &mut st.convs;
    // First pass: truly free slots.
    for i in 0..CLONE_CONVS {
        if !convs[i].used {
            convs[i] = Conv {
                used: true,
                closing: false,
                suppress_stale_hangup: false,
                cloning: true,
                close_pending: false,
                opened: false,
                hung: false,
                proto,
                data_off: 0,
                data_len: 0,
                data: Vec::new(),
                credit: 0,
                status_len: 0,
                status: [0; STATUS_CAP],
                taken: NO_SEQ,
                reuseport: false,
                tx_room: TX_CAP,
                owner: uid(),
                        soerr: b"",
                table: st.table_gen,
            };
            return Some(i as u16);
        }
    }
    // Second pass: reclaim peer-hangup slots with no pending RX (client forgot
    // ctl hangup). Skip `closing` — those still await netd's CLOSE ack — and
    // the ones an fd is open on, which its close gives back.
    // Without reclaim, curl after https can starve at CLONE_CONVS.
    for i in 0..CLONE_CONVS {
        let c = &convs[i];
        if c.used
            && !c.closing
            && !c.opened
            && c.data_len == 0
            && (status_is(c, b"hangup") || status_is(c, b"error"))
        {
            convs[i] = Conv {
                used: true,
                closing: false,
                suppress_stale_hangup: false,
                cloning: true,
                close_pending: false,
                opened: false,
                hung: false,
                proto,
                data_off: 0,
                data_len: 0,
                data: Vec::new(),
                credit: 0,
                status_len: 0,
                status: [0; STATUS_CAP],
                taken: NO_SEQ,
                reuseport: false,
                tx_room: TX_CAP,
                owner: uid(),
                        soerr: b"",
                table: st.table_gen,
            };
            return Some(i as u16);
        }
    }
    // Third pass: slots netd no longer has. netd frees an index on its
    // holder's REQ_CLOSE and lists every other one in its table, held
    // tombstones included; a slot in use here that two whole tables since
    // its creation did not list is one nobody can reach any more, leaked
    // by whatever path (issue #574: with 128 of them, every socket() failed
    // with EIO while netd had two conversations). Not one still waiting on
    // netd (cloning, closing).
    if st.table_complete {
        let listed = listed_indices(&st.table[..st.table_len as usize]);
        for i in 0..CLONE_CONVS {
            let c = &convs[i];
            if !c.used
                || c.cloning
                || c.closing
                || c.close_pending
                || listed[i]
                || st.table_gen.wrapping_sub(c.table) < 2
            {
                continue;
            }
            st.reclaimed = st.reclaimed.wrapping_add(1);
            convs[i] = Conv {
                used: true,
                closing: false,
                suppress_stale_hangup: false,
                cloning: true,
                close_pending: false,
                opened: false,
                hung: false,
                proto,
                data_off: 0,
                data_len: 0,
                data: Vec::new(),
                credit: 0,
                status_len: 0,
                status: [0; STATUS_CAP],
                taken: NO_SEQ,
                reuseport: false,
                tx_room: TX_CAP,
                owner: uid(),
                soerr: b"",
                table: st.table_gen,
            };
            return Some(i as u16);
        }
    }
    None
}

/// The conversation indices netd's table `text` lists: its lines that
/// start with a number (`N tcp ...`), not the `-` ones of handshakes and
/// orphaned closes.
fn listed_indices(text: &[u8]) -> [bool; MAX_CONV] {
    let mut listed = [false; MAX_CONV];
    for line in text.split(|&b| b == b'\n') {
        let digits = line.iter().take_while(|b| b.is_ascii_digit()).count();
        if digits == 0 || line.get(digits) != Some(&b' ') {
            continue;
        }
        if let Some(i) = core::str::from_utf8(&line[..digits]).ok().and_then(|s| s.parse::<usize>().ok()) {
            if i < MAX_CONV {
                listed[i] = true;
            }
        }
    }
    listed
}

/// Conversation `id` is one of `proto`'s and the caller's user's (the
/// file calls: a user's connections are not another's to read, write or
/// hang up).
fn conv_ok(convs: &[Conv; MAX_CONV], id: u16, proto: u8) -> bool {
    convs.get(id as usize).is_some_and(|c| c.used && c.proto == proto && c.owner == uid())
}

/// The conversation an "accepted <N> ..." status names.
fn accepted_id(status: &[u8]) -> Option<u16> {
    let rest = status.strip_prefix(b"accepted ")?;
    let n = rest.split(|&b| b == b' ').next()?;
    parse_u16(core::str::from_utf8(n).ok()?)
}

fn conv_mut(convs: &mut [Conv; MAX_CONV], id: u16) -> Option<&mut Conv> {
    convs.get_mut(id as usize).filter(|c| c.used)
}

/// Conversation `id` changed: its readiness may have, and an edge-triggered
/// poller of its `data` is told again ([`State::changes`]).
fn changed(st: &mut State, id: u16) {
    if let Some(c) = st.changes.get_mut(id as usize) {
        *c = c.wrapping_add(1);
    }
}

fn set_status(c: &mut Conv, s: &[u8]) {
    let n = s.len().min(STATUS_CAP);
    c.status[..n].copy_from_slice(&s[..n]);
    c.status_len = n as u16;
}

/// Give netd back the room the reader made: batched (the request ring is
/// small) unless the buffer ran empty; kept for a later read or `stat` (the
/// readers' poll) if the ring is full.
fn return_credit(st: &mut State, id: u16, p: u8) {
    let Some(c) = conv_mut(&mut st.convs, id) else {
        return;
    };
    let owed = c.credit;
    if owed == 0 || (c.data_len != 0 && (owed as usize) < DATA_CAP / 4) {
        return;
    }
    if enqueue_req(&mut st.req, REQ_CREDIT, id, p, &owed.to_le_bytes()) {
        c.credit = 0;
    }
}

/// The unread bytes at the front of the buffer, for an append or a walk.
fn compact(c: &mut Conv) {
    let (off, have) = (c.data_off as usize, c.data_len as usize);
    if off != 0 {
        c.data.copy_within(off..off + have, 0);
        c.data_off = 0;
    }
}

fn append_data(c: &mut Conv, src: &[u8]) {
    if c.data.len() < DATA_CAP {
        c.data.resize(DATA_CAP, 0);
    }
    let have = c.data_len as usize;
    if c.proto == PROTO_UDP {
        // Datagrams keep their boundaries: each is stored behind its u16
        // length, and one that does not fit is dropped whole.
        let n = 2 + src.len();
        if have + n <= DATA_CAP {
            if c.data_off as usize + have + n > DATA_CAP {
                compact(c);
            }
            let end = c.data_off as usize + have;
            c.data[end..end + 2].copy_from_slice(&(src.len() as u16).to_le_bytes());
            c.data[end + 2..end + n].copy_from_slice(src);
            c.data_len = (have + n) as u16;
        }
        return;
    }
    let n = src.len().min(DATA_CAP.saturating_sub(have));
    if n == 0 {
        return;
    }
    if c.data_off as usize + have + n > DATA_CAP {
        compact(c);
    }
    let end = c.data_off as usize + have;
    c.data[end..end + n].copy_from_slice(&src[..n]);
    c.data_len = (have + n) as u16;
}

/// Drop a udp conv's queued datagrams from anyone but `addr`!`port` (its
/// header's remote address and port).
fn keep_from(c: &mut Conv, addr: &[u8], port: &[u8]) {
    compact(c);
    let have = c.data_len as usize;
    let (mut from, mut to) = (0, 0);
    while from + 2 <= have {
        let len = u16::from_le_bytes([c.data[from], c.data[from + 1]]) as usize;
        let d = from + 2;
        let keep = len >= UDP_HDR && c.data[d..d + 16] == *addr && c.data[d + 32..d + 34] == *port;
        if keep {
            c.data.copy_within(from..d + len, to);
            to += 2 + len;
        }
        from = d + len;
    }
    c.data_len = to as u16;
}

fn apply_reply(st: &mut State, buf: &[u8]) {
    if buf.len() < REP_HDR {
        return;
    }
    let typ = buf[0];
    let conv = u16::from_le_bytes([buf[1], buf[2]]);
    let status = i32::from_le_bytes([buf[3], buf[4], buf[5], buf[6]]);
    let plen = u16::from_le_bytes([buf[7], buf[8]]) as usize;
    if REP_HDR + plen > buf.len() {
        return;
    }
    let payload = &buf[REP_HDR..REP_HDR + plen];
    if typ == REP_NDB {
        let n = payload.len().min(NDB_CAP);
        st.ndb[..n].copy_from_slice(&payload[..n]);
        st.ndb_len = n as u16;
        return;
    }
    if typ == REP_IFADDRS {
        let n = payload.len().min(IFADDRS_CAP);
        st.ifaddrs[..n].copy_from_slice(&payload[..n]);
        st.ifaddrs_len = n as u16;
        return;
    }
    if typ == REP_CONVS {
        // netd's table in pieces of up to one reply, `status` the piece's
        // offset, with `CONVS_LAST` on the last; the one at 0 starts the
        // table over.
        let last = status & CONVS_LAST != 0;
        let off = ((status & !CONVS_LAST).max(0) as usize).min(CONVS_CAP);
        let n = payload.len().min(CONVS_CAP - off);
        if off == 0 {
            st.table_complete = false;
        }
        st.table[off..off + n].copy_from_slice(&payload[..n]);
        st.table_len = (off + n) as u16;
        if last {
            st.table_complete = true;
            st.table_gen = st.table_gen.wrapping_add(1);
        }
        return;
    }
    // Whatever netd says about a conversation may change its readiness.
    changed(st, conv);
    // CLONE_OK must (re)install over an unused *or closing* slot.
    // Pump-accept reuses netd indices as soon as TCP hits Closed while netfs
    // may still hold used+closing for the prior occupant. Leaving that
    // tombstone meant a late hangup ack wiped the *new* live accept
    // (closing still true) → dropbear Child then banner write EIO.
    // Do NOT wipe a live (!closing) client clone — that races HTTPS/curl.
    // A conversation netd accepted (its CLONE_OK names the protocol) always
    // reinstalls: its index is netd's to give out, never a `clone`'s, and
    // netd frees one only on its REQ_CLOSE, so no fd is open on it.
    if typ == REP_CLONE_OK {
        if conv as usize >= MAX_CONV {
            return;
        }
        let proto = match core::str::from_utf8(payload) {
            Ok("udp") => PROTO_UDP,
            Ok("icmp") => PROTO_ICMP,
            Ok("tcp") => PROTO_TCP,
            // Empty payload: client clone after alloc_conv — keep proto.
            _ if st.convs[conv as usize].used && !st.convs[conv as usize].closing => {
                st.convs[conv as usize].proto
            }
            _ => PROTO_TCP,
        };
        let slot = &mut st.convs[conv as usize];
        // A client clone closed before netd acked it: its CLOSE is queued
        // behind this ack and frees the slot. Reinstalling here would
        // swallow that hangup (suppress_stale_hangup) and leak the slot.
        // Accept clones carry their proto and still reinstall.
        if payload.is_empty() && slot.used && slot.closing {
            slot.cloning = false;
            return;
        }
        if !slot.used || slot.closing || !payload.is_empty() {
            // An accept clone (netd's, with its proto) is nobody's until
            // it is accepted (`accept_offer`).
            let owner = if payload.is_empty() { slot.owner } else { NO_OWNER };
            *slot = Conv {
                used: true,
                closing: false,
                // A client clone's: a prior occupant may still have a hangup
                // in flight. One suppressed hangup/error; cleared on data /
                // other status. An accepted conversation's first hangup is
                // real (see the field).
                suppress_stale_hangup: payload.is_empty(),
                cloning: false,
                close_pending: false,
                opened: false,
                hung: false,
                proto,
                data_off: 0,
                data_len: 0,
                data: Vec::new(),
                credit: 0,
                status_len: 0,
                status: [0; STATUS_CAP],
                taken: NO_SEQ,
                reuseport: false,
                tx_room: TX_CAP,
                owner,
                        soerr: b"",
                table: st.table_gen,
            };
            set_status(slot, b"cloned");
        } else {
            slot.cloning = false;
            if slot.status_len == 0 {
                set_status(slot, b"cloned");
            }
        }
        return;
    }
    let Some(c) = conv_mut(&mut st.convs, conv) else {
        return;
    };
    // Not this client clone's yet (see `cloning`).
    if c.cloning {
        return;
    }
    // No fd is open on it, and from here on none will be (`net_open`
    // refuses one that is closing): the index is netd's again. With one
    // open, its last close gives it back.
    if typ == REP_STATUS && status == ORPHANED && !c.opened {
        teardown_conv(st, conv);
        return;
    }
    // Its holder hung it up: the status stays `hangup`.
    if c.hung && !c.closing && matches!(typ, REP_STATUS | REP_ERR) {
        return;
    }
    match typ {
        REP_DATA => {
            c.suppress_stale_hangup = false;
            append_data(c, payload);
        }
        REP_STATUS => {
            let hangupish = payload == b"hangup" || payload == b"error";
            if hangupish && c.suppress_stale_hangup && !c.closing {
                // In-flight CLOSE ack for the previous index occupant.
                c.suppress_stale_hangup = false;
                return;
            }
            if payload.is_empty() {
                set_status(c, b"connected");
            } else {
                set_status(c, payload);
            }
            c.suppress_stale_hangup = false;
            // CLOSE ack: drop the tombstone only after netd confirms hangup.
            // Freeing earlier let the next clone reuse the id while this
            // hangup reply was still in flight → connect_status saw "hangup"
            // → ECONNREFUSED (curl:7) right after a green https smoke.
            if c.closing
                && !payload.is_empty()
                && (status_is(c, b"hangup") || status_is(c, b"error"))
            {
                *c = Conv::EMPTY;
            }
        }
        REP_PEER => {
            if payload.len() == 18 {
                keep_from(c, &payload[..16], &payload[16..]);
            }
        }
        REP_SOERR => {
            // A static name: the payload does not outlive this call.
            if payload == b"refused" {
                c.soerr = b"refused";
            }
        }
        REP_TXCREDIT => {
            if let [a, b, ..] = *payload {
                c.tx_room = c.tx_room.saturating_add(u16::from_le_bytes([a, b])).min(TX_CAP);
            }
        }
        REP_ERR => {
            if payload.is_empty() {
                set_status(c, b"error");
            } else {
                set_status(c, payload);
            }
            if c.closing {
                *c = Conv::EMPTY;
            }
        }
        _ => {}
    }
}

fn copy_at(src: &[u8], pos: usize, dst: &mut [u8]) -> i32 {
    if pos >= src.len() {
        return 0;
    }
    let n = dst.len().min(src.len() - pos);
    if n != 0 {
        dst[..n].copy_from_slice(&src[pos..pos + n]);
    }
    n as i32
}

unsafe fn c_str<'a>(ptr: *const u8, len: usize) -> Option<&'a str> {
    if len != 0 && ptr.is_null() {
        return None;
    }
    core::str::from_utf8(unsafe { core::slice::from_raw_parts(ptr, len) }).ok()
}

unsafe fn c_buf_mut<'a>(ptr: *mut u8, len: usize) -> Option<&'a mut [u8]> {
    if len == 0 {
        return Some(unsafe {
            core::slice::from_raw_parts_mut(core::ptr::NonNull::<u8>::dangling().as_ptr(), 0)
        });
    }
    if ptr.is_null() {
        return None;
    }
    Some(unsafe { core::slice::from_raw_parts_mut(ptr, len) })
}

unsafe fn c_buf<'a>(ptr: *const u8, len: usize) -> Option<&'a [u8]> {
    if len == 0 {
        return Some(&[]);
    }
    if ptr.is_null() {
        return None;
    }
    Some(unsafe { core::slice::from_raw_parts(ptr, len) })
}

unsafe extern "C" fn net_lookup(
    _path: *const u8,
    _path_len: usize,
    _out_data: *mut *const u8,
    _out_len: *mut usize,
) -> i32 {
    -1
}

unsafe extern "C" fn net_stat(path: *const u8, path_len: usize, out: *mut VfsStatInfo) -> i32 {
    let st = &mut *lock();
    if out.is_null() {
        return -1;
    }
    let Some(path) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(node) = parse_path(path) else {
        return -1;
    };
    let unix = if node.proto() == Some(PROTO_UNIX) { unix::stat(node) } else { None };
    let (mode, size, ino) = match node {
        _ if node.proto() == Some(PROTO_UNIX) => match unix {
            Some(st) => st,
            None => return -1,
        },
        Node::Root => (S_IFDIR | 0o755, 0u32, 1u32),
        Node::Ndb => (S_IFREG | 0o444, st.ndb_len as u32, 2),
        Node::Ifaddrs => (S_IFREG | 0o444, st.ifaddrs_len as u32, 3),
        Node::Convs => (S_IFREG | 0o444, st.table_len as u32, 4),
        Node::Slots => (S_IFREG | 0o444, slots_text(st).len() as u32, 5),
        Node::Proto(p) => (S_IFDIR | 0o755, 0, 10 + p as u32),
        Node::Clone(p) => (S_IFCHR | 0o666, 0, 20 + p as u32),
        Node::Offer(id, seq) => {
            let Some(n) = offered(&st.convs, id, seq) else {
                return -1;
            };
            (S_IFCHR | 0o666, 0, 200 + (n as u32) * 4)
        }
        Node::ConvDir(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            (S_IFDIR | 0o755, 0, 100 + id as u32)
        }
        Node::Listen(_, _) | Node::Rights(_, _) | Node::From(_, _) | Node::Peer(_, _) => {
            return -1
        }
        Node::Hdata(id) => {
            if !conv_ok(&st.convs, id, PROTO_UDP) {
                return -1;
            }
            return_credit(st, id, PROTO_UDP);
            (S_IFREG | 0o666, st.convs[id as usize].data_len as u32, 200 + (id as u32) * 4)
        }
        Node::Ctl(p, id) | Node::Data(p, id) | Node::Status(p, id) | Node::Peek(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let size = match node {
                Node::Status(_, _) => st.convs[id as usize].status_len as u32,
                Node::Data(p, _) | Node::Peek(p, _) => {
                    return_credit(st, id, p);
                    st.convs[id as usize].data_len as u32
                }
                _ => 0,
            };
            let tag = match node {
                Node::Ctl(_, _) => 1,
                Node::Data(_, _) | Node::Peek(_, _) => 2,
                _ => 3,
            };
            (S_IFREG | 0o666, size, 200 + (id as u32) * 4 + tag)
        }
    };
    unsafe {
        (*out).mode = mode;
        (*out).size = u64::from(size);
        (*out).ino = ino;
        (*out).nlink = if mode & S_IFDIR != 0 { 2 } else { 1 };
    }
    0
}

unsafe extern "C" fn net_listdir(
    path: *const u8,
    path_len: usize,
    buf: *mut u8,
    buf_len: usize,
    out_len: *mut usize,
) -> i32 {
    let st = &mut *lock();
    if buf.is_null() || out_len.is_null() {
        return -1;
    }
    let Some(rel) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(dst) = (unsafe { c_buf_mut(buf, buf_len) }) else {
        return -1;
    };
    let Some(node) = parse_path(rel) else {
        return -1;
    };
    let mut n = 0usize;
    match node {
        _ if node.proto() == Some(PROTO_UNIX) => {
            if !unix::listdir(node, dst, &mut n) {
                return -1;
            }
        }
        Node::Root => {
            let _ = put_bytes(dst, &mut n, b"tcp");
            let _ = put_bytes(dst, &mut n, b"udp");
            let _ = put_bytes(dst, &mut n, b"icmp");
            let _ = put_bytes(dst, &mut n, b"unix");
            let _ = put_bytes(dst, &mut n, b"ndb");
            let _ = put_bytes(dst, &mut n, b"ifaddrs");
            let _ = put_bytes(dst, &mut n, b"convs");
            let _ = put_bytes(dst, &mut n, b"slots");
        }
        Node::Proto(p) => {
            let _ = put_bytes(dst, &mut n, b"clone");
            for i in 0..MAX_CONV {
                if st.convs[i].used && st.convs[i].proto == p {
                    let _ = put_dec(dst, &mut n, i as u16);
                }
            }
        }
        Node::ConvDir(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let _ = put_bytes(dst, &mut n, b"ctl");
            let _ = put_bytes(dst, &mut n, b"data");
            if p == PROTO_UDP {
                let _ = put_bytes(dst, &mut n, b"hdata");
            }
            if p == PROTO_TCP {
                let _ = put_bytes(dst, &mut n, b"peek");
            }
            let _ = put_bytes(dst, &mut n, b"status");
        }
        _ => return -1,
    }
    let _ = proto_name;
    unsafe { *out_len = n };
    0
}

/// `open` of `clone`: a new conversation, the opener's user's, and the fd
/// is on its `N/data` (the kernel opens that next), which holds it: its
/// last close hangs it up (`net_release`). The same for the connection a
/// listener offers, opened as `N.SEQ`. Every other file opens as it is.
unsafe extern "C" fn net_open(path: *const u8, path_len: usize, out: *mut u8, out_cap: usize) -> i32 {
    let Some(path) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(out) = (unsafe { c_buf_mut(out, out_cap) }) else {
        return -1;
    };
    let id = match parse_path(path) {
        Some(Node::Clone(PROTO_UNIX)) => unix::clone(),
        Some(Node::Clone(p)) => {
            let Some((id, wake)) = with_ring_room(|st| clone_locked(st, p)) else {
                return -1;
            };
            if wake {
                wake_any();
            }
            id
        }
        Some(Node::Offer(id, seq)) => accept_offer(&mut lock().convs, id, seq),
        // Refused on a conversation that ended since the path was looked
        // up, or whose last close is on its way to netd: the slot is free
        // soon, and would be the next one's with this fd on it.
        Some(node @ Node::Data(PROTO_UNIX, _)) => return if unix::opened(node) { 0 } else { -1 },
        Some(Node::Data(p, id)) => {
            let st = &mut *lock();
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let c = &mut st.convs[id as usize];
            if c.closing || c.close_pending {
                return -1;
            }
            c.opened = true;
            return 0;
        }
        _ => return 0,
    };
    let Some(id) = id else {
        return -1;
    };
    let mut n = 0;
    if !put_dec(out, &mut n, id) {
        return -1;
    }
    // `put_dec` ends the number with a newline: the file's name instead.
    n -= 1;
    let name = b"/data";
    if n + name.len() > out.len() {
        return -1;
    }
    out[n..n + name.len()].copy_from_slice(name);
    (n + name.len()) as i32
}

/// A new conversation of `proto` (tcp, udp, icmp), netd asked for its
/// socket: its number. The request names the conversation's owner (its
/// uid, a u32), whose listeners alone may share a port with it
/// (`SO_REUSEPORT`, docs/net.md).
fn clone_locked(st: &mut State, proto: u8) -> Option<u16> {
    let id = alloc_conv(st, proto)?;
    let owner = st.convs[id as usize].owner.to_le_bytes();
    // Never asked, netd would never answer: the slot would wait for its
    // CLONE_OK forever (`cloning`).
    if !enqueue_req(&mut st.req, REQ_CLONE, id, proto, &owner) {
        st.convs[id as usize] = Conv::EMPTY;
        return None;
    }
    Some(id)
}

unsafe extern "C" fn net_read(
    path: *const u8,
    path_len: usize,
    pos: usize,
    buf: *mut u8,
    buf_len: usize,
) -> i32 {
    let Some(path) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(out) = (unsafe { c_buf_mut(buf, buf_len) }) else {
        return -1;
    };
    let Some(node) = parse_path(path) else {
        return -1;
    };
    // Unix conversations have their own lock, and close passed fds, which
    // may come back here, with no lock held (`unix`).
    if node.proto() == Some(PROTO_UNIX) {
        return unix::read(node, pos, out);
    }
    let (n, wake) = {
        let st = &mut *lock();
        (read_locked(st, node, pos, out), st.req.take_wake())
    };
    if wake {
        wake_any();
    }
    n
}

/// [`net_read`] with the state locked.
fn read_locked(st: &mut State, node: Node, pos: usize, out: &mut [u8]) -> i32 {
    // hdata is data with the headers, peek data that stays.
    let (node, hdr, peek) = match node {
        Node::Hdata(id) => (Node::Data(PROTO_UDP, id), true, false),
        Node::Peek(p, id) => (Node::Data(p, id), false, true),
        n => (n, false, false),
    };
    match node {
        Node::Ndb => copy_at(&st.ndb[..st.ndb_len as usize], pos, out),
        Node::Ifaddrs => copy_at(&st.ifaddrs[..st.ifaddrs_len as usize], pos, out),
        Node::Convs => copy_at(&st.table[..st.table_len as usize], pos, out),
        Node::Slots => copy_at(&slots_text(st), pos, out),
        Node::Data(p, id) => {
            // An fd outlives its conversation's slot, which the next
            // `clone` may be given (`alloc_conv`): what it then reads is
            // not its user's.
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let Some(c) = conv_mut(&mut st.convs, id) else {
                return -1;
            };
            if !c.soerr.is_empty() {
                return -1;
            }
            // Stream: ignore pos. Poll: 0 when empty (do not hang).
            let have = c.data_len as usize;
            if have == 0 {
                return 0;
            }
            // A stream read takes what fits; a datagram read takes the next
            // datagram (behind its header from hdata), its excess bytes
            // discarded (`append_data`).
            let off = c.data_off as usize;
            let (n, used) = if p == PROTO_UDP {
                let len = u16::from_le_bytes([c.data[off], c.data[off + 1]]) as usize;
                let skip = if hdr { 0 } else { UDP_HDR.min(len) };
                let n = out.len().min(len - skip);
                let at = off + 2 + skip;
                out[..n].copy_from_slice(&c.data[at..at + n]);
                (n, 2 + len)
            } else {
                let n = out.len().min(have);
                out[..n].copy_from_slice(&c.data[off..off + n]);
                (n, n)
            };
            if peek {
                return n as i32;
            }
            c.data_len = (have - used) as u16;
            c.data_off = if used < have { (off + used) as u16 } else { 0 };
            c.credit += used as u16;
            changed(st, id);
            return_credit(st, id, p);
            n as i32
        }
        Node::Status(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let Some(c) = conv_mut(&mut st.convs, id) else {
                return -1;
            };
            copy_at(&c.status[..c.status_len as usize], pos, out)
        }
        Node::Ctl(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let Some(c) = conv_mut(&mut st.convs, id) else {
                return -1;
            };
            if p == PROTO_TCP {
                return copy_at(if c.reuseport { b"reuseport" } else { b"" }, pos, out);
            }
            // The pending error, once (SO_ERROR); empty when none.
            if pos != 0 || c.soerr.is_empty() {
                return 0;
            }
            let n = copy_at(c.soerr, 0, out);
            c.soerr = b"";
            n
        }
        _ => -1,
    }
}

fn trim_ctl(buf: &[u8]) -> &[u8] {
    let mut s = buf;
    while let Some((&b, rest)) = s.split_first() {
        if b == b' ' || b == b'\t' || b == b'\n' || b == b'\r' {
            s = rest;
        } else {
            break;
        }
    }
    while let Some((&b, rest)) = s.split_last() {
        if b == b' ' || b == b'\t' || b == b'\n' || b == b'\r' {
            s = rest;
        } else {
            break;
        }
    }
    s
}

/// Last *data* fd on a /net/tcp/<id>/data path closed: tear the conv down.
/// Called by the kernel when the per-(mount,path) open count reaches zero.
/// Release teardown is data-fd only so transient ctl/status open+close
/// (http/curl status polls during connect) cannot REQ_CLOSE a live conv —
/// that raced mid-handshake and poisoned guest memory (riscv64 https sepc=0;
/// aarch64 ostest FAR~"/net/tcp", PREP-RC=139). Dropbear fork still works:
/// parent and child share the data fd open count, so hangup fires only when
/// the last holder closes. Explicit ctl `hangup` write still tears down.
/// Whose process closes last does not matter: an fd may be passed to
/// another user's (a fork that became them, `SCM_RIGHTS`), and a close of
/// theirs left alone kept the index in netd, and the peer waiting, for
/// good. No fd is left here, so a conversation whose `data` was opened has
/// lost its last holder; one whose was not is new on the slot.
unsafe extern "C" fn net_release(path: *const u8, path_len: usize) -> i32 {
    let Some(path) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(node) = parse_path(path) else {
        return -1;
    };
    if node.proto() == Some(PROTO_UNIX) {
        unix::release(node);
        return 0;
    }
    let st = &mut *lock();
    // Ctl/Status: open-count zero must not tear down — clients open+close
    // these transiently while the TCP conversation must stay alive.
    let (p, id) = match node {
        Node::Data(p, id) => (p, id),
        Node::Ctl(_, _) | Node::Status(_, _) => return 0,
        _ => return 0,
    };
    let Some(c) = conv_mut(&mut st.convs, id).filter(|c| c.proto == p && c.opened) else {
        return 0;
    };
    c.opened = false;
    teardown_conv(st, id);
    0
}

fn teardown_conv(st: &mut State, id: u16) {
    let i = id as usize;
    if i >= MAX_CONV {
        return;
    }
    if !st.convs[i].used {
        return;
    }
    // Idempotent: http does ctl hangup then close(data); both paths land here
    // or in the ctl hangup writer. Only one REQ_CLOSE must be enqueued or a
    // second hangup ack can poison the next occupant of this id.
    if st.convs[i].closing {
        return;
    }
    set_status(&mut st.convs[i], b"hangup");
    changed(st, id);
    if !enqueue_req(&mut st.req, REQ_CLOSE, id, st.convs[i].proto, &[]) {
        // Ring full: the close goes out when netd has taken a request
        // (`retry_closes`); until then the slot is used+hangup, which the
        // second-pass reclaim may take if it is a `clone`'s (whose
        // drop_conv then cleans netd).
        st.convs[i].close_pending = true;
        return;
    }
    st.convs[i].closing = true;
}

/// The closes `teardown_conv` could not queue while the ring was full, as
/// many as fit now.
fn retry_closes(st: &mut State) {
    for i in 0..MAX_CONV {
        let c = &st.convs[i];
        if !c.used || !c.close_pending || c.closing {
            continue;
        }
        if !enqueue_req(&mut st.req, REQ_CLOSE, i as u16, c.proto, &[]) {
            return;
        }
        st.convs[i].close_pending = false;
        st.convs[i].closing = true;
    }
}

unsafe extern "C" fn net_write(
    path: *const u8,
    path_len: usize,
    _pos: usize,
    buf: *const u8,
    buf_len: usize,
) -> i32 {
    let Some(path) = (unsafe { c_str(path, path_len) }) else {
        return -1;
    };
    let Some(src) = (unsafe { c_buf(buf, buf_len) }) else {
        return -1;
    };
    let Some(node) = parse_path(path) else {
        return -1;
    };
    if node.proto() == Some(PROTO_UNIX) {
        return unix::write(node, src);
    }
    if let Some(n) = set_reuseport(node, src) {
        return n;
    }
    // A ctl command or a send waits for room in the ring (`RING_WAIT_NS`).
    let Some((n, wake)) = with_ring_room(|st| write_locked(st, node, src)) else {
        return -1;
    };
    if wake {
        wake_any();
    }
    n
}

/// `reuseport` or `noreuseport` written to a TCP conversation's `ctl`: its
/// flag, which netd is not told of (nor its ring waited for). `None` for
/// any other write.
fn set_reuseport(node: Node, src: &[u8]) -> Option<i32> {
    let Node::Ctl(PROTO_TCP, id) = node else {
        return None;
    };
    let on = match trim_ctl(src) {
        b"reuseport" => true,
        b"noreuseport" => false,
        _ => return None,
    };
    let st = &mut *lock();
    if !conv_ok(&st.convs, id, PROTO_TCP) {
        return Some(-1);
    }
    st.convs[id as usize].reuseport = on;
    Some(src.len() as i32)
}

/// [`net_write`] with the state locked.
fn write_locked(st: &mut State, node: Node, src: &[u8]) -> i32 {
    let (node, hdr) = match node {
        Node::Hdata(id) => (Node::Data(PROTO_UDP, id), true),
        n => (n, false),
    };
    match node {
        Node::Ctl(p, id) => {
            if !conv_ok(&st.convs, id, p) {
                return -1;
            }
            let cmd = trim_ctl(src);
            if cmd == b"hangup" {
                let opened = {
                    let c = &mut st.convs[id as usize];
                    if c.closing || c.hung {
                        return src.len() as i32;
                    }
                    set_status(c, b"hangup");
                    c.opened
                };
                changed(st, id);
                // With an fd open the index stays taken until its last
                // close (`Conv::hung`).
                let (typ, arg) = if opened { (REQ_CTL, cmd) } else { (REQ_CLOSE, &b""[..]) };
                if !enqueue_req(&mut st.req, typ, id, p, arg) {
                    return -1;
                }
                let c = &mut st.convs[id as usize];
                c.hung = opened;
                c.closing = !opened;
            } else if st.convs[id as usize].hung {
                return -1;
            } else {
                let taken = cmd.strip_prefix(b"taken ").and_then(parse_u32);
                // Not of a connection nobody has accepted: netd would keep
                // its index for a holder there is not.
                if taken.is_some_and(|seq| offered(&st.convs, id, seq).is_some()) {
                    return -1;
                }
                if !enqueue_req(&mut st.req, REQ_CTL, id, p, cmd) {
                    return -1;
                }
                // The library consumed that accept: no longer pollable.
                if let Some(seq) = taken {
                    st.convs[id as usize].taken = seq;
                    changed(st, id);
                }
            }
            src.len() as i32
        }
        Node::Data(p, id) => {
            if !conv_ok(&st.convs, id, p) || st.convs[id as usize].hung {
                return -1;
            }
            // TCP takes what one request carries and netd has room for; none
            // left refuses the write (the kernel returns what earlier chunks
            // took). A datagram goes whole or not at all, behind its header
            // (a zero one, the peer, unless an hdata writer gave it).
            let max = MSG_CAP - REQ_HDR;
            if p == PROTO_UDP {
                let c = &st.convs[id as usize];
                if !c.soerr.is_empty() {
                    return -1;
                }
                let hdr = if hdr { 0 } else { UDP_HDR };
                if src.len() + hdr > max || src.len() + hdr < UDP_HDR {
                    return -1;
                }
                let mut msg = [0u8; MSG_CAP];
                msg[hdr..hdr + src.len()].copy_from_slice(src);
                if !enqueue_req(&mut st.req, REQ_SEND, id, p, &msg[..hdr + src.len()]) {
                    return -1;
                }
                return src.len() as i32;
            }
            let n = if p == PROTO_TCP {
                src.len().min(max).min(st.convs[id as usize].tx_room as usize)
            } else if src.len() <= max {
                src.len()
            } else {
                return -1;
            };
            if n == 0 || !enqueue_req(&mut st.req, REQ_SEND, id, p, &src[..n]) {
                return -1;
            }
            if p == PROTO_TCP {
                st.convs[id as usize].tx_room -= n as u16;
                changed(st, id);
            }
            n as i32
        }
        _ => -1,
    }
}

/// `poll` readiness of a conversation's `data` (the socket's fd): bytes or a
/// hangup to read, a connection up for writing, a connection to accept.
/// netd's replies arrive as writes to `/dev/netd`, which wake the pollers.
unsafe extern "C" fn net_poll(path: *const u8, path_len: usize, changes: *mut u64) -> u32 {
    let Some(node) = (unsafe { c_str(path, path_len) }).and_then(parse_path) else {
        return MYOS_POLLERR | MYOS_POLLHUP;
    };
    if node.proto() == Some(PROTO_UNIX) {
        return unix::poll(node, changes);
    }
    // SAFETY: the kernel passes a live out-parameter.
    let changes = unsafe { &mut *changes };
    let (bits, wake) = {
        let st = &mut *lock();
        (poll_locked(st, node, changes), st.req.take_wake())
    };
    if wake {
        wake_any();
    }
    bits
}

/// [`net_poll`] with the state locked.
fn poll_locked(st: &mut State, node: Node, changes: &mut u64) -> u32 {
    let (p, id) = match node {
        Node::Data(p, id) => (p, id),
        Node::Hdata(id) => (PROTO_UDP, id),
        _ => return MYOS_POLLIN | MYOS_POLLOUT,
    };
    *changes = st.changes.get(id as usize).copied().unwrap_or(0);
    if !conv_ok(&st.convs, id, p) {
        return MYOS_POLLERR | MYOS_POLLHUP;
    }
    // As a reader's `stat` used to: hand back room the reads made.
    return_credit(st, id, p);
    let c = &st.convs[id as usize];
    let mut bits = 0;
    if c.data_len != 0 || accept_ready(c) {
        bits |= MYOS_POLLIN;
    }
    if status_is(c, b"hangup") {
        bits |= MYOS_POLLIN | MYOS_POLLHUP;
    }
    if status_is(c, b"error") {
        bits |= MYOS_POLLIN | MYOS_POLLHUP | MYOS_POLLERR;
    }
    // A datagram can be sent at any time (unconnected: to an address).
    if p == PROTO_UDP {
        bits |= MYOS_POLLOUT;
        if !c.soerr.is_empty() {
            bits |= MYOS_POLLERR;
        }
    } else if c.status[..c.status_len as usize].starts_with(b"connected")
        && (p != PROTO_TCP || c.tx_room != 0)
    {
        bits |= MYOS_POLLOUT;
    }
    bits
}

/// `poll` bits of `/dev/netd/data`: readable while a request waits for netd.
unsafe extern "C" fn chr_poll(changes: *mut u64) -> u32 {
    let st = lock();
    // SAFETY: the kernel passes a live out-parameter.
    unsafe { *changes = st.req.ops };
    if st.req.count != 0 { MYOS_POLLIN | MYOS_POLLOUT } else { MYOS_POLLOUT }
}

unsafe extern "C" fn chr_read(buf: *mut u8, buf_len: usize) -> i32 {
    if buf.is_null() {
        return -1;
    }
    let out = unsafe { core::slice::from_raw_parts_mut(buf, buf_len) };
    let (n, made_room) = {
        let st = &mut *lock();
        // No serial spam here: CI login typing matches against the serial log, and
        // leftover TEMP `[cr] n typ=` lines stole keystrokes / timed out WaitLogin.
        let was_full = st.req.full();
        let n = st.req.pop(out);
        if n.is_some() {
            retry_closes(st);
        }
        (n, was_full && n.is_some())
    };
    if made_room {
        // The requests waiting for room (`with_ring_room`) may go now.
        wake_any();
    }
    n.map_or(-1, |n| n as i32)
}

unsafe extern "C" fn chr_write(buf: *const u8, buf_len: usize) -> i32 {
    let st = &mut *lock();
    if buf_len == 0 {
        return 0;
    }
    if buf.is_null() {
        return -1;
    }
    let src = unsafe { core::slice::from_raw_parts(buf, buf_len) };
    apply_reply(st, src);
    buf_len as i32
}

#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn module_init(api: *const KernelApi) -> i32 {
    if api.is_null() {
        return -1;
    }
    let api: &'static KernelApi = unsafe { &*api };
    if api.abi_version != ABI_VERSION {
        return -2;
    }
    unsafe { API.set(api) };
    // Build ops here (not in a static): AArch64 ET_EXEC modules do not relocate
    // fn pointers in .rodata, so kernel callbacks need slide-correct addresses.
    let ops = ModuleVfsOps {
        lookup: net_lookup,
        stat: net_stat,
        listdir: net_listdir,
        register: None,
        read: Some(net_read),
        write: Some(net_write),
        create: None,
        truncate: None,
        mkdir: None,
        rmdir: None,
        unlink: None,
        rename: None,
        symlink: None,
        release: Some(net_release),
        mmap: None,
        poll: Some(net_poll),
        open: Some(net_open),
        set_times: None,
        unmount: None,
        unlink_keep: None,
        read_ino: None,
        write_ino: None,
        stat_ino: None,
        forget_ino: None,
        set_size: None,
        set_size_ino: None,
        file_id: None,
        set_times_ino: None,
        statfs: None,
        readlink: None,
    };
    let mount_rc = api.vfs_mount("netfs", "net", &ops);
    let chr = ModuleChrOps {
        read: chr_read,
        write: chr_write,
        poll: Some(chr_poll),
        ctl_read: None,
        ctl_write: None,
    };
    let chr_rc = api.dev_register("netd", &chr);
    // Stay loaded even if one hook fails: InitFailed would free the image while
    // the other hook still points at it.
    if mount_rc == 0 && chr_rc == 0 {
        status_ok(api, "netfs");
    }
    0
}

#[inline(never)]
#[unsafe(no_mangle)]
pub unsafe extern "C" fn module_exit() {}

#[unsafe(no_mangle)]
pub extern "C" fn _start() -> ! {
    loop {}
}

#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! {
    loop {}
}
