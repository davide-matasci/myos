# Networking

myos has TCP/IP over IPv4 and IPv6, but **no `socket()` syscall** and no
kernel socket table. A userspace daemon, netd, runs the TCP/IP stack
(smoltcp). The kernel's netfs module serves its connections as files under
`/net`, the Plan 9 way, and a socket library in libc maps the BSD sockets
API onto those files. This page covers netd, the `/net` files, the socket
library and curl. Local `AF_UNIX` sockets are in `docs/sockets-unix.md`.

## Layers

1. **Kernel.** The virtio-net driver gives `/dev/net0/data`. The netfs
   module (`modules/netfs`) serves `/net` and talks to netd over the
   `/dev/netd/data` channel.
2. **netd** (`user/netd`). It runs smoltcp over `/dev/net0/data` and takes
   its address, mask, gateway and DNS servers from DHCP.
3. **Programs.** They dial `/net/tcp|udp|icmp/{clone,ctl,data,status}`
   (and a TCP conversation's `peek`). A conversation's files belong to the
   user whose process opened `clone`; an accepted connection's, to the
   user of the listener that accepted it, and until then to nobody. No
   other user can open them (`docs/security.md`).

## Addresses and interfaces

`/net/ndb` shows the lease, Plan 9 style. It is empty until DHCP is done,
and again after the lease is lost. There is one `dns=` line per server;
the `ip6=` line and IPv6 servers appear once the NIC has an IPv6 address:

```
ip=10.0.2.15 ipmask=255.255.255.0 ipgw=10.0.2.2
ip6=fec0::5054:ff:fe12:3456/64 ip6gw=fe80::2
	dns=10.0.2.4
	dns=fec0::3
```

`/net/ifaddrs` lists the interfaces for `getifaddrs` and
`if_nametoindex`, in index order, each interface's IPv4 line first. The
address and mask read `-` until DHCP is done:

```
lo 127.0.0.1 255.0.0.0 up,loopback
net0 10.0.2.15 255.255.255.0 up,broadcast
lo ::1 ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff up,loopback
net0 fe80::5054:ff:fe12:3456 ffff:ffff:ffff:ffff:: up,broadcast
```

netd has a loopback interface, `lo`, beside the NIC. `lo` carries
127.0.0.0/8, ::1 and the host's own addresses; the NIC carries everything
else. Both share one socket set, so a TCP listener on 0.0.0.0 answers on
both.

### IPv6

- Each NIC has a link-local address from the MAC (modified EUI-64 under
  fe80::/64), and gets another by SLAAC in the prefix its router
  advertises (up to three router solicitations, 4 s apart).
- smoltcp ignores router advertisements, so the NIC's device
  (`user/net/src/lib.rs`) picks them out of the frames: the router, the
  prefix, the address lifetime and the DNS servers (RDNSS).
- It also picks out ICMP and ICMPv6 "destination unreachable", so a
  connect they answer fails at once, as on Linux. This matters on a host
  without IPv6, where QEMU answers every IPv6 SYN that way.
- QEMU's user network advertises fec0::/64 (host fec0::2). It advertises
  its DNS, fec0::3, only when the host has an IPv6 nameserver.
- Routing: link-local and off-prefix destinations go through the
  preferred NIC; a destination in a NIC's prefix goes through that NIC.

### Several NICs

netd also drives the virtual NICs of `/dev/tap` (the Wi-Fi link,
`docs/wifi.md`) whose link is up, as `tap0` to `tap3`
(`user/netd/src/nics.rs`). It looks for new NICs once a second.

- Each NIC has its own smoltcp interface and DHCP lease, over the one
  socket set. `lo` carries every NIC's address.
- The **preferred NIC** is `net0` while it has a lease, else the first
  other one with a lease. Its route is the default and its address is
  `/net/ndb`'s; its DNS servers are listed first.
- A new connection takes the address of the NIC whose subnet holds its
  destination, else the preferred NIC's. A packet leaves through the NIC
  that owns its source address.
- A board without `/dev/net0` (the Raspberry Pi 3 under QEMU) has `lo`
  alone. netd starts all the same, so a socket to another address fails
  at once instead of waiting on nobody (issue #538).

The test is `multihome_smoke` (`user/c/test.sh`).

### smoltcp patches

netd's smoltcp carries myos patches (`user/net/smoltcp/*.myos.patch`),
applied into `target/smoltcp-myos` by `prepare.sh` (`PORT_PREPARE`):

| Patch | What it does |
|-------|--------------|
| `arp-gateway` | a gateway outside the address's prefix (Hetzner Cloud gives a /32 and the gateway 172.31.1.1) |
| `local-pair` | `lo` and the NIC send only their own traffic, without blocking each other |
| `multi-home` | each interface sends only from its own addresses; each DHCP socket gets its own NIC's answers |
| `syn-to-connection` | a segment goes to an existing connection before the listeners, as on Linux (see "Listening") |
| `time-wait-reopen` | a SYN to a connection in TIME-WAIT, from after what the peer sent on it, opens a new connection in its place (RFC 1122 4.2.2.13), as on Linux |
| `listen-family` | a listener or UDP socket on no address takes one IP version only (see "Listening") |

## The socket library

The socket calls are in `toolchain/libmyos/socket.c`, which libgloss and
mlibc share. C ports such as curl link with `-lc -lgloss`.

| BSD call | `/net` action |
|----------|----------------|
| `socket(AF_INET[6], SOCK_STREAM \| SOCK_DGRAM)` | open `/net/tcp/clone` or `/net/udp/clone`; the fd is the new conversation's `data` (its `/proc/self/fd` link names `N`) |
| `connect` | write `connect a.b.c.d!port` (or `fec0::2!port`) to `ctl`. `O_NONBLOCK` gives `EINPROGRESS`, then `POLLOUT` and `SO_ERROR`. Local addresses go over `lo`, so a port nobody listens on is `ECONNREFUSED` at once |
| `read`/`write`/`send`/`recv` | plain I/O on `data`. An empty read blocks unless `O_NONBLOCK`; a hangup is EOF; a write to a hung-up peer is `EPIPE`. A TCP write may be short (see "Flow control") |
| `recv(MSG_PEEK)` (TCP) | a read of the conversation's `peek` (UDP: issue #454) |
| `shutdown` | writes `hangup` to `ctl` |
| `close` | closes `data`; the last close of it, by any process, ends the conversation |
| `poll`/`select` | the kernel's `SYS_POLL` over netfs's `poll` hook; the library finishes a connect around it |
| `accept` | open `/net/tcp/L.SEQ`, the connection the listener's `status` offers ("Listening" below) |
| `AF_INET6` | a socket on `::` takes IPv4 peers too, as `::ffff:a.b.c.d`, unless `IPV6_V6ONLY`. `inet_pton`/`inet_ntop`, `getnameinfo` (numeric) and `getifaddrs` take both families |

Most `SO_*`/`TCP_*` options are ignored: smoltcp's sockets keep their own
settings. `SO_REUSEADDR` counts for a UDP `bind` and `SO_REUSEPORT` for a
TCP `listen` ("Listening" below); `getsockopt` answers both. A TCP
socket's `SO_REUSEPORT` is kept by netfs with the conversation, so every
descriptor and process that has the socket sees it (dup, fork, exec and,
with this library, `SCM_RIGHTS`): `reuseport` or `noreuseport` written to
`ctl` sets it, and a read of `ctl` says `reuseport` when it is set. An
accepted connection does not have it, where Linux copies its listener's.
The optional Linux layer maps Linux sockets onto the same `/net` files in
the kernel (`docs/linux-compat.md`, Sockets).

A program that gets a socket by exec reads and writes it as a plain fd.
The library finds it by the fd's name (`/proc/self/fd/N` →
`/net/udp/N/data`) and takes it on from the conversation's state; flags
such as `O_NONBLOCK` are not passed on.

`O_NONBLOCK` is the library's own, kept per fd (the kernel's reads wait),
for sockets as for pipes. A duplicate (`dup`, `dup2`, `fcntl`'s
`F_DUPFD`) takes the flag of the fd it is made from, so a program may make
a socket non-blocking and read a duplicate of it until `EAGAIN` (tokio's
signal pipe). A change after that reaches the one fd it is made on, where
POSIX has it reach every duplicate. `ioctl(FIONBIO)` sets the same flag
with mlibc (newlib has no such request). The test is `unix_dup`
(`user/c/unix_smoke.c`). The flags are a byte per fd, so that threads
changing different fds' never write the same one, and a close clears its
fd's before the kernel closes it, when the number may already be another
thread's (`pthread_nonblock`, `user/c/pthread_smoke.c`).

The library's table of sockets is the process's, shared by its threads
without a lock: `read`, `write` and `close` are also called from signal
handlers and in the child of a `fork`, where a lock that another holds is
never let go. A thread takes an entry with an atomic exchange, fills it in
and only then puts it at the fd's place, so a socket is found whole or not
at all; of threads that use a duplicate for the first time at once, the
first one's entry is the fd's (`sock_publish_adopted`). The test is
`loopback_threads` (`user/c/loopback_smoke.c`). That is the table alone:
calls of several threads on one socket are not serialized.

### Name lookups

libgloss's `getaddrinfo` (`netdb.c`) resolves `localhost` to `127.0.0.1`
and `::1` and a literal address to itself, without a lookup. Anything
else is a DNS query over `/net/udp` to the `dns=` servers of `/net/ndb` in
turn, or QEMU's `10.0.2.3` when there are none. The servers are asked in
turn, up to four times each, a server given 5 s to answer; its answer to a
query, records or none (NXDOMAIN), is final. Of two queries sent together,
one left unanswered a second after the other's answer is sent again, up to
the same four times: a lost AAAA datagram left an `AF_UNSPEC` lookup with
IPv4 alone once (CI #2369). A SERVFAIL or REFUSED is the server's trouble,
not the name's, and so is a datagram refused at its port: the query is sent
again a second later (CI #2388 had one SERVFAIL from the runner's resolver
fail a lookup at once); a lookup no server answered fails with `EAI_AGAIN`,
a name without addresses with `EAI_NONAME`. `MYOS_DNS` in the environment,
`addr!port`, names the server to ask instead of the lease's (a test's own
on the loopback interface).

- `AF_INET` asks for A records, `AF_INET6` for AAAA.
- `AF_UNSPEC` asks for both, but only when the host has a global IPv6
  address, and lists the IPv4 addresses first. QEMU gives the guest IPv6
  whatever the host can reach, and many programs try only the first
  address.

The launcher moves QEMU's DNS to `10.0.2.4`, so the boot tests show that
the lease is followed. mlibc's own resolver (`docs/mlibc.md`) reads
`/etc/hosts`, `/etc/services` and `/etc/resolv.conf`, or else `/net/ndb`'s
first `dns=`.

## UDP

A read of a UDP conversation's `data` returns one datagram; bytes beyond
the reader's buffer are dropped. A write sends one datagram to the
connected peer.

`hdata` carries the same datagrams with a 36-byte header, Plan 9's udp
"headers" layout without the interface address: the remote address, the
local address (16 bytes each, IPv4 as `::ffff:a.b.c.d`), the remote port
and the local port. An all-zeros remote address means the connected peer.
The library's `recvfrom` and `sendto` go through an `hdata` fd it keeps to
itself.

netd answers the library's UDP `ctl` commands, tagged `#<n>`, with
`#<n> ok <local>[ <peer>]` or `#<n> fail <why>`:

| ctl | |
|-----|--|
| `bind a.b.c.d!port[ reuse][ v6only]` | the any address, a local one or an IPv4 broadcast one; port 0 picks a free port. A taken port is `EADDRINUSE` unless both binds asked for `SO_REUSEADDR` |
| `connect a.b.c.d!port` | the peer, the only source datagrams are taken from; binds a port first if none |
| `disconnect` | `connect(AF_UNSPEC)`: no peer, and what bind did not choose is given up |
| `autobind[ ::[ v6only]]` | binds the port a first send would, so `getsockname` knows it |
| `local` | no change: the answer tells a socket taken on after an exec its address |

A datagram to a local port nobody bound gets an ICMP "port unreachable".
The connected socket that sent it gets `ECONNREFUSED` on its next read or
write (`POLLERR`, and `refused` once on a read of `ctl`). `shutdown` is
done in the library: reads return EOF and writes fail with `EPIPE`,
without `SIGPIPE`.

## TCP

### Flow control

Both directions are flow-controlled between netfs and netd, so neither
drops bytes. Received data waits in the smoltcp socket (64 KiB, the
window offered to the peer) until netfs's 32 KiB buffer has room. A
conversation's writers may queue up to 32 KiB in netd; a write with no
room left is refused, and the library waits for `POLLOUT`.

A connection to this host itself (127.0.0.0/8, ::1, a NIC's own address)
has both its ends in netd, on the loopback interface, and ACKs at once:
smoltcp's delayed ACK (10 ms) is off for it (`ack_at_once`). A write
reaches netd in pieces of 2 KiB and the loopback MTU is 65535, so no
segment is a full one, and Nagle's algorithm held each piece until the
ACK of the one before: with that ACK delayed a local stream moved one
send buffer per 10 ms, 1.5 MiB/s. Connections through a NIC keep the
delayed ACK, which halves the ACK frames of a download.

The requests to netd (a clone, a `ctl` command, a send, a close) go
through a ring of 128 in netfs, which netd drains as it reads
`/dev/netd/data`. A burst of sends on a loaded guest fills it faster than
that; a clone, a command or a send that finds it full waits for netd's
next read, 5 s at most, and fails only past that, as with netd gone (a
full ring refused them outright, and `socket()` failed with `EIO`, issue
#574). A close never waits: it is queued for netd's next read instead.

### Conversation indices

netd has 256 conversations (TCP, UDP and ICMP together), as netfs has
slots. The first 128 indices are the ones a `clone` gets, listeners among
them, and netfs gives them out; the other 128 are the accepted
connections', and netd gives those out. No index is both's to give: a
`clone` whose request is still on its way to netd and a connection netd
accepts meanwhile cannot get the same one. A conversation's index
(`/net/tcp/N`) belongs to the processes with an fd on its `data` until the
last of them closes it, so a new connection never lands on an index a
process still holds. That close ends the conversation whichever user's
process makes it: an fd may have been passed to another's.

- When the peer hangs up first, netd keeps the index as a tombstone
  (status `hangup`) until the process closes it.
- A `hangup` written to `ctl` (`shutdown`) ends the conversation, and a
  listener's port is free at once, but the index stays as such a tombstone
  while an fd is open on it.
- When the process closes first, the index is free at once; netd finishes
  the close apart from the table and aborts it after 60 s without an
  answer, as Linux does for an orphaned connection.
- At most 16 sockets wait out TIME-WAIT (10 s); past that the oldest go,
  so a burst of loopback connections does not outgrow netd's heap.
  A SYN to one of them from the same peer port, with a sequence number
  after what the peer sent on it, opens a new connection in its place,
  its sequence numbers above the old one's (`time-wait-reopen`): Linux
  hands a loopback port out again within seconds, and a SYN dropped for
  the TIME-WAIT came again only on the peer's timer (QEMU's after 6 s),
  or never.
- A listener is freed with its socket when its last holder closes it, and
  its unaccepted connections are reset, so a restarted server does not
  share its port with its old listener (one that shared its port on
  purpose, with `SO_REUSEPORT`: "Listening" below).
- A connection that is gone before anyone took it (its listener closed)
  leaves such a tombstone too: `accept` may have opened it already, the
  word of it on its way to netd. netfs gives the index back at once when no
  fd is open on it, and refuses to open it from then on.

### Listening

`listen` writes `announce a.b.c.d!port` to `ctl` and waits for netd's
answer (`listening <port>`, which names the port for port 0):

- a bare `announce port` is any IPv4 address;
- `announce ::!port` is any IPv6 address and IPv4's too;
- `announce ::!port v6only` is IPv6's alone;
- `reuseport` after the address (before `v6only`) is `SO_REUSEPORT`.

The words are set apart by blanks (spaces, tabs). A word after the address
that is not one of the two options fails the command (`bad ctl`) and
nothing listens: a misspelt `v6only` must not listen for IPv4 too.

`bind` takes the any address, 127.0.0.0/8, ::1 or one of the host's own
(`/net/ifaddrs`); another is `EADDRNOTAVAIL`. A port another listener
would take the same connections on is `EADDRINUSE` at `listen` (Linux says
so at `bind`). The `listen-family` patch lets an IPv4 listener and an
IPv6-only one share a port (nginx's `listen 80` beside `listen [::]:80`).

Two listeners share a port when both sockets set `SO_REUSEPORT` before
`listen` and are the same user's (`docs/security.md`; Linux asks for the
same effective uid), so a server can open its new listener before it
closes the old one (`caddy reload`) or have one per worker (nginx's
`listen ... reuseport`), and nobody else can take a share of its
connections. Without
the option on both, or for another user, the second `listen` is
`EADDRINUSE` as before. netfs names the conversation's owner to netd with
the clone; the option travels as `announce ... reuseport`.

- Each connection is one listener's: those that take its address get
  them in turn, a listener on the address itself before one on any, and
  for an IPv4 connection one on `0.0.0.0` before one on `::`, as on Linux
  (`listener_for` in `user/netd/src/main.rs`). The turn is the port's
  own: the next connection goes to the listener that has waited longest
  for one, whatever the other ports take meanwhile.
- When one of them closes, the completed connections it had not accepted
  are reset, as on Linux, those that waited for room in its queue too;
  those not that far (the handshake not done, or done only as the close
  came) go to a listener that is left. The close takes effect when
  netd reads it, up to which the listener has its turns.
- A port netd picks for port 0 is never a shared one.
- TCP only: a UDP `bind` shares a port with `SO_REUSEADDR` (its `bind`
  command, above), not with `SO_REUSEPORT`.

netd offers a connection on the listener's `status`, `accepted N
ADDR!PORT SEQ`; no two offers of any listeners have the same number.
`accept` opens `/net/tcp/L.SEQ` (`L` the listener's number), which puts
the fd on `/net/tcp/N/data`, as opening `clone` does for a new
conversation. That one open is the whole accept. netfs checks the offer,
gives the connection to the opener and tells netd to offer the next one
(`taken SEQ`, which it takes from nobody else) in one step: the open fails
when the listener no longer offers `SEQ` (it was shut down, and `N` may be
another listener's connection by now) or another process has accepted it.
Nothing else opens a connection that waits to be accepted. The kernel has
an fd for the open before netfs hears of it: with none free `accept` is
`EMFILE` and the connection waits for the next one. When its offer went to
another process, `accept` waits for the next one (`EAGAIN` when
non-blocking); once the listener is shut down it is `EINVAL`, as on Linux.
Closing the listener in another thread ends the `accept` with `EBADF`,
where Linux goes on waiting for a connection (the Linux layer too); if its
fd is another file's by then, once that one is ready.

As on Linux, accept returns only completed handshakes. Until then netd
manages a shared queue.

- The queue has 64 places for half-open connections and completed ones waiting
  for queue space. The last eight admit only local ports with fewer than
  two entries each, counting all listeners on the port together. This
  leaves room for SSH when HTTP and HTTPS are busy. Excess connections
  are reset.
- At 16 or more entries, a new half-open connection is refused if two
  unfinished handshakes already share its source IP and local port.
  Clients behind the same NAT share this allowance. Existing entries
  stay in place and completed handshakes stop counting toward it.
- A handshake without the final ACK expires after 15 s. When a pass starts
  with at least 32 entries, netd expires all unfinished handshakes aged
  4 s or more on that pass. Completed connections keep their queue order.
- Two completed connections per listener wait for accept, and up to 32
  more queue in netd, accepted in the order they completed; past that
  they are reset.
- A connection whose peer already closed it is still accepted, with what
  it sent.

Half-open connections do not occupy a conversation index. No
boot test leaves a handshake half-open: QEMU's user networking completes
it itself (issue #480).

### `/net/convs`

`/net/convs` is netd's own table, refreshed once a second. It shows what
the status files cannot: connections still closing after their process
let go, ones not yet accepted, handshakes in progress. A line per index
in use reads `N tcp|udp|icmp [STATE] flags`, then lines starting with `-`
for handshakes (with their age in milliseconds) and orphaned closes. The
flags (`listen`, `peer`, `reuseport`, `held`, `released`, `queue` with a listener's
offered connection, the one behind it and the offer's sequence, `tx`,
`sendq`, `recvq`, ...) are explained where netd writes them
(`user/netd/src/main.rs`).

### `/net/slots`

`/net/slots` is netfs's side: a line per conversation slot in use,
`N tcp|udp|icmp FLAGS status "..." data D tx T owner U`, the flags saying
what the slot waits for from netd (`cloning`: its clone's answer;
`closing`: the hangup that answers its close; `close-pending`: room in the
request ring for that close; `hung-up`: the last close of a socket shut
down; `stale-hangup`: the next hangup is the previous occupant's), and `gen`, which of netd's tables was current when
the slot was taken; the first line counts those tables and the slots
netfs took back. netd frees an index on its holder's close and lists every
other one, held tombstones included, so a slot in use here that two whole
tables since its creation did not list is one nobody can reach any more:
netfs takes it back when a `clone` finds none of its 128 free (issue
#574: with all of them gone, every `socket()` failed with `EIO` while netd
had two conversations). A slot left so among the accepted connections'
needs no taking back: netd gives its index out again as it is. netd
resends its table every 5 s when it did not change, so those generations
advance. The test runner prints how many slots are in use at the end of
every boot, and lists them past a few.

## curl

`ports/curl` builds a trimmed static curl 8.11.1 (`/bin/etc/curl`):
`HTTP_ONLY` with many `CURL_DISABLE_*`, TLS 1.2 and 1.3 through
`ports/libressl` with the Mozilla CA bundle (peer verify on), the socket
library and libgloss's `getaddrinfo`. Its test fetches the launcher's test
server over HTTPS, trusting the test CA alone (`--cacert
/lib/myos-tests/test-ca.pem https://10.0.2.2:8767/hello.txt`,
`docs/testing.md`).

## Build and test

`cargo build` runs these scripts itself when `target/` lacks their
outputs. By hand:

```sh
./toolchain/newlib/build.sh      # socket/inet/netdb/pollselect in libgloss
./scripts/build-c-hello.sh       # builds socket_smoke
./ports/libressl/build.sh
./ports/curl/build.sh
```

`/bin/etc/socket_smoke` connects to the launcher's test web server
(`10.0.2.2:8766`, `docs/testing.md`), sends an HTTP GET of `/hello.txt`,
checks its answer and prints `[ OK ] socket`; `/heap` (`user/heap`) runs
it. The IPv6,
multi-NIC and loopback tests are in `user/c/test.sh` (tag `netfs`).

## Limits

- `getsockname` for a connected TCP socket returns the any address.
- An `AF_INET6` TCP socket passed by exec is taken for an `AF_INET` one.
- UDP: ICMP errors from the network (not loopback) reach no socket; no
  `MSG_PEEK` (issue #454); a zero-length datagram reads as nothing to a
  program reading `data` without the library.
- IPv6: no duplicate address detection, DHCPv6, privacy addresses, second
  prefix per NIC, or use of the advertised MTU and hop limit. Fragmented
  packets are dropped. `sin6_scope_id` is not used for routing. The Linux
  layer has no `IPV6_V6ONLY` (issue #611).
- curl is still a large ELF (~0.6–1.2 MB stripped).

## History

- **One owner per index** (issue #887). netfs gave a `clone` and netd an
  accepted connection the lowest free index of the same 128, each by its
  own table. A connection accepted while another process's `clone` was on
  its way to netd got that clone's index: one of the two read the other's
  hangup (a `connect` refused though its port had a listener) or lost its
  bytes.
- **The last close is anyone's.** netfs passed over the close of a process
  of another user than the conversation's, so as not to end one that had
  got the index of a socket shut down with its fd still open. When that
  close was the last, the peer never read the end and the index was lost.
  Now the index of an open fd is not given out again, and the last close
  counts whoever makes it. An open that failed for want of an fd, or that
  came beside the last close, is told from that close: it ended a
  conversation with an fd open on it. So did the close of an fd opened as
  `/net/tcp/05/data`, which is not a name of conversation 5 any more.
- **An offer is accepted once.** `accept` read `N` from the listener's
  status and opened `/net/tcp/N/data`. With the listener shut down in
  between it opened, and so could end, the connection another listener was
  offered as `N`; two processes accepting from one listener could both get
  the same connection. With no fd free the connection was lost, and
  `taken`, a second step then, could fail or be interrupted after the
  first.
- **Closing connections freed their index** (issue #483). One kept at its
  index while closing pinned it, and was lost when a new clone took it
  (issue #473), leaking netd's memory.
- **Tombstones.** Freeing an index at the peer's hangup let a new
  connection land on an index a process still held (an SSH client got an
  HTTP server's answer).
- **Completed connections kept until accepted** (issue #630). Dropping
  them lost a slow server's requests.
- **Handshakes kept in netd** (issue #480). Handing a connection out at
  the SYN let scanners pin indices and dropbear's unauthenticated slots.
- **`syn-to-connection`.** A retransmitted SYN reached a fresh listener
  and reset the first connection; QEMU retransmits on the host's clock,
  which made this common.
- **`time-wait-reopen`** (issue #656). A SYN to a connection in TIME-WAIT
  was dropped without an answer for the 10 s; the host had handed the
  port of a connection the test had just closed out again, and the
  listen test was one connection short.
