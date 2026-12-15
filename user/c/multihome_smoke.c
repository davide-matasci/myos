/* multihome-smoke: boot-CI guest test for netd's virtual NICs (`/dev/tap`,
 * user/netd/src/nics.rs): a second link beside net0.
 *
 * The parent is the wire: it holds a free NIC's `prog`, brings its link up
 * and answers what netd sends on it as a small router 10.0.9.1 would (DHCP
 * offering 10.0.9.2/24, ARP, UDP echo on port 7, ping). The child checks
 * that netd took the NIC: `/net/ifaddrs` shows it with its lease,
 * `/net/ndb` keeps net0's (the wired link carries the default route), a
 * UDP socket connected to 10.0.9.1 has 10.0.9.2 as its source and gets its
 * datagram echoed, and a ping (`/net/icmp`) to 10.0.9.1 is answered.
 * When the child is done the parent lets go of `prog`, and the NIC
 * leaves `/net/ifaddrs`. Prints [ OK ] multihome.
 *
 * `multihome_smoke reload`: a server's reload under a connection from the
 * link (issue #816). Two listeners share a port (SO_REUSEPORT); the child
 * puts a SYN from 10.0.9.1 on the wire and closes one of them at once,
 * then ends the handshake as the client would (the parent's wire hands it
 * netd's SYN-ACK), and the listener that is left accepts the connection
 * and talks over it (the wire echoes), whichever of the two closed, round
 * after round. netd sees the SYN and the close in one pass of its loop,
 * the frame first: the connection is on the socket of the listener that
 * closes, not yet among the handshakes, and went with it, lost to the
 * reload and unanswered. The handshake ends after the close on purpose:
 * a connection that is whole before it may be in the closing listener's
 * queue, and that one is reset (docs/net.md, "Listening").
 * Prints [ OK ] multihome reload.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

static const unsigned char PEER_MAC[6] = {0x02, 0x00, 0x00, 0x09, 0x00, 0x01};
/* The NIC's own address (`main` sets it). */
static const unsigned char NIC_MAC[6] = {0x02, 0x00, 0x00, 0x09, 0x00, 0x02};
static const unsigned char PEER_IP[4] = {10, 0, 9, 1};
static const unsigned char LEASE_IP[4] = {10, 0, 9, 2};

static int fail(const char *what) {
    printf("[ FAIL ] multihome %s (errno %d)\n", what, errno);
    fflush(stdout); /* the child leaves by _exit */
    return 1;
}

/* Whether `path` holds `needle`. */
static int file_has(const char *path, const char *needle) {
    char text[1024] = {0};
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return 0;
    ssize_t n = read(fd, text, sizeof text - 1);
    close(fd);
    return n > 0 && strstr(text, needle) != NULL;
}

/* Wait up to `ms` for `path` to hold `needle` (or not, `want` 0). */
static int wait_file(const char *path, const char *needle, int want, int ms) {
    for (int t = 0; t < ms; t += 100) {
        if (file_has(path, needle) == want)
            return 1;
        usleep(100000);
    }
    return 0;
}

static unsigned sum16(const unsigned char *p, size_t n, unsigned sum) {
    for (size_t i = 0; i + 1 < n; i += 2)
        sum += (p[i] << 8) | p[i + 1];
    if (n & 1)
        sum += p[n - 1] << 8;
    return sum;
}

static unsigned short fold(unsigned sum) {
    while (sum >> 16)
        sum = (sum & 0xffff) + (sum >> 16);
    return (unsigned short)~sum;
}

static void put16(unsigned char *p, unsigned v) {
    p[0] = v >> 8;
    p[1] = v;
}

static void put32(unsigned char *p, uint32_t v) {
    put16(p, v >> 16);
    put16(p + 2, v & 0xffff);
}

static uint32_t get32(const unsigned char *p) {
    return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
}

/* The Ethernet and IPv4 headers, in `f`, of a frame from the peer to
 * `dst_mac`/`dst_ip` that carries `len` bytes of protocol `proto`. */
static void ip_frame(unsigned char *f, const unsigned char *dst_mac, const unsigned char *dst_ip, int proto,
                     size_t len) {
    memcpy(f, dst_mac, 6);
    memcpy(f + 6, PEER_MAC, 6);
    put16(f + 12, 0x0800);
    unsigned char *ip = f + 14;
    memset(ip, 0, 20);
    ip[0] = 0x45;
    put16(ip + 2, 20 + len);
    ip[8] = 64;
    ip[9] = proto;
    memcpy(ip + 12, PEER_IP, 4);
    memcpy(ip + 16, dst_ip, 4);
    put16(ip + 10, fold(sum16(ip, 20, 0)));
}

/* An IPv4/UDP frame from the peer to `dst_mac`/`dst_ip` in `f`, the UDP
 * payload already at f + 42; its length. */
static size_t udp_frame(unsigned char *f, const unsigned char *dst_mac, const unsigned char *dst_ip,
                        unsigned sport, unsigned dport, size_t len) {
    ip_frame(f, dst_mac, dst_ip, 17, 8 + len);
    unsigned char *ip = f + 14, *udp = f + 34;
    put16(udp, sport);
    put16(udp + 2, dport);
    put16(udp + 4, 8 + len);
    put16(udp + 6, 0);
    unsigned pseudo = sum16(ip + 12, 8, 17 + 8 + len);
    unsigned short c = fold(sum16(udp, 8 + len, pseudo));
    put16(udp + 6, c ? c : 0xffff);
    return 42 + len;
}

enum { TCP_FIN = 1, TCP_SYN = 2, TCP_RST = 4, TCP_PSH = 8, TCP_ACK = 16 };

/* A TCP segment from the peer's port `sport` to the lease's `dport` in
 * `f`, for the NIC at `dst_mac`, its `len` bytes already at f + 54; the
 * frame's length. */
static size_t tcp_frame(unsigned char *f, const unsigned char *dst_mac, unsigned sport, unsigned dport,
                        uint32_t seq, uint32_t ack, int flags, size_t len) {
    ip_frame(f, dst_mac, LEASE_IP, 6, 20 + len);
    unsigned char *ip = f + 14, *tcp = f + 34;
    put16(tcp, sport);
    put16(tcp + 2, dport);
    put32(tcp + 4, seq);
    put32(tcp + 8, ack);
    tcp[12] = 5 << 4;
    tcp[13] = flags;
    put16(tcp + 14, 4096); /* its window */
    put32(tcp + 16, 0);
    put16(tcp + 16, fold(sum16(tcp, 20 + len, sum16(ip + 12, 8, 6 + 20 + len))));
    return 54 + len;
}

/* The DHCP reply (`type` 2 offer, 5 ack) to request `req` (its BOOTP part). */
static size_t dhcp_reply(unsigned char *f, const unsigned char *req, int type) {
    static const unsigned char bcast[6] = {0xff, 0xff, 0xff, 0xff, 0xff, 0xff};
    static const unsigned char bcast_ip[4] = {255, 255, 255, 255};
    unsigned char *b = f + 42;
    memset(b, 0, 240);
    b[0] = 2; /* BOOTREPLY */
    b[1] = 1;
    b[2] = 6;
    memcpy(b + 4, req + 4, 4);   /* xid */
    memcpy(b + 16, LEASE_IP, 4); /* yiaddr */
    memcpy(b + 28, req + 28, 16); /* chaddr */
    static const unsigned char magic[4] = {99, 130, 83, 99};
    memcpy(b + 236, magic, 4);
    unsigned char *o = b + 240;
    *o++ = 53, *o++ = 1, *o++ = type;
    *o++ = 54, *o++ = 4, memcpy(o, PEER_IP, 4), o += 4;
    *o++ = 51, *o++ = 4, *o++ = 0, *o++ = 0, *o++ = 0x0e, *o++ = 0x10;
    *o++ = 1, *o++ = 4, *o++ = 255, *o++ = 255, *o++ = 255, *o++ = 0;
    *o++ = 3, *o++ = 4, memcpy(o, PEER_IP, 4), o += 4;
    *o++ = 255;
    return udp_frame(f, bcast, bcast_ip, 67, 68, o - b);
}

/* The DHCP message type of a BOOTP request, 0 for none. */
static int dhcp_type(const unsigned char *b, size_t n) {
    for (size_t i = 240; i + 2 < n && b[i] != 255;) {
        if (b[i] == 0) {
            i++;
            continue;
        }
        if (b[i] == 53)
            return b[i + 2];
        i += 2 + b[i + 1];
    }
    return 0;
}

/* What the wire answered, for the report when the checks fail. */
static int n_arp, n_discover, n_request, n_echo, n_ping, n_synack, n_data, n_fin, n_rst;

/* The last TCP segments netd sent, for the same report: each one's ports,
 * flags, numbers and length. */
static struct seg {
    unsigned from, to, flags, len;
    uint32_t seq, ack;
} segs[16];
static unsigned n_segs;

/* `reload`: where the wire passes the SYN-ACKs to the child (-1: nowhere),
 * and what it writes there for each. */
static int synack_to = -1;
struct synack {
    unsigned port;
    uint32_t seq, ack;
};

/* Print `path` under a heading. */
static void show(const char *path) {
    char text[1024] = {0};
    int fd = open(path, O_RDONLY);
    ssize_t got = fd < 0 ? -1 : read(fd, text, sizeof text - 1);
    if (fd >= 0)
        close(fd);
    printf("--- %s (%zd bytes)\n%s", path, got, got > 0 ? text : "");
    if (got > 0 && text[got - 1] != '\n')
        printf("\n");
}

/* Answer a frame netd sent, when it asks for an answer. */
static void answer(int prog, const unsigned char *f, size_t n) {
    unsigned char out[600];
    size_t len = 0;
    unsigned type = n >= 14 ? (f[12] << 8) | f[13] : 0;
    if (type == 0x0806 && n >= 42 && f[21] == 1 && !memcmp(f + 38, PEER_IP, 4)) {
        /* ARP who-has 10.0.9.1. */
        n_arp++;
        memcpy(out, f + 6, 6);
        memcpy(out + 6, PEER_MAC, 6);
        memcpy(out + 12, f + 12, 8);
        out[20] = 0;
        out[21] = 2;
        memcpy(out + 22, PEER_MAC, 6);
        memcpy(out + 28, PEER_IP, 4);
        memcpy(out + 32, f + 22, 10);
        len = 42;
    } else if (type == 0x0800 && n >= 42 && f[23] == 17) {
        const unsigned char *udp = f + 14 + (f[14] & 15) * 4;
        unsigned dport = (udp[2] << 8) | udp[3], ulen = (udp[4] << 8) | udp[5];
        const unsigned char *payload = udp + 8;
        if (ulen < 8 || payload + ulen - 8 > f + n)
            return;
        size_t plen = ulen - 8;
        if (dport == 67 && plen >= 240) {
            int t = dhcp_type(payload, plen);
            if (t == 1 || t == 3) /* discover, request */
                len = dhcp_reply(out, payload, t == 1 ? 2 : 5);
            if (t == 1)
                n_discover++;
            else if (t == 3)
                n_request++;
        } else if (dport == 7 && !memcmp(f + 30, PEER_IP, 4) && plen <= 500) {
            n_echo++;
            memcpy(out + 42, payload, plen);
            len = udp_frame(out, f + 6, f + 26, 7, (udp[0] << 8) | udp[1], plen);
        }
    } else if (type == 0x0800 && n >= 42 && n <= sizeof out && f[14] == 0x45 && f[23] == 1 && f[34] == 8 &&
               !memcmp(f + 30, PEER_IP, 4)) {
        /* An echo request to 10.0.9.1: the same packet back, as a reply. */
        n_ping++;
        memcpy(out, f + 6, 6);
        memcpy(out + 6, PEER_MAC, 6);
        memcpy(out + 12, f + 12, n - 12);
        memcpy(out + 26, PEER_IP, 4);
        memcpy(out + 30, f + 26, 4);
        out[24] = out[25] = 0;
        put16(out + 24, fold(sum16(out + 14, 20, 0)));
        size_t icmp_len = ((f[16] << 8) | f[17]) - 20; /* smoltcp: no IP options */
        if (icmp_len > n - 34)
            return;
        out[34] = 0;
        out[36] = out[37] = 0;
        put16(out + 36, fold(sum16(out + 34, icmp_len, 0)));
        len = n;
    } else if (type == 0x0800 && n >= 54 && f[14] == 0x45 && f[23] == 6 && !memcmp(f + 30, PEER_IP, 4)) {
        /* A TCP segment to 10.0.9.1, the client of `reload`'s connections:
         * what it needs of one, with no state (what the wire sends next is
         * what the segment acknowledged). */
        const unsigned char *tcp = f + 34;
        size_t total = (f[16] << 8) | f[17], off = (tcp[12] >> 4) * 4;
        if (total > n - 14 || 20 + off > total)
            return;
        size_t plen = total - 20 - off;
        unsigned from = (tcp[0] << 8) | tcp[1], to = (tcp[2] << 8) | tcp[3];
        uint32_t seq = get32(tcp + 4), ack = get32(tcp + 8);
        int flags = tcp[13];
        segs[n_segs++ % 16] = (struct seg){from, to, flags, plen, seq, ack};
        if (flags & TCP_RST) {
            n_rst++;
        } else if ((flags & (TCP_SYN | TCP_ACK)) == (TCP_SYN | TCP_ACK)) {
            /* The answer to the SYN: the child's, which says the
             * handshake's last word when its listener has closed. */
            n_synack++;
            struct synack sa = {to, seq, ack};
            if (synack_to >= 0)
                write(synack_to, &sa, sizeof sa);
        } else if (flags & TCP_FIN) {
            /* Its close: a reset, and both ends are done. */
            n_fin++;
            len = tcp_frame(out, f + 6, to, from, ack, seq + plen + 1, TCP_RST | TCP_ACK, 0);
        } else if (plen && plen <= 500) {
            /* Its bytes: the same back. */
            n_data++;
            memcpy(out + 54, tcp + off, plen);
            len = tcp_frame(out, f + 6, to, from, ack, seq + plen, TCP_PSH | TCP_ACK, plen);
        }
    }
    if (len)
        write(prog, out, len);
}

/* The checks, in the child, while the parent is the wire. */
static int check(const char *name) {
    char line[64];
    snprintf(line, sizeof line, "%s 10.0.9.2 255.255.255.0 up", name);
    if (!wait_file("/net/ifaddrs", line, 1, 15000))
        return fail("no lease on the virtual NIC");
    if (file_has("/net/ndb", "ip=10.0.9.2"))
        return fail("the virtual NIC took the default route");

    int s = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in peer = {.sin_family = AF_INET, .sin_port = htons(7)};
    memcpy(&peer.sin_addr, PEER_IP, 4);
    if (s < 0 || connect(s, (struct sockaddr *)&peer, sizeof peer) < 0)
        return fail("connect to 10.0.9.1");
    struct sockaddr_in me;
    socklen_t me_len = sizeof me;
    if (getsockname(s, (struct sockaddr *)&me, &me_len) < 0 || memcmp(&me.sin_addr, LEASE_IP, 4))
        return fail("source address is not the virtual NIC's");
    char got[32] = {0};
    for (int tries = 0; tries < 5; tries++) {
        if (send(s, "multihome", 9, 0) != 9)
            return fail("send");
        struct pollfd p = {.fd = s, .events = POLLIN};
        if (poll(&p, 1, 1000) == 1 && recv(s, got, sizeof got, 0) == 9)
            break;
    }
    if (memcmp(got, "multihome", 9))
        return fail("no echo from 10.0.9.1");
    close(s);
    /* An ICMP socket's source names its NIC too. */
    pid_t ping = fork();
    if (ping == 0) {
        execl("/bin/custom/ping", "ping", "10.0.9.1", (char *)NULL);
        _exit(127);
    }
    int st = 0;
    if (ping < 0 || waitpid(ping, &st, 0) != ping || !WIFEXITED(st) || WEXITSTATUS(st) != 0)
        return fail("no answer to a ping of 10.0.9.1");
    return 0;
}

/* `reload`: the port the listeners share, the wire's first source port
 * (one a round), and the rounds: the first keeps both listeners, the
 * others close one and the other in turn (whose socket netd's stack gives
 * the SYN is not the test's to know). */
#define RELOAD_PORT 7720 /* and the next */
#define RELOAD_FROM 40000
#define RELOAD_ROUNDS 9

/* A listener on `port` of every address, sharing it; -1 for none. */
static int reload_listener(unsigned port) {
    struct sockaddr_in any = {.sin_family = AF_INET, .sin_port = htons(port)};
    int one = 1;
    int l = socket(AF_INET, SOCK_STREAM, 0);
    if (l >= 0 && (setsockopt(l, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0 ||
                   bind(l, (struct sockaddr *)&any, sizeof any) < 0 || listen(l, 4) < 0)) {
        close(l);
        return -1;
    }
    return l;
}

/* `reload`'s checks, in the child, while the parent is the wire; the SYNs
 * and the ACKs that end the handshakes go out through `prog`, the
 * parent's fd, and netd's SYN-ACKs come from the parent through `synacks`. */
static int reload(const char *name, int prog, int synacks) {
    char line[64];
    snprintf(line, sizeof line, "%s 10.0.9.2 255.255.255.0 up", name);
    if (!wait_file("/net/ifaddrs", line, 1, 15000))
        return fail("no lease on the virtual NIC");
    for (int r = 0; r < RELOAD_ROUNDS; r++) {
        int l[2];
        l[0] = reload_listener(RELOAD_PORT);
        l[1] = reload_listener(RELOAD_PORT);
        if (l[0] < 0 || l[1] < 0)
            return fail("reload: two listeners on one port");
        int gone = r == 0 ? -1 : r & 1;
        unsigned char syn[54];
        size_t len = tcp_frame(syn, NIC_MAC, RELOAD_FROM + r, RELOAD_PORT, 1000 * (r + 1), 0, TCP_SYN, 0);
        /* Back to back: netd finds both when it next looks. */
        if (write(prog, syn, len) != (ssize_t)len)
            return fail("reload: a SYN on the wire");
        if (gone >= 0)
            close(l[gone]);
        /* netd takes its requests in order and answers a listen: once
         * this one is back the close is done there too, with the
         * connection no further than its SYN. */
        int after = reload_listener(RELOAD_PORT + 1);
        if (after < 0)
            return fail("reload: a listener on the next port");
        close(after);
        struct synack sa = {0};
        struct pollfd pa = {.fd = synacks, .events = POLLIN};
        while (sa.port != (unsigned)RELOAD_FROM + r)
            if (poll(&pa, 1, 5000) != 1 || read(synacks, &sa, sizeof sa) != sizeof sa)
                return fail(gone < 0 ? "reload: no answer to a SYN from the wire"
                                     : "reload: no answer to the SYN once a listener closed");
        len = tcp_frame(syn, NIC_MAC, RELOAD_FROM + r, RELOAD_PORT, sa.ack, sa.seq + 1, TCP_ACK, 0);
        if (write(prog, syn, len) != (ssize_t)len)
            return fail("reload: the handshake's ACK on the wire");
        struct pollfd p[2];
        int np = 0;
        for (int k = 0; k < 2; k++)
            if (k != gone)
                p[np++] = (struct pollfd){.fd = l[k], .events = POLLIN};
        if (poll(p, np, 5000) <= 0)
            return fail(gone < 0 ? "reload: no connection from the wire"
                                 : "reload: the connection went with the listener that closed");
        int s = accept(p[(p[0].revents & POLLIN) ? 0 : np - 1].fd, NULL, NULL);
        struct sockaddr_in from;
        socklen_t from_len = sizeof from;
        if (s < 0 || getpeername(s, (struct sockaddr *)&from, &from_len) < 0 ||
            memcmp(&from.sin_addr, PEER_IP, 4) || from.sin_port != htons(RELOAD_FROM + r))
            return fail("reload: the connection accepted is not the wire's");
        char got[8];
        struct pollfd ps = {.fd = s, .events = POLLIN};
        if (write(s, "hi", 2) != 2 || poll(&ps, 1, 5000) != 1 || read(s, got, sizeof got) != 2 || memcmp(got, "hi", 2))
            return fail("reload: no echo over the connection");
        close(s);
        for (int k = 0; k < np; k++)
            close(p[k].fd);
    }
    return 0;
}

int main(int argc, char **argv) {
    int reloading = argc > 1 && !strcmp(argv[1], "reload");
    char path[64], name[8];
    int n, prog = -1;
    for (n = 0; n < 4 && prog < 0; n++) {
        snprintf(path, sizeof path, "/dev/tap/%d/prog", n);
        prog = open(path, O_RDWR);
    }
    if (prog < 0)
        return fail("no free NIC");
    n--;
    snprintf(name, sizeof name, "tap%d", n);
    snprintf(path, sizeof path, "/dev/tap/%d/ctl", n);
    int ctl = open(path, O_RDWR);
    const char *mac = "mac 02:00:00:09:00:02";
    if (ctl < 0 || write(ctl, mac, strlen(mac)) < 0)
        return fail("set the NIC's address");
    /* A run that failed left without waiting for netd to let go of its
     * NIC (it looks once a second): the lease the checks wait for must be
     * this run's, so that one goes first (`reload` sent its SYN to a NIC
     * netd had yet to take again). */
    char line[16];
    snprintf(line, sizeof line, "%s ", name);
    if (!wait_file("/net/ifaddrs", line, 0, 5000))
        return fail("an earlier run's NIC is still in /net/ifaddrs");
    if (write(ctl, "up", 2) != 2)
        return fail("bring the link up");

    int synacks[2] = {-1, -1};
    if (reloading && pipe(synacks) < 0)
        return fail("pipe");
    pid_t child = fork();
    if (child < 0)
        return fail("fork");
    if (child == 0)
        _exit(reloading ? reload(name, prog, synacks[0]) : check(name));
    synack_to = synacks[1];

    int status = 0;
    for (;;) {
        struct pollfd p = {.fd = prog, .events = POLLIN};
        if (poll(&p, 1, 100) == 1) {
            unsigned char f[2048];
            ssize_t got = read(prog, f, sizeof f);
            if (got > 0)
                answer(prog, f, got);
        }
        if (waitpid(child, &status, WNOHANG) == child)
            break;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        /* What the wire saw and what netd shows, for issue #649's "no
         * lease": which exchange stopped, and where. */
        printf("wire: %d arp, %d discover, %d request, %d echo, %d ping answered\n", n_arp, n_discover, n_request,
               n_echo, n_ping);
        if (reloading) {
            printf("wire: %d SYN-ACK, %d segments of data and %d FIN answered, %d resets\n", n_synack, n_data, n_fin,
                   n_rst);
            for (unsigned i = n_segs > 16 ? n_segs - 16 : 0; i < n_segs; i++) {
                struct seg *g = &segs[i % 16];
                printf("wire: %u to %u flags %#x seq %u ack %u, %u bytes\n", g->from, g->to, g->flags,
                       (unsigned)g->seq, (unsigned)g->ack, g->len);
            }
        }
        show("/net/ifaddrs");
        show("/net/ndb");
        show(path);
        return 1;
    }

    close(ctl);
    close(prog);
    if (!wait_file("/net/ifaddrs", line, 0, 5000))
        return fail("the NIC outlived its program in /net/ifaddrs");
    printf("[ OK ] multihome%s\n", reloading ? " reload" : "");
    return 0;
}
