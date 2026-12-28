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
 * both gave out the same number (issue #887). Prints
 * [ OK ] netconv.
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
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
    if (burst() != 0 || accept_beside_clones() != 0) {
        return 1;
    }
    printf("[ OK ] netconv\n");
    return 0;
}
