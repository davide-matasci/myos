/* loopback-smoke: boot-CI guest test for netd's loopback interface, UDP
 * and the interface list.
 *
 * getifaddrs lists lo (127.0.0.1, IFF_LOOPBACK) and net0 with an address,
 * if_nametoindex/if_indextoname agree with it. UDP over 127.0.0.1: bind to
 * port 0 picks one (getsockname), datagrams both ways with their source
 * (recvfrom), a second bind of a taken port fails, connect and unconnect
 * (AF_UNSPEC), a datagram to a port nobody bound refuses the next send
 * (ECONNREFUSED), the host's own address is local too. TCP: a listener
 * accepts a connection to 127.0.0.1 and both ends talk (a MSG_PEEK first,
 * which leaves the bytes for the read); one bound to
 * 127.0.0.1 has that address (getsockname), accepts there and refuses a
 * connection to the host's address, and an address not the host's is not
 * bindable (EADDRNOTAVAIL); one bound to port 0 listens on a free one,
 * which getsockname names and a connection reaches. A connection whose
 * peer hung up keeps its
 * conversation: the next connection accepted, on another listener, is
 * not seen on the old socket. An unconnected UDP
 * socket passed by exec: the new program reads a bare datagram with
 * read(), then uses the fd as the socket it is (getsockname, sendto,
 * recvfrom). Prints [ OK ] loopback.
 *
 * `loopback_smoke burst`: BURST short TCP connections back to back, the
 * client closing first, then one more that talks: each leaves its client
 * socket in TIME-WAIT, buffers and all, and netd used to keep them all
 * until its heap ran out (it died of it, every socket call after it
 * waiting). Prints [ OK ] loopback burst.
 *
 * `loopback_smoke signals`: a TCP sender under a stream of caught signals
 * (no SA_RESTART), resending what a write reported interrupted, as dropbear
 * does; the reader gets every byte once, in order. netfs used to mark a
 * send interrupted and still queue it, so the kernel reported EINTR for
 * bytes that had gone out and the sender sent them again (dbclient's
 * "Integrity error (bad packet size)" on a duplicated packet). Prints
 * [ OK ] loopback signals.
 *
 * `loopback_smoke owner USER PASSWORD` (with a policy that has USER, the
 * sec tests'): a connection's bytes are its user's alone. A child that
 * becomes USER keeps the fd of a connection this user made, with bytes
 * waiting in it, and reads nothing from it; they are still there for
 * their owner. netfs checked the owner where a conversation is written,
 * polled and closed, and not where it is read, so an fd held on a
 * conversation whose slot the next `clone` gave to another user read that
 * user's bytes. And a socket ends with its last fd, whoever closes that:
 * a child that became USER closes, after this process did, a connecting
 * socket, an accepted one and an AF_UNIX one, and the peer of each reads
 * the end. netfs passed over the close of another user, and the
 * conversation stayed for good. Prints [ OK ] loopback owner.
 *
 * `loopback_smoke reuseport`: two TCP listeners on one port (issue #816).
 * The second listen fails with EADDRINUSE unless both sockets set
 * SO_REUSEPORT; with it on both, both listen, the connections go to one
 * and the other in turn, whatever another port takes between them (a
 * connection to one each time: netd counted every port's in one turn, and
 * the same listener of the two got them all), and once one of them
 * closes, a connection it was offered and had not accepted is reset and
 * the next ones are the other's (a server's reload: its new listener is
 * up before the old one closes); so are those that waited for room in its
 * queue. The option is the socket's, whichever of its descriptors sets it
 * and whichever process has them (dup, fork, exec, SCM_RIGHTS), never that
 * of an earlier socket with its number, and SOL_SOCKET's alone. Of
 * listeners on 127.0.0.1, 0.0.0.0 and `::` that share a port, an IPv4
 * connection is the most specific one's.
 * And the words of netd's `announce`, as `listen` writes them to a
 * conversation's ctl: a word that is not an option fails it (passed over,
 * a misspelt `v6only` would listen for IPv4 too), any blank sets them
 * apart, and `reuseport v6only` together are both in force.
 * Prints [ OK ] loopback reuseport.
 *
 * `loopback_smoke reuseport USER PASSWORD` (the sec tests' policy again):
 * the port is shared among one user's listeners alone. A child that
 * becomes USER listens on a port of its own, and not, SO_REUSEPORT or
 * not, on the one this user's listener shares. Prints [ OK ] loopback
 * reuseport owner.
 *
 * `loopback_smoke threads`: the library's table of sockets with several
 * threads in it (issue #824). Sockets made at the same moment are each in
 * it: a read of one that is non-blocking and empty is EAGAIN (two threads
 * used to take one entry, and the read of the socket that lost it was a
 * null pointer's). A duplicate that threads use for the first time at the
 * same moment is in it once: after its close, a file with its number is no
 * socket. Prints [ OK ] loopback threads.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <signal.h>
#include <sys/myos_extra.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define TCP_PORT 7701
#define CLOSED_PORT 7702
#define BOUND_PORT 7703
#define HUNG_PORT 7704
#define NEXT_PORT 7705
#define BURST_PORT 7706
#define SIGNALS_PORT 7707
#define OWNER_PORT 7708
#define REUSE_PORT 7709
#define REUSE_PLAIN_PORT 7710
/* 7711 to 7714 are ipv6_smoke's. */
#define REUSE_USER_PORT 7715
#define REUSE_RANK_PORT 7718
#define WORDS_PORT "7716"
#define WORDS_BOTH_PORT "7717"
/* `reuseport`: connections made while two listeners share the port. */
#define REUSE_CONNS 8
/* More than netd's heap held in TIME-WAIT (about 165). */
#define BURST 200
/* `signals`: this many writes, small and large in turn (a large one goes
 * to netfs in several messages). */
#define SIGNALS_WRITES 300
#define SIGNALS_SMALL 100
#define SIGNALS_LARGE 4100
#define SIGNALS_TOTAL ((long)SIGNALS_WRITES / 2 * (SIGNALS_SMALL + SIGNALS_LARGE))
/* `threads`: so many at once, each with so many sockets a round. */
#define THREADS 4
#define THREAD_SOCKS 6
#define THREAD_ROUNDS 150
#define THREAD_DUPS 30

static int fail(const char *what) {
    printf("[ FAIL ] loopback %s (errno %d)\n", what, errno);
    return 1;
}

static struct sockaddr_in addr_of(in_addr_t a, unsigned short port) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = a;
    sin.sin_port = htons(port);
    return sin;
}

static int local_of(int fd, struct sockaddr_in *sin) {
    socklen_t len = sizeof *sin;
    return getsockname(fd, (struct sockaddr *)sin, &len);
}

/* The next datagram on `fd` (blocking) is `want`, from `from`. */
static int recv_is(int fd, const char *want, const struct sockaddr_in *from) {
    char buf[32];
    struct sockaddr_in src;
    socklen_t len = sizeof src;
    ssize_t n = recvfrom(fd, buf, sizeof buf, 0, (struct sockaddr *)&src, &len);
    return n == (ssize_t)strlen(want) && memcmp(buf, want, (size_t)n) == 0
        && src.sin_addr.s_addr == from->sin_addr.s_addr && src.sin_port == from->sin_port;
}

static int interfaces(in_addr_t *own) {
    struct ifaddrs *ifa;
    struct ifaddrs *i;
    char name[IF_NAMESIZE];
    int lo = 0;
    if (getifaddrs(&ifa) < 0) {
        return fail("getifaddrs");
    }
    *own = 0;
    for (i = ifa; i != NULL; i = i->ifa_next) {
        const struct sockaddr_in *a = (const struct sockaddr_in *)i->ifa_addr;
        if (a == NULL || a->sin_family != AF_INET) {
            continue;
        }
        if (strcmp(i->ifa_name, "lo") == 0 && a->sin_addr.s_addr == htonl(INADDR_LOOPBACK)
            && (i->ifa_flags & IFF_LOOPBACK)) {
            lo = 1;
        }
        if (strcmp(i->ifa_name, "net0") == 0 && (i->ifa_flags & IFF_UP)) {
            *own = a->sin_addr.s_addr;
        }
    }
    freeifaddrs(ifa);
    if (!lo || *own == 0) {
        return fail("getifaddrs: no lo or net0 address");
    }
    if (if_nametoindex("lo") != 1 || if_indextoname(2, name) == NULL
        || strcmp(name, "net0") != 0 || if_nametoindex("eth9") != 0) {
        return fail("if_nametoindex");
    }
    return 0;
}

static int udp(in_addr_t own) {
    struct sockaddr_in loopback = addr_of(htonl(INADDR_LOOPBACK), 0);
    struct sockaddr_in any = addr_of(htonl(INADDR_ANY), 0);
    struct sockaddr_in a_addr;
    struct sockaddr_in b_addr;
    struct sockaddr_in to;
    struct sockaddr_in unspec;
    socklen_t len;
    int a = socket(AF_INET, SOCK_DGRAM, 0);
    int b = socket(AF_INET, SOCK_DGRAM, 0);
    int c = socket(AF_INET, SOCK_DGRAM, 0);
    int d = socket(AF_INET, SOCK_DGRAM, 0);
    char x = 'x';
    int i;
    if (a < 0 || b < 0 || c < 0 || d < 0) {
        return fail("udp socket");
    }
    if (bind(a, (struct sockaddr *)&loopback, sizeof loopback) < 0 || local_of(a, &a_addr) < 0
        || a_addr.sin_addr.s_addr != htonl(INADDR_LOOPBACK) || a_addr.sin_port == 0) {
        return fail("udp bind 127.0.0.1:0");
    }
    /* b's first send binds it a port. */
    if (sendto(b, "ping", 4, 0, (struct sockaddr *)&a_addr, sizeof a_addr) != 4
        || local_of(b, &b_addr) < 0 || b_addr.sin_port == 0) {
        return fail("udp sendto");
    }
    b_addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (!recv_is(a, "ping", &b_addr)) {
        return fail("udp recvfrom ping");
    }
    if (sendto(a, "pong", 4, 0, (struct sockaddr *)&b_addr, sizeof b_addr) != 4
        || !recv_is(b, "pong", &a_addr)) {
        return fail("udp pong");
    }
    /* Taken unless both ask for SO_REUSEADDR. */
    errno = 0;
    if (bind(c, (struct sockaddr *)&a_addr, sizeof a_addr) == 0 || errno != EADDRINUSE) {
        return fail("udp bind of a taken port");
    }
    /* Connected: send() to the peer; unconnected again: no peer. */
    if (connect(b, (struct sockaddr *)&a_addr, sizeof a_addr) < 0 || send(b, "conn", 4, 0) != 4
        || !recv_is(a, "conn", &b_addr)) {
        return fail("udp connect");
    }
    memset(&unspec, 0, sizeof unspec);
    unspec.sin_family = AF_UNSPEC;
    len = sizeof to;
    if (connect(b, (struct sockaddr *)&unspec, sizeof unspec) < 0
        || getpeername(b, (struct sockaddr *)&to, &len) == 0 || errno != ENOTCONN) {
        return fail("udp unconnect");
    }
    /* Nobody on that port: ICMP port unreachable, the next send fails. */
    to = addr_of(htonl(INADDR_LOOPBACK), CLOSED_PORT);
    if (connect(c, (struct sockaddr *)&to, sizeof to) < 0 || send(c, &x, 1, 0) != 1) {
        return fail("udp send to a closed port");
    }
    usleep(200 * 1000);
    errno = 0;
    if (send(c, &x, 1, 0) >= 0 || errno != ECONNREFUSED) {
        return fail("udp: no ECONNREFUSED");
    }
    /* The host's own address is local too (b's unconnect gave up the
     * port its first send bound: this send binds another). */
    if (bind(d, (struct sockaddr *)&any, sizeof any) < 0 || local_of(d, &to) < 0) {
        return fail("udp bind 0.0.0.0:0");
    }
    to.sin_addr.s_addr = own;
    if (sendto(b, "own", 3, 0, (struct sockaddr *)&to, sizeof to) != 3
        || local_of(b, &b_addr) < 0) {
        return fail("udp sendto the own address");
    }
    b_addr.sin_addr.s_addr = own;
    if (!recv_is(d, "own", &b_addr)) {
        return fail("udp from the own address");
    }
    /* A datagram sent right before its socket's close still arrives: netd
     * removed the socket at the close, the datagram still queued in it,
     * when the send and the close reached it in one batch (issue #679). */
    for (i = 0; i < 20; i++) {
        int e = socket(AF_INET, SOCK_DGRAM, 0);
        if (e < 0 || sendto(e, "bye", 3, 0, (struct sockaddr *)&a_addr, sizeof a_addr) != 3) {
            return fail("udp send before close");
        }
        close(e);
    }
    for (i = 0; i < 20; i++) {
        struct pollfd p = { a, POLLIN, 0 };
        char buf[8];
        if (poll(&p, 1, 2000) != 1 || recv(a, buf, sizeof buf, 0) != 3 || memcmp(buf, "bye", 3) != 0) {
            printf("[ FAIL ] udp: %d of 20 datagrams sent right before their socket's close arrived\n", i);
            return 1;
        }
    }
    close(a);
    close(b);
    close(c);
    close(d);
    return 0;
}

static int tcp(void) {
    struct sockaddr_in any = addr_of(htonl(INADDR_ANY), TCP_PORT);
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), TCP_PORT);
    char buf[8];
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    int s;
    if (l < 0 || c < 0 || bind(l, (struct sockaddr *)&any, sizeof any) < 0 || listen(l, 4) < 0) {
        return fail("tcp listen");
    }
    if (connect(c, (struct sockaddr *)&to, sizeof to) < 0) {
        return fail("tcp connect 127.0.0.1");
    }
    s = accept(l, NULL, NULL);
    if (s < 0) {
        return fail("tcp accept");
    }
    if (write(c, "hi", 2) != 2) {
        return fail("tcp write");
    }
    /* MSG_PEEK leaves the bytes for the next read. */
    if (recv(s, buf, sizeof buf, MSG_PEEK) != 2 || memcmp(buf, "hi", 2) != 0) {
        return fail("tcp peek");
    }
    if (read(s, buf, sizeof buf) != 2 || memcmp(buf, "hi", 2) != 0
        || write(s, "yo", 2) != 2 || read(c, buf, sizeof buf) != 2 || memcmp(buf, "yo", 2) != 0) {
        return fail("tcp exchange");
    }
    close(c);
    close(s);
    close(l);
    return 0;
}

/* A connection whose peer hung up keeps its conversation until this end
 * closes it: the next connection accepted, on another listener, must not
 * show up on the old socket (netd used to free the index at the hangup and
 * hand it to the next connection while this end still read and wrote it). */
static int tcp_hungup(void) {
    struct sockaddr_in any1 = addr_of(htonl(INADDR_ANY), HUNG_PORT);
    struct sockaddr_in any2 = addr_of(htonl(INADDR_ANY), NEXT_PORT);
    struct sockaddr_in to1 = addr_of(htonl(INADDR_LOOPBACK), HUNG_PORT);
    struct sockaddr_in to2 = addr_of(htonl(INADDR_LOOPBACK), NEXT_PORT);
    struct timeval tv = {1, 0};
    char buf[8];
    int l1 = socket(AF_INET, SOCK_STREAM, 0);
    int l2 = socket(AF_INET, SOCK_STREAM, 0);
    int c1 = socket(AF_INET, SOCK_STREAM, 0);
    int c2 = socket(AF_INET, SOCK_STREAM, 0);
    int s1;
    int s2;
    if (l1 < 0 || l2 < 0 || c1 < 0 || c2 < 0
        || bind(l1, (struct sockaddr *)&any1, sizeof any1) < 0 || listen(l1, 4) < 0
        || bind(l2, (struct sockaddr *)&any2, sizeof any2) < 0 || listen(l2, 4) < 0) {
        return fail("tcp hungup listen");
    }
    if (connect(c1, (struct sockaddr *)&to1, sizeof to1) < 0 || (s1 = accept(l1, NULL, NULL)) < 0) {
        return fail("tcp hungup accept");
    }
    /* The peer hangs up; netd closes the socket within a few ticks. */
    close(c1);
    select(0, NULL, NULL, NULL, &tv);
    if (connect(c2, (struct sockaddr *)&to2, sizeof to2) < 0 || (s2 = accept(l2, NULL, NULL)) < 0) {
        return fail("tcp hungup next accept");
    }
    if (write(c2, "new", 3) != 3 || write(s2, "ok", 2) != 2) {
        return fail("tcp hungup next write");
    }
    /* The old socket: end of file, nothing of the new connection; what is
     * written to it goes nowhere (netd dropped its socket at the hangup),
     * not to the new connection's peer. */
    if (read(s1, buf, sizeof buf) > 0) {
        return fail("tcp hungup read");
    }
    (void)write(s1, "old", 3);
    if (read(c2, buf, sizeof buf) != 2 || memcmp(buf, "ok", 2) != 0) {
        return fail("tcp hungup next read");
    }
    if (read(s2, buf, sizeof buf) != 3 || memcmp(buf, "new", 3) != 0) {
        return fail("tcp hungup next data");
    }
    close(s1);
    close(c2);
    close(s2);
    close(l1);
    close(l2);
    return 0;
}

/* A listener on 127.0.0.1 only: not on `own`, the host's address. */
static int tcp_bound(in_addr_t own) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), BOUND_PORT);
    struct sockaddr_in host = addr_of(own, BOUND_PORT);
    struct sockaddr_in other = addr_of(inet_addr("192.0.2.1"), BOUND_PORT);
    struct sockaddr_in got;
    char buf[8];
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    int d = socket(AF_INET, SOCK_STREAM, 0);
    int s;
    if (l < 0 || c < 0 || d < 0) {
        return fail("tcp bound socket");
    }
    if (bind(d, (struct sockaddr *)&other, sizeof other) == 0 || errno != EADDRNOTAVAIL) {
        return fail("tcp bind of an address not the host's");
    }
    if (bind(l, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(l, 4) < 0) {
        return fail("tcp listen on 127.0.0.1");
    }
    if (local_of(l, &got) < 0 || got.sin_addr.s_addr != lo.sin_addr.s_addr
        || got.sin_port != lo.sin_port) {
        return fail("tcp getsockname of the listener");
    }
    if (connect(d, (struct sockaddr *)&host, sizeof host) == 0 || errno != ECONNREFUSED) {
        return fail("tcp connect to the host's address refused");
    }
    if (connect(c, (struct sockaddr *)&lo, sizeof lo) < 0) {
        return fail("tcp connect to the bound listener");
    }
    s = accept(l, NULL, NULL);
    if (s < 0 || write(c, "hi", 2) != 2 || read(s, buf, sizeof buf) != 2) {
        return fail("tcp bound exchange");
    }
    close(c);
    close(d);
    close(s);
    close(l);
    return 0;
}

/* A TCP listener bound to port 0: netd picks the port, getsockname names
 * it, and a connection to it is accepted. */
static int tcp_ephemeral(void) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), 0);
    struct sockaddr_in got;
    char buf[8];
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    int s;
    if (l < 0 || c < 0) {
        return fail("tcp port 0 socket");
    }
    if (bind(l, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(l, 4) < 0) {
        return fail("tcp listen on port 0");
    }
    if (local_of(l, &got) < 0 || got.sin_port == 0 || got.sin_addr.s_addr != lo.sin_addr.s_addr) {
        return fail("tcp getsockname of a port 0 listener");
    }
    if (connect(c, (struct sockaddr *)&got, sizeof got) < 0) {
        return fail("tcp connect to the picked port");
    }
    s = accept(l, NULL, NULL);
    if (s < 0 || write(c, "hi", 2) != 2 || read(s, buf, sizeof buf) != 2) {
        return fail("tcp port 0 exchange");
    }
    close(c);
    close(s);
    close(l);
    return 0;
}

/* The exec'd side of exec_udp: `fd` is the socket, bound to `port`. */
static int exec_child(int fd, unsigned short port) {
    char buf[8];
    struct sockaddr_in local;
    struct sockaddr_in from;
    socklen_t len = sizeof from;
    /* read() knows nothing of sockets: the bare datagram. */
    if (read(fd, buf, sizeof buf) != 2 || memcmp(buf, "ab", 2) != 0) {
        return fail("exec: read of the inherited socket");
    }
    if (local_of(fd, &local) < 0 || local.sin_port != htons(port)) {
        return fail("exec: getsockname of the inherited socket");
    }
    if (recvfrom(fd, buf, sizeof buf, 0, (struct sockaddr *)&from, &len) != 2
        || memcmp(buf, "cd", 2) != 0
        || sendto(fd, "ef", 2, 0, (struct sockaddr *)&from, sizeof from) != 2) {
        return fail("exec: recvfrom/sendto on the inherited socket");
    }
    return 0;
}

static int exec_udp(void) {
    struct sockaddr_in loopback = addr_of(htonl(INADDR_LOOPBACK), 0);
    struct sockaddr_in a_addr;
    char fd_arg[8];
    char port_arg[8];
    char buf[8];
    int status;
    pid_t pid;
    int a = socket(AF_INET, SOCK_DGRAM, 0);
    int b = socket(AF_INET, SOCK_DGRAM, 0);
    if (a < 0 || b < 0 || bind(a, (struct sockaddr *)&loopback, sizeof loopback) < 0
        || local_of(a, &a_addr) < 0
        || sendto(b, "ab", 2, 0, (struct sockaddr *)&a_addr, sizeof a_addr) != 2
        || sendto(b, "cd", 2, 0, (struct sockaddr *)&a_addr, sizeof a_addr) != 2) {
        return fail("exec: setup");
    }
    usleep(100 * 1000);
    snprintf(fd_arg, sizeof fd_arg, "%d", a);
    snprintf(port_arg, sizeof port_arg, "%u", ntohs(a_addr.sin_port));
    pid = fork();
    if (pid == 0) {
        execl("/bin/etc/loopback_smoke", "loopback_smoke", "exec", fd_arg, port_arg, (char *)NULL);
        _exit(127);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status)
        || WEXITSTATUS(status) != 0) {
        return fail("exec: the exec'd program");
    }
    if (recv(b, buf, sizeof buf, 0) != 2 || memcmp(buf, "ef", 2) != 0) {
        return fail("exec: the exec'd program's answer");
    }
    close(a);
    close(b);
    return 0;
}

/* BURST connections, each closed by the client first, then one that talks. */
static int tcp_burst(void) {
    struct sockaddr_in any = addr_of(htonl(INADDR_ANY), BURST_PORT);
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), BURST_PORT);
    char buf[8];
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c, s;
    if (l < 0 || bind(l, (struct sockaddr *)&any, sizeof any) < 0 || listen(l, 4) < 0) {
        return fail("burst listen");
    }
    for (int i = 0; i <= BURST; i++) {
        c = socket(AF_INET, SOCK_STREAM, 0);
        if (c < 0 || connect(c, (struct sockaddr *)&to, sizeof to) < 0) {
            printf("[ FAIL ] loopback burst: connection %d (errno %d)\n", i, errno);
            return 1;
        }
        if ((s = accept(l, NULL, NULL)) < 0) {
            printf("[ FAIL ] loopback burst: accept %d (errno %d)\n", i, errno);
            return 1;
        }
        if (i == BURST && (write(c, "hi", 2) != 2 || read(s, buf, sizeof buf) != 2 || memcmp(buf, "hi", 2) != 0)) {
            return fail("burst: the last connection's exchange");
        }
        close(c);
        close(s);
    }
    close(l);
    return 0;
}

static volatile sig_atomic_t caught;

static void on_usr1(int sig) {
    (void)sig;
    caught++;
}

/* The byte at stream offset `i`. */
static unsigned char pattern(long i) {
    return (unsigned char)(i % 251);
}

/* Read the whole stream from `s` and check it: SIGNALS_TOTAL bytes of the
 * pattern, then the end. Exits 0 when right. */
static void signals_reader(int s) {
    long total = SIGNALS_TOTAL;
    long at = 0;
    unsigned char buf[512];
    for (;;) {
        ssize_t n = read(s, buf, sizeof buf);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            break;
        }
        for (ssize_t i = 0; i < n; i++, at++) {
            if (at >= total || buf[i] != pattern(at)) {
                printf("[ FAIL ] loopback signals: byte %ld is %u, not %u (a write sent twice?)\n", at,
                       buf[i], at < total ? pattern(at) : 0);
                fflush(stdout);
                _exit(1);
            }
        }
    }
    if (at != total) {
        printf("[ FAIL ] loopback signals: %ld bytes of %ld\n", at, total);
        fflush(stdout);
        _exit(1);
    }
    _exit(0);
}

/* Each write's bytes sent whole, what a write reported interrupted sent
 * again, with another process sending SIGUSR1 as fast as it can all
 * along. */
static int tcp_signals(void) {
    struct sockaddr_in any = addr_of(htonl(INADDR_ANY), SIGNALS_PORT);
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), SIGNALS_PORT);
    struct sigaction sa;
    static unsigned char chunk[SIGNALS_LARGE];
    long at = 0;
    int status;
    pid_t reader, signaller, me = getpid();
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    int s;
    if (l < 0 || c < 0 || bind(l, (struct sockaddr *)&any, sizeof any) < 0 || listen(l, 1) < 0
        || connect(c, (struct sockaddr *)&to, sizeof to) < 0 || (s = accept(l, NULL, NULL)) < 0) {
        return fail("signals: setup");
    }
    close(l);
    reader = fork();
    if (reader == 0) {
        close(c);
        signals_reader(s);
    }
    close(s);
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_usr1;
    if (reader < 0 || sigaction(SIGUSR1, &sa, NULL) < 0) {
        return fail("signals: reader or handler");
    }
    signaller = fork();
    if (signaller == 0) {
        for (;;) {
            if (kill(me, SIGUSR1) < 0) {
                _exit(0);
            }
        }
    }
    if (signaller < 0) {
        return fail("signals: signaller");
    }
    /* Not a byte before the first signal: a fast machine sent the whole
     * stream before the signaller's first kill arrived (CI's x86 under KVM,
     * once a local stream ran at memory's speed), and the test, with no
     * signal to show, failed. */
    for (int ms = 0; ms < 5000 && caught == 0; ms++) {
        usleep(1000);
    }
    for (int w = 0; w < SIGNALS_WRITES; w++) {
        size_t size = w % 2 ? SIGNALS_LARGE : SIGNALS_SMALL;
        for (size_t i = 0; i < size; i++) {
            chunk[i] = pattern(at + (long)i);
        }
        at += (long)size;
        size_t off = 0;
        while (off < size) {
            ssize_t n = write(c, chunk + off, size - off);
            if (n < 0 && errno == EINTR) {
                continue;
            }
            if (n <= 0) {
                kill(signaller, SIGKILL);
                return fail("signals: write");
            }
            off += (size_t)n;
        }
    }
    kill(signaller, SIGKILL);
    waitpid(signaller, &status, 0);
    close(c);
    if (waitpid(reader, &status, 0) != reader || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return fail("signals: the reader");
    }
    if (caught == 0) {
        return fail("signals: no signal arrived");
    }
    return 0;
}

static int tcp_owner(const char *user, const char *password) {
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), OWNER_PORT);
    char buf[8];
    int status = 0;
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    int s;
    if (l < 0 || c < 0 || bind(l, (struct sockaddr *)&to, sizeof to) < 0 || listen(l, 1) < 0
        || connect(c, (struct sockaddr *)&to, sizeof to) < 0 || (s = accept(l, NULL, NULL)) < 0) {
        return fail("owner: connect");
    }
    /* The bytes are in the conversation before anybody else looks. */
    if (write(s, "mine", 4) != 4 || recv(c, buf, sizeof buf, MSG_PEEK) != 4) {
        return fail("owner: bytes to read");
    }
    pid_t pid = fork();
    if (pid == 0) {
        if (myos_setuser(user, password) != 0) {
            _exit(2);
        }
        fcntl(c, F_SETFL, O_NONBLOCK);
        _exit(read(c, buf, sizeof buf) > 0 || recv(c, buf, sizeof buf, MSG_PEEK) > 0 ? 3 : 0);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) {
        return fail("owner: child");
    }
    if (WEXITSTATUS(status) == 2) {
        return fail("owner: becoming the other user");
    }
    if (WEXITSTATUS(status) != 0) {
        return fail("owner: another user read the connection's bytes");
    }
    if (read(c, buf, sizeof buf) != 4 || memcmp(buf, "mine", 4) != 0) {
        return fail("owner: the bytes are gone");
    }
    close(c);
    close(s);
    close(l);
    return 0;
}

/* The last close of `fd` is that of a child that became `user`: `peer`,
 * its other end, reads the end. */
static int last_close(const char *user, const char *password, int fd, int peer, const char *what) {
    struct pollfd p = { peer, POLLIN, 0 };
    int go[2];
    int status = 0;
    char b;
    pid_t pid;
    if (pipe(go) < 0 || (pid = fork()) < 0) {
        return fail("owner: a child to close last");
    }
    if (pid == 0) {
        close(go[1]);
        close(peer);
        if (myos_setuser(user, password) != 0) {
            _exit(2);
        }
        /* Until this process has closed it. */
        (void)read(go[0], &b, 1);
        _exit(close(fd) != 0);
    }
    close(go[0]);
    close(fd);
    close(go[1]);
    if (waitpid(pid, &status, 0) != pid || status != 0) {
        return fail("owner: the child that closes last");
    }
    if (poll(&p, 1, 5000) != 1 || read(peer, &b, 1) != 0) {
        printf("[ FAIL ] loopback owner: %s outlived its last close, another user's\n", what);
        return 1;
    }
    close(peer);
    return 0;
}

static int last_closes(const char *user, const char *password) {
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), OWNER_PORT);
    int l = socket(AF_INET, SOCK_STREAM, 0);
    int c[2], s[2], u[2];
    if (l < 0 || bind(l, (struct sockaddr *)&to, sizeof to) < 0 || listen(l, 2) < 0
        || socketpair(AF_UNIX, SOCK_STREAM, 0, u) < 0) {
        return fail("owner: sockets to close last");
    }
    for (int i = 0; i < 2; i++) {
        c[i] = socket(AF_INET, SOCK_STREAM, 0);
        if (c[i] < 0 || connect(c[i], (struct sockaddr *)&to, sizeof to) < 0 || (s[i] = accept(l, NULL, NULL)) < 0) {
            return fail("owner: a connection to close last");
        }
    }
    close(l);
    /* All three, whichever fails. */
    return last_close(user, password, c[0], s[0], "a connecting socket")
        | last_close(user, password, s[1], c[1], "an accepted socket")
        | last_close(user, password, u[0], u[1], "a unix socket");
}

/* A TCP listener on 127.0.0.1:`port`, with SO_REUSEPORT when `share`: its
 * fd, or -1 with the errno of the call that failed. */
static int reuse_listener(unsigned short port, int share) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), port);
    int one = 1;
    int l = socket(AF_INET, SOCK_STREAM, 0);
    if (l < 0) {
        return -1;
    }
    if ((share && setsockopt(l, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0)
        || bind(l, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(l, 4) < 0) {
        int err = errno;
        close(l);
        errno = err;
        return -1;
    }
    return l;
}

/* Which of listeners `a` and `b` (-1: none) has a connection to accept: 0
 * or 1, or -1 when neither has one within 5 s. */
static int offered(int a, int b) {
    struct pollfd p[2] = { { a, POLLIN, 0 }, { b, POLLIN, 0 } };
    if (poll(p, b < 0 ? 1 : 2, 5000) <= 0) {
        return -1;
    }
    return (p[0].revents & POLLIN) ? 0 : (p[1].revents & POLLIN) ? 1 : -1;
}

/* A new connection to 127.0.0.1:`port`, or -1. */
static int connect_to(unsigned short port) {
    struct sockaddr_in to = addr_of(htonl(INADDR_LOOPBACK), port);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    if (c >= 0 && connect(c, (struct sockaddr *)&to, sizeof to) < 0) {
        int err = errno;
        close(c);
        errno = err;
        return -1;
    }
    return c;
}

/* Accept `c`'s connection on `l` and pass two bytes over it; both closed. */
static int reuse_exchange(int l, int c) {
    char buf[8];
    int s = accept(l, NULL, NULL);
    int ok = s >= 0 && write(c, "hi", 2) == 2 && read(s, buf, sizeof buf) == 2 && memcmp(buf, "hi", 2) == 0;
    int err = errno;
    close(c);
    if (s >= 0) {
        close(s);
    }
    errno = err;
    return ok ? 0 : -1;
}

static int tcp_reuseport(void) {
    struct pollfd p;
    char buf[8];
    int got[2] = { 0, 0 };
    int on = 0;
    socklen_t len = sizeof on;
    int l[2];
    int plain, other, c, who, rest;
    /* Not shared unless both listeners asked, whichever came first. */
    plain = reuse_listener(REUSE_PLAIN_PORT, 0);
    if (plain < 0) {
        return fail("reuseport: a listener without the option");
    }
    errno = 0;
    if (reuse_listener(REUSE_PLAIN_PORT, 1) >= 0 || errno != EADDRINUSE) {
        return fail("reuseport: no EADDRINUSE beside a listener that did not ask");
    }
    close(plain);
    l[0] = reuse_listener(REUSE_PORT, 1);
    if (l[0] < 0) {
        return fail("reuseport: the first listener");
    }
    errno = 0;
    if (reuse_listener(REUSE_PORT, 0) >= 0 || errno != EADDRINUSE) {
        return fail("reuseport: no EADDRINUSE for a listener that did not ask");
    }
    l[1] = reuse_listener(REUSE_PORT, 1);
    if (l[1] < 0) {
        return fail("reuseport: the second listener");
    }
    if (getsockopt(l[1], SOL_SOCKET, SO_REUSEPORT, &on, &len) < 0 || on != 1) {
        return fail("reuseport: getsockopt");
    }
    /* SOL_SOCKET's option, not another level's of the same number (Linux's
     * IP_FREEBIND). */
    errno = 0;
    len = sizeof on;
    if (getsockopt(l[1], IPPROTO_IP, SO_REUSEPORT, &on, &len) == 0 || errno != ENOPROTOOPT) {
        return fail("reuseport: getsockopt answers for IPPROTO_IP");
    }
    /* Each connection is one listener's, the two taking them in turn:
     * half each, with a connection to another port, one listener's own,
     * between every two. */
    other = reuse_listener(REUSE_PLAIN_PORT, 0);
    if (other < 0) {
        return fail("reuseport: a listener on another port");
    }
    for (int i = 0; i < REUSE_CONNS; i++) {
        if ((c = connect_to(REUSE_PORT)) < 0) {
            return fail("reuseport: connect");
        }
        if ((who = offered(l[0], l[1])) < 0) {
            return fail("reuseport: a connection neither listener was offered");
        }
        if (reuse_exchange(l[who], c) < 0) {
            return fail("reuseport: exchange");
        }
        got[who]++;
        if ((c = connect_to(REUSE_PLAIN_PORT)) < 0) {
            return fail("reuseport: connect to another port");
        }
        if (offered(other, -1) != 0 || reuse_exchange(other, c) < 0) {
            return fail("reuseport: a connection to another port");
        }
    }
    close(other);
    if (got[0] != got[1]) {
        printf("[ FAIL ] loopback reuseport: %d connections to the first listener, %d to the second\n",
               got[0], got[1]);
        return 1;
    }
    /* One closes with a connection it was offered and did not accept: that
     * connection is reset, and the other listener has the port. */
    if ((c = connect_to(REUSE_PORT)) < 0 || (who = offered(l[0], l[1])) < 0) {
        return fail("reuseport: a connection to leave unaccepted");
    }
    close(l[who]);
    rest = l[!who];
    p.fd = c;
    p.events = POLLIN;
    p.revents = 0;
    if (poll(&p, 1, 5000) != 1 || read(c, buf, sizeof buf) > 0) {
        return fail("reuseport: a connection outlived the listener that had not accepted it");
    }
    close(c);
    for (int i = 0; i < 3; i++) {
        if ((c = connect_to(REUSE_PORT)) < 0) {
            return fail("reuseport: connect after one listener closed");
        }
        if (offered(rest, -1) != 0) {
            return fail("reuseport: a connection the listener left was not offered");
        }
        if (reuse_exchange(rest, c) < 0) {
            return fail("reuseport: exchange after one listener closed");
        }
    }
    close(rest);
    return 0;
}

/* A listener closes with more completed connections than its queue in netd
 * holds (two), the rest waiting for room: all are reset, none goes to the
 * listener that shares the port since, which has the next one. */
static int tcp_reuseport_unaccepted(void) {
    struct pollfd p = { .events = POLLIN };
    char b;
    int c[4];
    int next, n;
    int old = reuse_listener(REUSE_PORT, 1);
    if (old < 0) {
        return fail("reuseport: a listener that accepts nothing");
    }
    for (int i = 0; i < 4; i++) {
        if ((c[i] = connect_to(REUSE_PORT)) < 0 || write(c[i], "x", 1) != 1) {
            return fail("reuseport: a connection nobody accepts");
        }
    }
    if ((next = reuse_listener(REUSE_PORT, 1)) < 0) {
        return fail("reuseport: the listener that takes over");
    }
    close(old);
    for (int i = 0; i < 4; i++) {
        p.fd = c[i];
        p.revents = 0;
        n = poll(&p, 1, 5000);
        if (n != 1 || read(c[i], &b, 1) > 0) {
            printf("[ FAIL ] loopback reuseport: unaccepted connection %d outlived its listener\n", i);
            return 1;
        }
        close(c[i]);
    }
    p.fd = next;
    if (poll(&p, 1, 200) != 0) {
        return fail("reuseport: a listener was offered a connection another had not accepted");
    }
    if ((n = connect_to(REUSE_PORT)) < 0 || offered(next, -1) != 0 || reuse_exchange(next, n) < 0) {
        return fail("reuseport: the listener that took over");
    }
    close(next);
    return 0;
}

/* The option is the socket's, whichever of its descriptors sets it: set on
 * a duplicate, the original reads it and listens with it; set on the
 * original, a duplicate that outlives it does. */
static int tcp_reuseport_dup(void) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), REUSE_PORT);
    int one = 1, on = 0;
    socklen_t len = sizeof on;
    int first = reuse_listener(REUSE_PORT, 1);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    int d = s < 0 ? -1 : fcntl(s, F_DUPFD, 0);
    if (first < 0 || d < 0) {
        return fail("reuseport: a duplicate");
    }
    if (setsockopt(d, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0
        || getsockopt(s, SOL_SOCKET, SO_REUSEPORT, &on, &len) < 0 || on != 1) {
        return fail("reuseport: set on a duplicate, not on the original");
    }
    if (bind(s, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(s, 4) < 0) {
        return fail("reuseport: listen on the original of a duplicate that asked");
    }
    close(d);
    close(s);
    /* A new socket does not have it, on a closed one's conversation number
     * either: enough of them to get one again (a close takes netd's answer
     * to free it). */
    for (int i = 0; i < 16; i++) {
        if ((s = socket(AF_INET, SOCK_STREAM, 0)) < 0 || getsockopt(s, SOL_SOCKET, SO_REUSEPORT, &on, &len) < 0
            || on != 0 || setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0) {
            return fail("reuseport: a new socket has the option already");
        }
        close(s);
    }
    if ((s = socket(AF_INET, SOCK_STREAM, 0)) < 0
        || setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0 || (d = dup(s)) < 0) {
        return fail("reuseport: a duplicate of a socket that asked");
    }
    close(s);
    if (bind(d, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(d, 4) < 0) {
        return fail("reuseport: listen on a duplicate of a socket that asked");
    }
    close(d);
    /* Taken back through a duplicate, it is no socket's that listens. */
    int zero = 0;
    if ((s = socket(AF_INET, SOCK_STREAM, 0)) < 0 || (d = dup(s)) < 0
        || setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0
        || setsockopt(d, SOL_SOCKET, SO_REUSEPORT, &zero, sizeof zero) < 0
        || getsockopt(s, SOL_SOCKET, SO_REUSEPORT, &on, &len) < 0 || on != 0) {
        return fail("reuseport: taken back through a duplicate");
    }
    errno = 0;
    if (bind(s, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(s, 4) == 0 || errno != EADDRINUSE) {
        return fail("reuseport: no EADDRINUSE for a socket that took the option back");
    }
    close(d);
    close(s);
    close(first);
    return 0;
}

/* The number of socket `fd`'s conversation of `proto` (its /proc/self/fd
 * link is /net/<proto>/N/data), or -1. */
static int conv_of(int fd, const char *proto) {
    char link[32], path[64], want[24];
    int n, id = -1;
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    n = (int)readlink(link, path, sizeof path - 1);
    path[n > 0 ? n : 0] = '\0';
    snprintf(want, sizeof want, "/net/%s/%%d/", proto);
    return sscanf(path, want, &id) == 1 ? id : -1;
}

/* Send `fd` over unix socket `via` (SCM_RIGHTS). */
static int send_fd(int via, int fd) {
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u = { { 0 } };
    char b = 'f';
    struct iovec iov = { &b, 1 };
    struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = u.buf, .msg_controllen = sizeof u.buf };
    struct cmsghdr *c = CMSG_FIRSTHDR(&m);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof fd);
    memcpy(CMSG_DATA(c), &fd, sizeof fd);
    return sendmsg(via, &m, 0) == 1 ? 0 : -1;
}

/* Receive what send_fd sent: the fd, or -1. */
static int receive_fd(int via) {
    union {
        char buf[CMSG_SPACE(sizeof(int))];
        struct cmsghdr align;
    } u;
    char b;
    int fd;
    struct iovec iov = { &b, 1 };
    struct msghdr m = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = u.buf, .msg_controllen = sizeof u.buf };
    struct cmsghdr *c;
    if (recvmsg(via, &m, 0) != 1 || (c = CMSG_FIRSTHDR(&m)) == NULL || c->cmsg_type != SCM_RIGHTS) {
        return -1;
    }
    memcpy(&fd, CMSG_DATA(c), sizeof fd);
    return fd;
}

/* The same by hand, the read and then the conversation's `rights`: the fd
 * is this process's and no recvmsg has returned it, as when another thread
 * is in one. */
static int receive_fd_midway(int via) {
    char path[32], b;
    int n, f;
    snprintf(path, sizeof path, "/net/unix/%d/rights", conv_of(via, "unix"));
    if (read(via, &b, 1) != 1 || (f = open(path, O_RDONLY)) < 0) {
        return -1;
    }
    char text[16] = "";
    n = (int)read(f, text, sizeof text - 1);
    close(f);
    return n > 0 ? atoi(text) : -1;
}

/* What `fd` says of SO_REUSEPORT, or -1. */
static int reuse_of(int fd) {
    int on = -1;
    socklen_t len = sizeof on;
    return getsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, &len) < 0 ? -1 : on;
}

/* A socket received over a unix socket has the option it was sent with, not
 * that of an earlier one of this process's that had its conversation
 * number: with nobody having asked for it, its listen fails beside a
 * listener that shares the port. Two messages carry it here, the second
 * received while the first is under way. */
static int tcp_reuseport_received(void) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), REUSE_PORT);
    int one = 1, status = 0;
    int a[2], b[2], got[2];
    int s, id;
    pid_t pid;
    int first = reuse_listener(REUSE_PORT, 1);
    if (first < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, a) < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, b) < 0
        || (s = socket(AF_INET, SOCK_STREAM, 0)) < 0 || (id = conv_of(s, "tcp")) < 0
        || setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0) {
        return fail("reuseport: a socket to forget");
    }
    close(s);
    pid = fork();
    if (pid == 0) {
        /* The lowest free number is the next socket's: hold those below
         * this one, and wait while it is not free (netd's answer to the
         * close frees it). */
        for (int i = 0; i < 200; i++) {
            s = socket(AF_INET, SOCK_STREAM, 0);
            if (s >= 0 && conv_of(s, "tcp") == id) {
                int asked;
                if (send_fd(a[1], s) < 0 || send_fd(b[1], s) < 0) {
                    _exit(3);
                }
                /* And one that asked. */
                asked = socket(AF_INET, SOCK_STREAM, 0);
                _exit(setsockopt(asked, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0 || send_fd(b[1], asked) < 0);
            }
            if (s < 0 || conv_of(s, "tcp") > id) {
                close(s);
                usleep(50000);
            }
        }
        _exit(2);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || status != 0) {
        return fail("reuseport: a child sends a socket with the number of a closed one");
    }
    if ((got[0] = receive_fd_midway(a[0])) < 0 || (got[1] = receive_fd(b[0])) < 0
        || conv_of(got[0], "tcp") != id || conv_of(got[1], "tcp") != id) {
        return fail("reuseport: receive the child's socket");
    }
    if (reuse_of(got[0]) != 0 || reuse_of(got[1]) != 0) {
        return fail("reuseport: a received socket has the option of an earlier one");
    }
    errno = 0;
    if (bind(got[1], (struct sockaddr *)&lo, sizeof lo) < 0 || listen(got[1], 4) == 0 || errno != EADDRINUSE) {
        return fail("reuseport: no EADDRINUSE for a received socket that did not ask");
    }
    close(got[0]);
    close(got[1]);
    if ((got[0] = receive_fd(b[0])) < 0 || reuse_of(got[0]) != 1) {
        return fail("reuseport: a received socket lost the option it was sent with");
    }
    if (bind(got[0], (struct sockaddr *)&lo, sizeof lo) < 0 || listen(got[0], 4) < 0) {
        return fail("reuseport: listen on a received socket that was sent with the option");
    }
    close(got[0]);
    for (int i = 0; i < 2; i++) {
        close(a[i]);
        close(b[i]);
    }
    close(first);
    return 0;
}

/* The option is the socket's in every process that has it: set by a forked
 * child, its parent reads it and listens with it, and the program `self`
 * executed on it reads it (`loopback_smoke reuseport-of FD`). */
static int tcp_reuseport_processes(const char *self) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), REUSE_PORT);
    int one = 1, status = 0;
    char num[12];
    pid_t pid;
    int first = reuse_listener(REUSE_PORT, 1);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (first < 0 || s < 0) {
        return fail("reuseport: a socket to fork with");
    }
    if ((pid = fork()) == 0) {
        _exit(setsockopt(s, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || status != 0 || reuse_of(s) != 1) {
        return fail("reuseport: set by a child, not in its parent");
    }
    snprintf(num, sizeof num, "%d", s);
    if ((pid = fork()) == 0) {
        execl(self, self, "reuseport-of", num, (char *)NULL);
        _exit(127);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || status != 0) {
        return fail("reuseport: lost by exec");
    }
    if (bind(s, (struct sockaddr *)&lo, sizeof lo) < 0 || listen(s, 4) < 0) {
        return fail("reuseport: listen on a socket whose child asked");
    }
    close(s);
    close(first);
    return 0;
}

/* Listeners that share a port on 127.0.0.1, on any IPv4 address and on any
 * at all (`::`): a connection to 127.0.0.1 goes to the first of them, not
 * to each in turn, and to the next once that one closed. */
static int tcp_reuseport_rank(void) {
    struct sockaddr_in lo = addr_of(htonl(INADDR_LOOPBACK), REUSE_RANK_PORT);
    struct sockaddr_in any = addr_of(htonl(INADDR_ANY), REUSE_RANK_PORT);
    struct sockaddr_in6 any6 = { .sin6_family = AF_INET6, .sin6_port = htons(REUSE_RANK_PORT) };
    struct sockaddr *at[3] = { (struct sockaddr *)&lo, (struct sockaddr *)&any, (struct sockaddr *)&any6 };
    socklen_t len[3] = { sizeof lo, sizeof any, sizeof any6 };
    struct pollfd p[3];
    int one = 1;
    /* The least specific first: neither the age nor the index decides. */
    for (int i = 2; i >= 0; i--) {
        int l = socket(at[i]->sa_family, SOCK_STREAM, 0);
        if (l < 0 || setsockopt(l, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one) < 0 || bind(l, at[i], len[i]) < 0
            || listen(l, 4) < 0) {
            return fail("reuseport: listeners on an address, any IPv4 one and any");
        }
        p[i] = (struct pollfd){ l, POLLIN, 0 };
    }
    for (int i = 0; i < 3; i++) {
        for (int k = 0; k < 3; k++) {
            int c = connect_to(REUSE_RANK_PORT);
            if (c < 0) {
                return fail("reuseport: connect to listeners on several addresses");
            }
            if (poll(p + i, 3 - i, 5000) <= 0 || !(p[i].revents & POLLIN)) {
                return fail("reuseport: a connection not offered to the most specific listener");
            }
            if (reuse_exchange(p[i].fd, c) < 0) {
                return fail("reuseport: exchange with the most specific listener");
            }
        }
        close(p[i].fd);
    }
    return 0;
}

/* A new TCP conversation with `cmd` written to its ctl, the way `listen`
 * announces one: its fd (the listener's, until closed), `*listening`
 * saying whether netd answered "listening" or refused; -1 when netd could
 * not be asked or gave no answer within 5 s. */
static int announce(const char *cmd, int *listening) {
    char link[32], path[64], st[32];
    int fd = open("/net/tcp/clone", O_RDWR);
    ssize_t n;
    /* The fd is on the conversation's data: /net/tcp/<n>/data. */
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    if (fd < 0 || (n = readlink(link, path, sizeof path - 8)) < 0) {
        return -1;
    }
    path[n] = '\0';
    char *leaf = strrchr(path, '/');
    if (leaf == NULL || strcmp(leaf, "/data") != 0) {
        close(fd);
        return -1;
    }
    strcpy(leaf, "/ctl");
    int ctl = open(path, O_WRONLY);
    if (ctl < 0) {
        close(fd);
        return -1;
    }
    n = write(ctl, cmd, strlen(cmd));
    close(ctl);
    if (n < 0) {
        *listening = 0;
        return fd;
    }
    /* netd's answer takes the place of "cloned" in the status. */
    strcpy(leaf, "/status");
    for (int t = 0; t < 500; t++) {
        int status = open(path, O_RDONLY);
        n = status < 0 ? -1 : read(status, st, sizeof st - 1);
        if (status >= 0) {
            close(status);
        }
        if (n > 0) {
            st[n] = '\0';
            if (strncmp(st, "cloned", 6) != 0) {
                *listening = strncmp(st, "listening", 9) == 0;
                return fd;
            }
        }
        usleep(10000);
    }
    close(fd);
    return -1;
}

/* Whether netd answers `cmd` (`announce`) as `want` says: 1 listening, 0
 * refused. The listener stays, in `*fd`, when `fd` is not NULL. */
static int announces(const char *cmd, int want, int *fd) {
    int listening = 0;
    int l = announce(cmd, &listening);
    if (l < 0) {
        return 0;
    }
    if (fd != NULL && listening == want) {
        *fd = l;
    } else {
        close(l);
    }
    return listening == want;
}

/* The words of `announce` (the file's head). */
static int tcp_announce_words(void) {
    int a, b, c;
    if (!announces("announce ::!" WORDS_PORT " v6olny", 0, NULL)) {
        return fail("reuseport: announce took a word that is not an option");
    }
    /* IPv6 alone: IPv4's any address has the port beside it. */
    if (!announces("announce ::!" WORDS_PORT "\tv6only", 1, &a)) {
        return fail("reuseport: announce with a tab before its option");
    }
    if (!announces("announce 0.0.0.0!" WORDS_PORT, 1, &b)) {
        return fail("reuseport: the option after a tab is not in force");
    }
    close(a);
    close(b);
    /* Both: shared with one that asks the same, not with one that does not
     * ask to share, and IPv4's is free. */
    if (!announces("announce ::!" WORDS_BOTH_PORT " reuseport v6only", 1, &a)) {
        return fail("reuseport: announce with both options");
    }
    if (!announces("announce ::!" WORDS_BOTH_PORT " reuseport v6only", 1, &b)
        || !announces("announce ::!" WORDS_BOTH_PORT " v6only", 0, NULL)) {
        return fail("reuseport: of both options, reuseport is not in force");
    }
    if (!announces("announce 0.0.0.0!" WORDS_BOTH_PORT, 1, &c)) {
        return fail("reuseport: of both options, v6only is not in force");
    }
    close(a);
    close(b);
    close(c);
    return 0;
}

static int tcp_reuseport_owner(const char *user, const char *password) {
    int status = 0;
    int l = reuse_listener(REUSE_PORT, 1);
    if (l < 0) {
        return fail("reuseport owner: listener");
    }
    pid_t pid = fork();
    if (pid == 0) {
        if (myos_setuser(user, password) != 0) {
            _exit(2);
        }
        /* The other user listens, on a port nobody has... */
        if (reuse_listener(REUSE_USER_PORT, 1) < 0) {
            _exit(3);
        }
        /* ...and not on this one. */
        errno = 0;
        if (reuse_listener(REUSE_PORT, 1) >= 0) {
            _exit(4);
        }
        _exit(errno == EADDRINUSE ? 0 : 5);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status)) {
        return fail("reuseport owner: child");
    }
    close(l);
    switch (WEXITSTATUS(status)) {
    case 0:
        return 0;
    case 2:
        return fail("reuseport owner: becoming the other user");
    case 3:
        return fail("reuseport owner: the other user's listener on a free port");
    case 4:
        return fail("reuseport owner: another user's listener shares the port");
    default:
        return fail("reuseport owner: the other user's listen failed otherwise than with EADDRINUSE");
    }
}

static pthread_barrier_t threads_at;
static int shared_fd;

/* Sockets made as the other threads make theirs, each then read. NULL, or
 * what failed. */
static void *make_socks(void *arg) {
    const char *bad = NULL;
    int round, i;
    (void)arg;
    /* Every round, a failed one too: the others wait at the barrier. */
    for (round = 0; round < THREAD_ROUNDS; round++) {
        int fds[THREAD_SOCKS];
        pthread_barrier_wait(&threads_at);
        for (i = 0; i < THREAD_SOCKS; i++) {
            fds[i] = socket(AF_INET, SOCK_DGRAM, 0);
        }
        for (i = 0; i < THREAD_SOCKS; i++) {
            char c;
            if (fds[i] < 0) {
                bad = "threads: socket";
                continue;
            }
            if (fcntl(fds[i], F_SETFL, O_NONBLOCK) != 0) {
                bad = "threads: O_NONBLOCK";
            } else if (read(fds[i], &c, 1) != -1 || errno != EAGAIN) {
                bad = "threads: read of an empty socket";
            }
            close(fds[i]);
        }
    }
    return (void *)bad;
}

/* The first socket call on a duplicate, as the other threads make it. */
static void *use_shared(void *arg) {
    struct sockaddr_in sin;
    (void)arg;
    pthread_barrier_wait(&threads_at);
    return local_of(shared_fd, &sin) == 0 ? NULL : (void *)"threads: getsockname of a duplicate";
}

/* THREADS threads in `body`: what one of them returned that is not NULL. */
static const char *run_threads(void *(*body)(void *)) {
    pthread_t t[THREADS];
    const char *bad = NULL;
    int i;
    for (i = 0; i < THREADS; i++) {
        if (pthread_create(&t[i], NULL, body, NULL) != 0) {
            /* Those started wait at the barrier: main's return ends them. */
            return "threads: pthread_create";
        }
    }
    for (i = 0; i < THREADS; i++) {
        void *r;
        if (pthread_join(t[i], &r) != 0) {
            r = (void *)"threads: pthread_join";
        }
        if (r != NULL) {
            bad = r;
        }
    }
    return bad;
}

static int sock_threads(void) {
    const char *bad;
    int s, i;
    pthread_barrier_init(&threads_at, NULL, THREADS);
    if ((bad = run_threads(make_socks)) != NULL) {
        return fail(bad);
    }
    if ((s = socket(AF_INET, SOCK_DGRAM, 0)) < 0) {
        return fail("threads: socket to duplicate");
    }
    for (i = 0; i < THREAD_DUPS; i++) {
        int type, fd;
        socklen_t len = sizeof type;
        if ((shared_fd = dup(s)) < 0) {
            return fail("threads: dup");
        }
        if ((bad = run_threads(use_shared)) != NULL) {
            return fail(bad);
        }
        close(shared_fd);
        fd = open("/dev/null", O_RDONLY);
        if (fd != shared_fd) {
            return fail("threads: another number than the duplicate's");
        }
        if (getsockopt(fd, SOL_SOCKET, SO_TYPE, &type, &len) != -1 || errno != ENOTSOCK) {
            return fail("threads: a file is the closed duplicate's socket");
        }
        close(fd);
    }
    close(s);
    return 0;
}

int main(int argc, char **argv) {
    in_addr_t own;
    if (argc == 2 && strcmp(argv[1], "threads") == 0) {
        if (sock_threads()) {
            return 1;
        }
        printf("[ OK ] loopback threads\n");
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "reuseport") == 0) {
        if (tcp_reuseport_owner(argv[2], argv[3])) {
            return 1;
        }
        printf("[ OK ] loopback reuseport owner\n");
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "reuseport") == 0) {
        if (tcp_reuseport() || tcp_reuseport_unaccepted() || tcp_reuseport_dup()
            || tcp_reuseport_received() || tcp_reuseport_processes(argv[0]) || tcp_reuseport_rank()
            || tcp_announce_words()) {
            return 1;
        }
        printf("[ OK ] loopback reuseport\n");
        return 0;
    }
    if (argc == 3 && strcmp(argv[1], "reuseport-of") == 0) {
        return reuse_of(atoi(argv[2])) != 1;
    }
    if (argc == 4 && strcmp(argv[1], "owner") == 0) {
        if (tcp_owner(argv[2], argv[3]) || last_closes(argv[2], argv[3])) {
            return 1;
        }
        printf("[ OK ] loopback owner\n");
        return 0;
    }
    if (argc == 4 && strcmp(argv[1], "exec") == 0) {
        return exec_child(atoi(argv[2]), (unsigned short)atoi(argv[3]));
    }
    if (argc == 2 && strcmp(argv[1], "burst") == 0) {
        if (tcp_burst()) {
            return 1;
        }
        printf("[ OK ] loopback burst\n");
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "signals") == 0) {
        if (tcp_signals()) {
            return 1;
        }
        printf("[ OK ] loopback signals\n");
        return 0;
    }
    if (interfaces(&own) || udp(own) || tcp() || tcp_hungup() || tcp_bound(own) || tcp_ephemeral() || exec_udp()) {
        return 1;
    }
    printf("[ OK ] loopback\n");
    return 0;
}
