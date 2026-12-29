/* netconv-smoke: boot-CI guest test for netfs conversation bookkeeping.
 *
 * A TCP connect to a port of 127.0.0.1 nobody listens on is refused at
 * once (netd's loopback interface answers with a reset). Many sockets
 * closed right after
 * socket(), before netd acknowledged the clone, give every conversation
 * back: after them 16 sockets open together. A burst of sends, more than
 * netfs's request ring to netd holds, all go through (each waits for
 * room in the ring; a full one refused the request, and `socket()` with
 * it, issue #574), and a socket() right after them succeeds. Connections
 * to a listener here, each with a batch of sockets opened while netd
 * accepts it, all connect and carry a byte both ways: netfs numbered the
 * new sockets and netd the accepted connections out of one range, and
 * both gave out the same number (issue #887). A socket shut down keeps
 * its conversation's number until its fd closes: the sockets made
 * meanwhile get others (given the same one, the close of the old fd could
 * end them), on the connecting side and on the accepting one, and a
 * listener shut down gives its port back at once. So does a connection
 * accept() opened, its listener shut down before netd heard of it, and one
 * nobody opened gives its number back. An accept() late for its offer
 * neither gets nor ends the connection that has the number by then, and of
 * two processes that accept from one listener only one gets each
 * connection. With no fd free an accept() fails with EMFILE at once and
 * the connection waits for the next one, TCP or unix, also when another
 * thread takes the fd that was free; a listener closed under an accept()
 * ends it with EBADF, and the next listener on its number keeps its
 * connections. A unix listener shut down by a process it is shared with
 * hands out what is queued, then ends the other's accept() with EINVAL,
 * and takes no more connections; the process that shut it down gets the
 * same. An open of `data` that fails for want of an fd, or that comes as
 * the last fd closes, does not end a conversation with an fd open on it.
 * Prints
 * [ OK ] netconv.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHURN 200
#define HELD 16
/* Datagrams sent back to back: well over the ring's 128 requests, since
 * netd drains it meanwhile. */
#define BURST 600
/* Connections made, and the sockets opened right behind each connect: more
 * than the 8 requests netd takes from the ring before it looks for
 * connections to accept. */
#define CONNS 20
#define BATCH 16
#define CONNS_PORT 6002
#define SHUT_PORT 6003
#define RACES 400
/* Connections to a listener two processes accept from. */
#define SHARED 60
/* Connections accepted while another thread takes the one fd free. */
#define HOGGED 20
/* TCP listeners closed under an accept(), which finds out at any point. */
#define CLOSED 4

static int fail(const char *what) {
    printf("[ FAIL ] netconv %s (errno %d)\n", what, errno);
    return 1;
}

/* socket() for TCP; closing conversations wait for netd's ack, so a
 * transient failure is retried for a few seconds. */
static int tcp_socket(void) {
    for (int tries = 0; tries < 100; tries++) {
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd >= 0) {
            return fd;
        }
        usleep(100 * 1000);
    }
    return -1;
}

/* BURST one-byte datagrams to a loopback port nobody listens on, as fast
 * as the syscalls go: netd takes them from netfs's ring slower than that,
 * so the ring fills, and every send still succeeds. Then a socket(). */
static int burst(void) {
    struct sockaddr_in sin;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    int s;
    if (fd < 0) {
        return fail("udp socket");
    }
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(6001);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    for (int i = 0; i < BURST; i++) {
        if (sendto(fd, "x", 1, 0, (struct sockaddr *)&sin, sizeof sin) != 1) {
            printf("[ FAIL ] netconv send %d of the burst (errno %d)\n", i, errno);
            return 1;
        }
    }
    s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) {
        return fail("socket after the burst");
    }
    close(s);
    close(fd);
    return 0;
}

/* A byte written to `from` arrives at `to`. */
static int carries(int from, int to) {
    struct pollfd p = { to, POLLIN, 0 };
    char b = 0;
    return write(from, "x", 1) == 1 && poll(&p, 1, 5000) == 1 && read(to, &b, 1) == 1 && b == 'x';
}

/* A connection from `c` to `l`, listening at `to`, with BATCH sockets
 * opened before netd has accepted it: what failed, or NULL. */
static const char *connect_in_batch(int l, int c, const struct sockaddr_in *to) {
    struct pollfd in = { l, POLLIN, 0 }, out = { c, POLLOUT, 0 };
    int batch[BATCH];
    int err = 0, s;
    socklen_t len = sizeof err;
    const char *what = NULL;
    /* Nonblocking, so that the requests for the sockets are in the ring
     * while netd makes the connection. */
    if (fcntl(c, F_SETFL, O_NONBLOCK) < 0
        || (connect(c, (const struct sockaddr *)to, sizeof *to) < 0 && errno != EINPROGRESS)) {
        return "connect";
    }
    for (int i = 0; i < BATCH; i++) {
        batch[i] = socket(AF_INET, SOCK_STREAM, 0);
    }
    errno = 0;
    if (poll(&out, 1, 5000) != 1 || getsockopt(c, SOL_SOCKET, SO_ERROR, &err, &len) < 0 || err != 0) {
        errno = err != 0 ? err : errno;
        what = "connect";
    } else if (poll(&in, 1, 5000) != 1 || (s = accept(l, NULL, NULL)) < 0) {
        what = "accept";
    } else {
        if (!carries(c, s) || !carries(s, c)) {
            what = "exchange";
        }
        close(s);
    }
    for (int i = 0; i < BATCH; i++) {
        if (batch[i] >= 0) {
            close(batch[i]);
        } else if (what == NULL) {
            what = "a socket";
        }
    }
    return what;
}

/* CONNS of them, one at a time. */
static int accept_beside_clones(void) {
    struct sockaddr_in sin;
    int l = tcp_socket();
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(CONNS_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (l < 0 || bind(l, (struct sockaddr *)&sin, sizeof sin) < 0 || listen(l, 4) < 0) {
        return fail("listen");
    }
    for (int i = 0; i < CONNS; i++) {
        int c = tcp_socket();
        const char *what = c < 0 ? "socket" : connect_in_batch(l, c, &sin);
        if (what != NULL) {
            printf("[ FAIL ] netconv %s of connection %d beside new sockets (errno %d)\n", what, i, errno);
            return 1;
        }
        close(c);
    }
    close(l);
    return 0;
}

/* The name of the file `fd` is on, /net/tcp/N/data, into `path`. */
static int conv_of(int fd, char *path, size_t cap) {
    char link[32];
    ssize_t n;
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    n = readlink(link, path, cap - 1);
    path[n < 0 ? 0 : n] = '\0';
    return n < 0 ? -1 : 0;
}

/* A listener on 127.0.0.1:SHUT_PORT, or -1. */
static int shut_listener(void) {
    struct sockaddr_in sin;
    int l = tcp_socket();
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(SHUT_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (l >= 0 && (bind(l, (struct sockaddr *)&sin, sizeof sin) < 0 || listen(l, 4) < 0)) {
        close(l);
        return -1;
    }
    return l;
}

/* A connection to that listener `l`: its ends into `c` and `s`. */
static int shut_connection(int l, int *c, int *s) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(SHUT_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    *c = tcp_socket();
    return *c < 0 || connect(*c, (struct sockaddr *)&sin, sizeof sin) < 0 || (*s = accept(l, NULL, NULL)) < 0 ? -1 : 0;
}

/* `fd`'s peer is gone: it reads the end within 5 s. */
static int ended(int fd) {
    struct pollfd p = { fd, POLLIN, 0 };
    char b;
    return poll(&p, 1, 5000) == 1 && read(fd, &b, 1) == 0;
}

static int shut_keeps_number(void) {
    char old[3][64], now[64];
    int c, s, c2, s2, l2;
    int l = shut_listener();
    if (l < 0 || shut_connection(l, &c, &s) < 0) {
        return fail("a connection to shut down");
    }
    if (conv_of(c, old[0], sizeof old[0]) < 0 || conv_of(s, old[1], sizeof old[1]) < 0
        || conv_of(l, old[2], sizeof old[2]) < 0) {
        return fail("the sockets' conversations");
    }
    if (shutdown(c, SHUT_RDWR) != 0 || !ended(s)) {
        return fail("the end of a connection shut down, its fd open");
    }
    if (shutdown(s, SHUT_RDWR) != 0 || shutdown(l, SHUT_RDWR) != 0) {
        return fail("shutdown");
    }
    /* netd has answered the three by then. */
    usleep(500 * 1000);
    if ((l2 = shut_listener()) < 0) {
        return fail("listen on the port of a listener shut down");
    }
    if (shut_connection(l2, &c2, &s2) < 0) {
        return fail("a connection beside sockets shut down");
    }
    int fds[3] = { l2, c2, s2 };
    for (int i = 0; i < 3; i++) {
        if (conv_of(fds[i], now, sizeof now) < 0) {
            return fail("a new socket's conversation");
        }
        for (int k = 0; k < 3; k++) {
            if (strcmp(now, old[k]) == 0) {
                printf("[ FAIL ] netconv %s given out again with an fd open on it\n", now);
                return 1;
            }
        }
    }
    close(c);
    close(s);
    close(l);
    usleep(500 * 1000);
    if (!carries(c2, s2) || !carries(s2, c2)) {
        return fail("a connection after the close of the sockets shut down");
    }
    /* Closed, the numbers are free again, and the lowest go first: one of
     * the next sockets has one (another process may take the other). */
    int next[HELD], again = 0;
    for (int i = 0; i < HELD; i++) {
        next[i] = tcp_socket();
        if (next[i] < 0 || conv_of(next[i], now, sizeof now) < 0) {
            return fail("a socket after the close of the sockets shut down");
        }
        again |= strcmp(now, old[0]) == 0 || strcmp(now, old[2]) == 0;
    }
    if (!again) {
        printf("[ FAIL ] netconv neither %s nor %s given out again after its close\n", old[0], old[2]);
        return 1;
    }
    for (int i = 0; i < HELD; i++) {
        close(next[i]);
    }
    close(c2);
    close(s2);
    close(l2);
    return 0;
}

/* The number of the connection listener `l` offers, or -1; the file that
 * accepts it, /net/tcp/<listener>.<offer>, into `door` (64 bytes). */
static int offered(int l, char *door) {
    struct pollfd p = { l, POLLIN, 0 };
    char path[80], st[80];
    unsigned seq;
    int fd, n = -1;
    ssize_t len;
    if (poll(&p, 1, 5000) != 1 || conv_of(l, path, 64) < 0) {
        return -1;
    }
    strcpy(strrchr(path, '/'), "/status");
    if ((fd = open(path, O_RDONLY)) < 0) {
        return -1;
    }
    len = read(fd, st, sizeof st - 1);
    close(fd);
    st[len < 0 ? 0 : len] = '\0';
    if (sscanf(st, "accepted %d %*s %u", &n, &seq) != 2) {
        return -1;
    }
    *strrchr(path, '/') = '\0';
    snprintf(door, 64, "%.48s.%u", path, seq);
    return n;
}

/* A connection to listener `l` that nobody accepts: its number, its
 * connecting end into `c` and its `door` (offered); or -1. */
static int unaccepted(int l, int *c, char *door) {
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(SHUT_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    *c = tcp_socket();
    return l < 0 || *c < 0 || connect(*c, (struct sockaddr *)&sin, sizeof sin) < 0 ? -1 : offered(l, door);
}

/* accept() reads what is offered, then opens it. The
 * listener shut down in between (by a process it is shared with), netd
 * gave the number out again under that fd. */
static int offer_keeps_number(void) {
    char path[64], door[64];
    int c, c2, s2, l2, old, n;
    int l = shut_listener();
    int first = unaccepted(l, &c, door);
    if (first < 0 || (old = open(door, O_RDWR)) < 0) {
        return fail("an open of a connection offered");
    }
    if (shutdown(l, SHUT_RDWR) != 0) {
        return fail("shutdown of a listener with a connection offered");
    }
    /* The port is free once netd has done it. */
    if ((l2 = shut_listener()) < 0 || shut_connection(l2, &c2, &s2) < 0) {
        return fail("a connection after a listener shut down");
    }
    if (conv_of(s2, path, sizeof path) < 0 || sscanf(path, "/net/tcp/%d/", &n) != 1) {
        return fail("an accepted socket's conversation");
    }
    if (n == first) {
        printf("[ FAIL ] netconv %s accepted with an fd open on the number\n", path);
        return 1;
    }
    close(old);
    if (!carries(c2, s2) || !carries(s2, c2)) {
        return fail("a connection beside one whose listener was shut down");
    }
    close(l);
    close(c);
    close(c2);
    close(s2);
    close(l2);
    /* Those nobody opened leave nothing behind. */
    for (int i = 0; i < HELD; i++) {
        l = shut_listener();
        if (unaccepted(l, &c, door) < 0) {
            return fail("a connection to close unaccepted");
        }
        close(l);
        close(c);
    }
    l = shut_listener();
    n = unaccepted(l, &c, door);
    close(l);
    close(c);
    if (n < 0 || n >= first + HELD) {
        printf("[ FAIL ] netconv number %d after %d, %d closed unaccepted\n", n, first, HELD);
        return 1;
    }
    return 0;
}

/* An accept() that read its listener's offer and opens it only once the
 * listener is shut down and the number another listener's connection: it
 * gets nothing, whether it has fds to spare or one, and the other listener
 * its connection, once. */
static int stale_offer(void) {
    static int fds[4096];
    char door[64], door2[64], path[64], now[64];
    int l, l2, c, c2, s2, n, n2, bad = 0;
    struct pollfd p = { -1, POLLIN, 0 };
    /* The lowest free number is given out: the first one's, unless
     * another process got in between. */
    for (int tries = 0;; tries++) {
        l = shut_listener();
        n = unaccepted(l, &c, door);
        if (n < 0 || shutdown(l, SHUT_RDWR) != 0) {
            return fail("a listener shut down with a connection offered");
        }
        l2 = shut_listener();
        n2 = unaccepted(l2, &c2, door2);
        close(c);
        if (n2 == n) {
            break;
        }
        if (n2 < 0 || tries == 20) {
            return fail("a second connection on the number of the first");
        }
        close(l);
        close(l2);
        close(c2);
    }
    snprintf(path, sizeof path, "/net/tcp/%d/data", n);
    for (int spare = 0; spare < 2; spare++) {
        int k = 0;
        while (!spare && k < 4096 && (fds[k] = dup(0)) >= 0) {
            k++;
        }
        if (k > 0) {
            close(fds[--k]);
        }
        int byoffer = open(door, O_RDWR);
        close(byoffer);
        int byname = open(path, O_RDWR);
        close(byname);
        while (k > 0) {
            close(fds[--k]);
        }
        if (byoffer >= 0 || byname >= 0) {
            printf("[ FAIL ] netconv %s opened, another listener's to accept (%s)\n",
                byoffer >= 0 ? door : path, spare ? "fds to spare" : "one fd free");
            bad = 1;
        }
    }
    /* Nor is it anybody's to call taken: that is netfs's to say. */
    snprintf(now, sizeof now, "/net/tcp/%d/ctl", atoi(door2 + strlen("/net/tcp/")));
    char taken[32];
    snprintf(taken, sizeof taken, "taken %s", strchr(door2, '.') + 1);
    int ctl = open(now, O_WRONLY);
    if (ctl < 0 || write(ctl, taken, strlen(taken)) >= 0) {
        printf("[ FAIL ] netconv \"%s\" to %s was let through\n", taken, now);
        bad = 1;
    }
    close(ctl);
    p.fd = l2;
    if (poll(&p, 1, 5000) != 1 || (s2 = accept(l2, NULL, NULL)) < 0) {
        return fail("accept of a connection a stale accept tried to open");
    }
    if (conv_of(s2, now, sizeof now) < 0 || strcmp(now, path) != 0 || !carries(c2, s2) || !carries(s2, c2)) {
        return fail("a connection a stale accept tried to open");
    }
    /* Accepted, it is not another accept()'s as well. */
    int again = open(door2, O_RDWR);
    close(again);
    if (again >= 0 || !carries(c2, s2) || !carries(s2, c2)) {
        printf("[ FAIL ] netconv %s opened twice\n", door2);
        bad = 1;
    }
    close(l);
    close(l2);
    close(c2);
    close(s2);
    return bad;
}

/* The connections of a listener two processes accept from: each is one
 * process's, and both accepts end with EINVAL when it is shut down. */
static int shared_listener(void) {
    int l = shut_listener(), got[2], c, bad = 0, n = 0;
    struct sockaddr_in sin;
    pid_t pids[2];
    char r;
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(SHUT_PORT);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (l < 0 || pipe(got) < 0) {
        return fail("a listener to share");
    }
    for (int i = 0; i < 2; i++) {
        if ((pids[i] = fork()) < 0) {
            return fail("a process to accept");
        }
        if (pids[i] == 0) {
            int s;
            while ((s = accept(l, NULL, NULL)) >= 0) {
                struct pollfd p = { s, POLLIN, 0 };
                r = poll(&p, 1, 5000) == 1 && read(s, &r, 1) == 1 ? 'y' : 'n';
                (void)write(got[1], &r, 1);
                (void)write(s, "x", 1);
                close(s);
            }
            _exit(errno == EINVAL ? 0 : 1);
        }
    }
    close(got[1]);
    for (int i = 0; i < SHARED; i++) {
        struct pollfd p = { -1, POLLIN, 0 };
        c = p.fd = tcp_socket();
        if (c < 0 || connect(c, (struct sockaddr *)&sin, sizeof sin) < 0 || write(c, "x", 1) != 1
            || poll(&p, 1, 5000) != 1 || read(c, &r, 1) != 1) {
            printf("[ FAIL ] netconv connection %d to a listener two processes share (errno %d)\n", i, errno);
            bad = 1;
            i = SHARED;
        }
        close(c);
    }
    if (shutdown(l, SHUT_RDWR) != 0) {
        return fail("shutdown of a listener two processes share");
    }
    for (int i = 0; i < 2; i++) {
        int st = -1, tries = 0;
        while (waitpid(pids[i], &st, WNOHANG) == 0 && tries++ < 100) {
            usleep(100 * 1000);
        }
        if (tries > 100) {
            kill(pids[i], SIGKILL);
            waitpid(pids[i], &st, 0);
        }
        if (st != 0) {
            printf("[ FAIL ] netconv accept on a listener shut down: status %#x\n", st);
            bad = 1;
        }
    }
    while (read(got[0], &r, 1) == 1) {
        n += r == 'y' ? 1 : SHARED;
    }
    if (n != SHARED) {
        printf("[ FAIL ] netconv connections accepted twice (%d for %d)\n", n, SHARED);
        bad = 1;
    }
    close(got[0]);
    close(l);
    return bad;
}

/* A listener of the family, on SHUT_PORT or a name, or -1. */
static int family_listener(int family) {
    struct sockaddr_un sun = { .sun_family = AF_UNIX, .sun_path = "/tmp/netconv" };
    int l;
    if (family == AF_INET) {
        return shut_listener();
    }
    l = socket(AF_UNIX, SOCK_STREAM, 0);
    if (l >= 0 && (bind(l, (struct sockaddr *)&sun, sizeof sun) < 0 || listen(l, 4) < 0)) {
        close(l);
        return -1;
    }
    return l;
}

/* A connection to that listener `l`, offered to it: the connecting end, or -1. */
static int family_connect(int family, int l) {
    struct sockaddr_un sun = { .sun_family = AF_UNIX, .sun_path = "/tmp/netconv" };
    struct pollfd p = { l, POLLIN, 0 };
    char door[64];
    int c;
    if (family == AF_INET) {
        return unaccepted(l, &c, door) < 0 ? -1 : c;
    }
    c = socket(AF_UNIX, SOCK_STREAM, 0);
    return c < 0 || connect(c, (struct sockaddr *)&sun, sizeof sun) < 0 || poll(&p, 1, 5000) != 1 ? -1 : c;
}

/* A process that accepts from unix listener `l`, once it can read a byte
 * of `go`, and answers on what it gets: 0 when that were `want` connections
 * and then EINVAL. */
static pid_t accepts_until_shut(int l, int go, int want) {
    pid_t pid = fork();
    if (pid == 0) {
        char b;
        int s, n = 0;
        if (read(go, &b, 1) != 1) {
            _exit(2);
        }
        while ((s = accept(l, NULL, NULL)) >= 0) {
            n += read(s, &b, 1) == 1 && write(s, &b, 1) == 1;
            close(s);
        }
        _exit(errno == EINVAL && n == want ? 0 : 1);
    }
    return pid;
}

/* A unix listener shut down by another process than the one that accepts,
 * which waits already (`queued` 0) or has a connection to take first. */
static int unix_shut(int queued) {
    struct sockaddr_un sun = { .sun_family = AF_UNIX, .sun_path = "/tmp/netconv" };
    int l = family_listener(AF_UNIX), go[2], c = -1, st = -1, tries = 0, bad = 0, next;
    struct pollfd p = { l, POLLIN, 0 };
    char b = 'x';
    pid_t pid;
    if (l < 0 || pipe(go) < 0 || (queued && (c = family_connect(AF_UNIX, l)) < 0)
        || (pid = accepts_until_shut(l, go[0], queued)) < 0) {
        return fail("a unix listener to shut down");
    }
    if (!queued) {
        (void)write(go[1], &b, 1);
        usleep(500 * 1000);
    }
    if (shutdown(l, SHUT_RDWR) != 0) {
        return fail("shutdown of a unix listener");
    }
    if (queued) {
        (void)write(go[1], &b, 1);
        p.fd = c;
        if (write(c, "q", 1) != 1 || poll(&p, 1, 5000) != 1 || read(c, &b, 1) != 1 || b != 'q') {
            bad = fail("a connection queued on a unix listener shut down");
        }
        close(c);
        p.fd = l;
    }
    while (waitpid(pid, &st, WNOHANG) == 0 && tries++ < 50) {
        usleep(100 * 1000);
    }
    if (tries > 50) {
        kill(pid, SIGKILL);
        waitpid(pid, &st, 0);
    }
    if (st != 0) {
        printf("[ FAIL ] netconv unix accept on a listener shut down: status %#x\n", st);
        bad = 1;
    }
    if (poll(&p, 1, 0) != 1) {
        bad = fail("poll of a unix listener shut down");
    }
    c = socket(AF_UNIX, SOCK_STREAM, 0);
    if (connect(c, (struct sockaddr *)&sun, sizeof sun) == 0 || errno != ECONNREFUSED) {
        bad = fail("a connection to a unix listener shut down");
    }
    close(c);
    if ((next = family_listener(AF_UNIX)) < 0) {
        bad = fail("the name of a unix listener shut down");
    }
    close(next);
    close(go[0]);
    close(go[1]);
    close(l);
    return bad;
}

/* The process that shuts a unix listener down drains it itself, by the fd
 * it shut down or by a copy the library has not seen yet. */
static int unix_shut_drained(int by_copy) {
    int l = family_listener(AF_UNIX), c = family_connect(AF_UNIX, l), a = l, s;
    struct pollfd p = { l, POLLIN, 0 };
    if (c < 0 || shutdown(l, SHUT_RDWR) != 0 || (by_copy && (a = dup(l)) < 0)) {
        return fail("a unix listener to shut down and drain");
    }
    if (poll(&p, 1, 0) != 1 || !(p.revents & POLLIN)) {
        return fail("poll of a unix listener shut down with one queued");
    }
    if ((s = accept(a, NULL, NULL)) < 0 || !carries(c, s) || !carries(s, c)) {
        return fail("accept of what was queued on a unix listener shut down here");
    }
    close(s);
    close(c);
    errno = 0;
    if ((s = accept(a, NULL, NULL)) >= 0 || errno != EINVAL) {
        return fail("accept on a unix listener shut down here and drained");
    }
    if (by_copy) {
        close(a);
    }
    close(l);
    return 0;
}

static int all_fds[4096];
static volatile int hogging;

/* Take every free fd but `spare`: how many. */
static int take_fds(int spare) {
    int n = 0;
    while (n < 4096 && (all_fds[n] = dup(0)) >= 0) {
        n++;
    }
    while (spare-- > 0 && n > 0) {
        close(all_fds[--n]);
    }
    return n;
}

static void give_fds(int n) {
    while (n > 0) {
        close(all_fds[--n]);
    }
}

static void *hog(void *arg) {
    while (hogging) {
        close(dup(0));
    }
    return arg;
}

/* An accept() that finds no fd free leaves the connection to the next. */
static int accept_without_fd(int family) {
    const char *what = family == AF_INET ? "TCP" : "unix";
    int l = family_listener(family), c = family_connect(family, l), s, n;
    time_t start = time(NULL);
    if (c < 0) {
        return fail("a connection to accept with no fd free");
    }
    n = take_fds(0);
    errno = 0;
    s = accept(l, NULL, NULL);
    int err = errno;
    give_fds(n);
    if (s >= 0 || err != EMFILE || time(NULL) - start > 5) {
        printf("[ FAIL ] netconv %s accept with no fd free: %d, errno %d, after %ld s\n",
            what, s, err, (long)(time(NULL) - start));
        return 1;
    }
    for (int i = 0; i <= HOGGED; i++) {
        struct pollfd p = { l, POLLIN, 0 };
        pthread_t t;
        /* The first is the one of the accept that failed. */
        if (i > 0) {
            if ((c = family_connect(family, l)) < 0) {
                return fail("a connection to accept beside a thread that takes the fd");
            }
            n = take_fds(1);
            hogging = 1;
            if (pthread_create(&t, NULL, hog, NULL) != 0) {
                return fail("a thread that takes the fd");
            }
        }
        start = time(NULL);
        while ((s = poll(&p, 1, 1000) == 1 ? accept(l, NULL, NULL) : -1) < 0 && time(NULL) - start < 5) {
        }
        if (i > 0) {
            hogging = 0;
            pthread_join(t, NULL);
            give_fds(n);
        }
        if (s < 0 || !carries(c, s) || !carries(s, c)) {
            printf("[ FAIL ] netconv %s connection %d lost by an accept with no fd free\n", what, i);
            return 1;
        }
        close(s);
        close(c);
    }
    close(l);
    return 0;
}

/* A listen() on a listener with a connection to accept (by a process that
 * shares it: its library does not know) leaves the connection offered. */
static int listened_twice(void) {
    char door[64], cmd[32];
    int l = shut_listener(), c, s, ctl;
    struct pollfd p = { l, POLLIN, 0 };
    if (unaccepted(l, &c, door) < 0) {
        return fail("a connection before the second listen");
    }
    strcpy(strrchr(door, '.'), "/ctl");
    snprintf(cmd, sizeof cmd, "announce 127.0.0.1!%d", SHUT_PORT);
    if ((ctl = open(door, O_RDWR)) < 0 || write(ctl, cmd, strlen(cmd)) != (ssize_t)strlen(cmd)) {
        return fail("the second listen");
    }
    close(ctl);
    usleep(300 * 1000);
    if (poll(&p, 1, 5000) != 1 || (s = accept(l, NULL, NULL)) < 0 || !carries(c, s) || !carries(s, c)) {
        return fail("the connection a second listen came after");
    }
    close(s);
    close(c);
    close(l);
    return 0;
}

static struct {
    int l, s, err;
    volatile int in, done;
} late;

static void *accept_late(void *arg) {
    late.in = 1;
    late.s = accept(late.l, NULL, NULL);
    late.err = errno;
    late.done = 1;
    return arg;
}

/* A listener closed while another thread waits in accept() on it: the
 * accept ends, and does not take the connection of the next listener,
 * which has the number and the fd. */
static int closed_under_accept(int family) {
    const char *what = family == AF_INET ? "TCP" : "unix";
    pthread_t t;
    int l, c, s;
    late.in = late.done = 0;
    late.l = family_listener(family);
    if (late.l < 0 || pthread_create(&t, NULL, accept_late, NULL) != 0) {
        return fail("a thread to accept");
    }
    while (!late.in) {
        usleep(1000);
    }
    usleep(500 * 1000);
    close(late.l);
    /* netd gives a number back once it has done the close. */
    usleep(300 * 1000);
    l = family_listener(family);
    c = family_connect(family, l);
    for (int i = 0; i < 50 && !late.done; i++) {
        usleep(100 * 1000);
    }
    if (c < 0 || !late.done || late.s >= 0 || late.err != EBADF) {
        printf("[ FAIL ] netconv %s accept on a listener closed under it: %s %d, errno %d\n",
            what, late.done ? "got" : "waits", late.s, late.err);
        return 1;
    }
    pthread_join(t, NULL);
    if ((s = accept(l, NULL, NULL)) < 0 || !carries(c, s) || !carries(s, c)) {
        return fail("a connection to the listener after one closed under an accept");
    }
    close(s);
    close(c);
    close(l);
    return 0;
}

/* An open of the `data` of `a` that finds no free fd leaves the connection
 * of `a` and `b` as it was, and its last close still ends it. */
static int full_table(int a, int b, const char *what) {
    static int fds[4096];
    char path[64];
    int n = 0, extra;
    if (conv_of(a, path, sizeof path) < 0) {
        return fail("a socket's conversation");
    }
    while (n < 4096 && (fds[n] = dup(0)) >= 0) {
        n++;
    }
    extra = open(path, O_RDWR);
    while (n > 0) {
        close(fds[--n]);
    }
    if (extra >= 0) {
        return fail("an open with no fd free");
    }
    if (!carries(a, b) || !carries(b, a)) {
        printf("[ FAIL ] netconv %s ended by an open that failed\n", what);
        return 1;
    }
    /* /net/tcp/05/data is not another file of conversation 5. */
    extra = (int)(strrchr(path, '/') - path);
    while (path[extra - 1] != '/') {
        extra--;
    }
    memmove(path + extra + 1, path + extra, strlen(path + extra) + 1);
    path[extra] = '0';
    close(open(path, O_RDWR));
    if (!carries(a, b) || !carries(b, a)) {
        printf("[ FAIL ] netconv %s ended by a close of %s\n", what, path);
        return 1;
    }
    close(a);
    if (!ended(b)) {
        printf("[ FAIL ] netconv %s outlived its last close\n", what);
        return 1;
    }
    close(b);
    return 0;
}

static int failed_open_ends_nothing(void) {
    int c, s, u[2];
    int l = shut_listener();
    if (l < 0 || shut_connection(l, &c, &s) < 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, u) < 0) {
        return fail("connections to open again");
    }
    close(l);
    /* Both, whichever fails. */
    return full_table(c, s, "a TCP connection") | full_table(u[0], u[1], "a unix connection");
}

/* A child opens the `data` of a socket as this process closes its only fd:
 * the open fails, or the connection lives on under the child's fd. */
static int open_beside_last_close(void) {
    int go[2], done[2];
    char path[64], r;
    pid_t pid;
    if (pipe(go) < 0 || pipe(done) < 0 || (pid = fork()) < 0) {
        return fail("a child to open sockets");
    }
    if (pid == 0) {
        close(go[1]);
        while (read(go[0], path, sizeof path) == sizeof path) {
            int fd = open(path, O_RDWR);
            r = fd < 0 ? 'n' : write(fd, "x", 1) == 1 ? 'y' : 'e';
            close(fd);
            (void)write(done[1], &r, 1);
        }
        _exit(0);
    }
    close(go[0]);
    close(done[1]);
    int ends[3] = { 0, 0, 0 };
    for (int i = 0; i < RACES; i++) {
        int u[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, u) < 0 || conv_of(u[0], path, sizeof path) < 0) {
            return fail("a socket to close");
        }
        (void)write(go[1], path, sizeof path);
        for (volatile int spin = 0; spin < i % 64 * 500; spin++) {
        }
        close(u[0]);
        if (read(done[0], &r, 1) != 1) {
            return fail("the child that opens sockets");
        }
        ends[r == 'n' ? 0 : r == 'y' ? 1 : 2]++;
        close(u[1]);
    }
    close(go[1]);
    close(done[0]);
    waitpid(pid, NULL, 0);
    if (ends[2] != 0) {
        printf("[ FAIL ] netconv %d of %d opens beside the last close got a dead fd (%d refused)\n",
            ends[2], RACES, ends[0]);
        return 1;
    }
    return 0;
}

int main(void) {
    struct sockaddr_in sin;
    int fds[HELD];
    int fd;

    fd = tcp_socket();
    if (fd < 0) {
        return fail("socket");
    }
    memset(&sin, 0, sizeof sin);
    sin.sin_family = AF_INET;
    sin.sin_port = htons(6000);
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    errno = 0;
    if (connect(fd, (struct sockaddr *)&sin, sizeof sin) == 0 || errno != ECONNREFUSED) {
        return fail("loopback connect not refused");
    }
    close(fd);

    for (int i = 0; i < CHURN; i++) {
        fd = tcp_socket();
        if (fd < 0) {
            printf("[ FAIL ] netconv socket %d of the churn (errno %d)\n", i, errno);
            return 1;
        }
        close(fd);
    }
    for (int i = 0; i < HELD; i++) {
        fds[i] = tcp_socket();
        if (fds[i] < 0) {
            printf("[ FAIL ] netconv held socket %d (errno %d)\n", i, errno);
            return 1;
        }
    }
    for (int i = 0; i < HELD; i++) {
        close(fds[i]);
    }
    if (burst() != 0 || accept_beside_clones() != 0 || shut_keeps_number() != 0) {
        return 1;
    }
    /* All, whichever fails. */
    int closed = 0;
    for (int i = 0; i < CLOSED; i++) {
        closed |= closed_under_accept(AF_INET);
    }
    if (failed_open_ends_nothing() | open_beside_last_close() | offer_keeps_number() | stale_offer()
        | shared_listener() | accept_without_fd(AF_INET) | accept_without_fd(AF_UNIX)
        | listened_twice() | closed | closed_under_accept(AF_UNIX)
        | unix_shut(0) | unix_shut(1)
        | unix_shut_drained(0) | unix_shut_drained(1)) {
        return 1;
    }
    printf("[ OK ] netconv\n");
    return 0;
}
