/*
 * Boot smoke for the optional Linux compatibility layer. Built as a static-PIE
 * Linux binary against musl (not myos newlib) for each arch and run as
 * `linux linux-smoke`. Prints "LINUX-SMOKE OK" when every check passes.
 *
 * No printf: musl's printf needs the compiler runtime's quad-float helpers
 * on aarch64/riscv64, which this build does not ship.
 */
#define _GNU_SOURCE 1 /* memfd_create */
#include <arpa/inet.h>
#include <dirent.h>
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <setjmp.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/reboot.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/sendfile.h>
#include <sys/signalfd.h>
#include <ucontext.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/sysinfo.h>
#include <sys/timerfd.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <sys/auxv.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int failures;

static void out(const char *s) {
    write(1, s, strlen(s));
}

static void out_hex(unsigned long v) {
    char b[19], *p = b + sizeof b;
    do {
        *--p = "0123456789abcdef"[v & 15];
        v >>= 4;
    } while (v);
    *--p = 'x';
    *--p = '0';
    write(1, p, b + sizeof b - p);
}

static void check(int ok, const char *what) {
    out(ok ? "ok: " : "FAIL: ");
    out(what);
    out("\n");
    if (!ok) {
        failures++;
    }
}

static volatile sig_atomic_t got_sig, got_info_sig, got_uc;

static void on_sig(int sig) {
    got_sig = sig;
}

static void on_siginfo(int sig, siginfo_t *info, void *uc) {
    got_sig = sig;
    got_info_sig = info->si_signo;
    got_uc = uc != NULL;
}

static void handle(int sig, int flags) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_sig;
    sa.sa_flags = flags;
    sigaction(sig, &sa, NULL);
}

/* A child that signals this process after a short delay, then writes one
 * byte into the pipe. Returns its pid. */
static pid_t poke_later(int sig, int wfd) {
    pid_t c = fork();
    if (c == 0) {
        usleep(50000);
        kill(getppid(), sig);
        usleep(50000);
        write(wfd, "x", 1);
        _exit(0);
    }
    return c;
}

/* Blocking read interrupted by a caught signal: EINTR without SA_RESTART,
 * a transparent restart with it. */
static void check_interrupted_read(int restart) {
    int p[2];
    char ch = 0;
    int status;
    if (pipe(p) != 0) {
        check(0, "pipe");
        return;
    }
    handle(SIGUSR1, restart ? SA_RESTART : 0);
    got_sig = 0;
    pid_t c = poke_later(SIGUSR1, p[1]);
    ssize_t n = read(p[0], &ch, 1);
    if (restart) {
        check(n == 1 && ch == 'x' && got_sig == SIGUSR1, "SA_RESTART read resumes after handler");
    } else {
        int e = errno;
        check(n == -1 && e == EINTR && got_sig == SIGUSR1, "read interrupted by handler: EINTR");
        n = read(p[0], &ch, 1);
        check(n == 1 && ch == 'x', "read after EINTR");
    }
    waitpid(c, &status, 0);
    close(p[0]);
    close(p[1]);
}

/* Threads: shared memory, a mutex and a condition variable, thread-local
 * storage, thread ids, join. */
#define NTHREADS 4
#define ROUNDS 1000
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static int counter, arrived;
static __thread long tls_id = -1;
static long tids[NTHREADS];

static void *worker(void *arg) {
    tls_id = (long)arg;
    tids[tls_id] = syscall(SYS_gettid);
    for (int i = 0; i < ROUNDS; i++) {
        pthread_mutex_lock(&lock);
        counter++;
        pthread_mutex_unlock(&lock);
    }
    /* Wait for the others, so all run at once (an ended thread's id may be
     * reused). */
    pthread_mutex_lock(&lock);
    arrived++;
    pthread_cond_broadcast(&cond);
    while (arrived < NTHREADS) {
        pthread_cond_wait(&cond, &lock);
    }
    pthread_mutex_unlock(&lock);
    /* Each thread still sees its own thread-local value. */
    return (void *)(long)(tls_id == (long)arg);
}

static void *blocker(void *arg) {
    (void)arg;
    pthread_mutex_lock(&lock);
    for (;;) {
        pthread_cond_wait(&cond, &lock);
    }
}

static void *exiter(void *arg) {
    (void)arg;
    exit(9);
}

static void check_threads(void) {
    pthread_t t[NTHREADS];
    int ok = 1;
    for (long i = 0; i < NTHREADS; i++) {
        ok &= pthread_create(&t[i], NULL, worker, (void *)i) == 0;
    }
    pthread_mutex_lock(&lock);
    while (ok && arrived < NTHREADS) {
        pthread_cond_wait(&cond, &lock);
    }
    pthread_mutex_unlock(&lock);
    for (int i = 0; i < NTHREADS; i++) {
        void *r = NULL;
        ok &= pthread_join(t[i], &r) == 0 && r == (void *)1;
    }
    check(ok && counter == NTHREADS * ROUNDS && tls_id == -1, "threads: mutex, condvar, TLS, join");
    int ids = syscall(SYS_gettid) == getpid();
    for (int i = 0; i < NTHREADS; i++) {
        for (int j = 0; j < i; j++) {
            ids &= tids[i] != tids[j];
        }
        ids &= tids[i] > 0 && tids[i] != getpid();
    }
    check(ids, "thread ids");

    /* exit() from one thread ends the process while another one waits. */
    pid_t c = fork();
    if (c == 0) {
        pthread_t b, e;
        pthread_create(&b, NULL, blocker, NULL);
        pthread_create(&e, NULL, exiter, NULL);
        pthread_join(b, NULL);
        _exit(1);
    }
    int st = 0;
    check(c > 0 && waitpid(c, &st, 0) == c && WIFEXITED(st) && WEXITSTATUS(st) == 9,
          "exit from a thread ends the process");
}

/* What a toolchain (cargo, rustc and its allocator, libcurl, SQLite) asks
 * of the layer besides the basics. */
static void check_shared_memory(void) {
    const char *name = "/linux-smoke";
    int fd, status;
    char *p, buf[8] = {0};
    pid_t pid;

    shm_unlink(name);
    fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    check(fd >= 0 && ftruncate(fd, 4096) == 0, "shm_open");
    p = fd < 0 ? MAP_FAILED : mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(p != MAP_FAILED, "mmap MAP_SHARED of a segment");
    if (p != MAP_FAILED) {
        strcpy(p, "parent");
        pid = fork();
        if (pid == 0) {
            int cfd = shm_open(name, O_RDWR, 0);
            char *c = cfd < 0 ? MAP_FAILED : mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, cfd, 0);
            if (c == MAP_FAILED || strcmp(c, "parent") != 0) {
                _exit(1);
            }
            strcpy(c + 100, "child");
            _exit(0);
        }
        check(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0 && strcmp(p + 100, "child") == 0,
              "a segment shared by name with a forked child");
        munmap(p, 4096);
    }
    check(shm_unlink(name) == 0 && shm_open(name, O_RDWR, 0) < 0 && errno == ENOENT, "shm_unlink");
    if (fd >= 0) {
        close(fd);
    }

    fd = memfd_create("linux-smoke", MFD_CLOEXEC);
    check(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC && ftruncate(fd, 4096) == 0, "memfd_create");
    p = fd < 0 ? MAP_FAILED : mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(p != MAP_FAILED, "mmap a memfd");
    if (p != MAP_FAILED) {
        strcpy(p, "memfd");
        check(pread(fd, buf, 6, 0) == 6 && strcmp(buf, "memfd") == 0, "read() of a memfd sees the mapping's store");
        munmap(p, 4096);
    }
    if (fd >= 0) {
        close(fd);
    }

    p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(p != MAP_FAILED && p[0] == 0, "mmap MAP_SHARED | MAP_ANONYMOUS");
    if (p != MAP_FAILED) {
        pid = fork();
        if (pid == 0) {
            strcpy(p, "anon");
            _exit(0);
        }
        check(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0 && strcmp(p, "anon") == 0,
              "an anonymous shared mapping shared with a forked child");
        munmap(p, 4096);
    }
}

/* A `sockaddr_un` for `name` (a leading '@': abstract) and its length. */
static socklen_t un_addr(struct sockaddr_un *a, const char *name) {
    memset(a, 0, sizeof *a);
    a->sun_family = AF_UNIX;
    strcpy(a->sun_path, name);
    if (name[0] == '@') {
        a->sun_path[0] = '\0';
        return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(name));
    }
    return (socklen_t)(offsetof(struct sockaddr_un, sun_path) + strlen(name) + 1);
}

static int un_listener(const char *name) {
    struct sockaddr_un a;
    socklen_t len = un_addr(&a, name);
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd >= 0 && (bind(fd, (struct sockaddr *)&a, len) < 0 || listen(fd, 4) < 0)) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    return fd;
}

static int un_connect(const char *name);

/* A listener shut down by another process than the one in accept: EINVAL
 * there, and no more connections. */
static void un_shut(void) {
    int ls = un_listener("@linux-shut"), st = -1, tries = 0;
    pid_t pid = fork();
    if (pid == 0) {
        _exit(accept(ls, NULL, NULL) >= 0 || errno != EINVAL);
    }
    usleep(500 * 1000);
    check(ls >= 0 && shutdown(ls, SHUT_RDWR) == 0, "AF_UNIX shutdown of a listener");
    while (waitpid(pid, &st, WNOHANG) == 0 && tries++ < 50) {
        usleep(100 * 1000);
    }
    if (tries > 50) {
        kill(pid, SIGKILL);
        waitpid(pid, &st, 0);
    }
    check(st == 0, "AF_UNIX accept on a listener another process shut down: EINVAL");
    check(un_connect("@linux-shut") < 0 && errno == ECONNREFUSED, "AF_UNIX connect to a listener shut down");
    close(ls);
}

static int un_connect(const char *name) {
    struct sockaddr_un a;
    socklen_t len = un_addr(&a, name);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd >= 0 && connect(fd, (struct sockaddr *)&a, len) < 0) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    return fd;
}

/* Whether `fd`'s name (`peer`: its peer's) is `name`. */
static int un_named(int fd, int peer, const char *name) {
    struct sockaddr_un a, want;
    socklen_t len = sizeof a, wlen = un_addr(&want, name);
    int r = peer ? getpeername(fd, (struct sockaddr *)&a, &len) : getsockname(fd, (struct sockaddr *)&a, &len);
    return r == 0 && len == wlen && memcmp(&a, &want, wlen) == 0;
}

/* AF_UNIX listeners and clients (/net/unix): a second listener of a name
 * and a connect to an unknown one are refused, a nonblocking accept with
 * nothing queued says EAGAIN, poll sees a queued connection; a forked
 * client and the accepted socket exchange a greeting and see each other's
 * names; an abstract name works too. */
/* SCM_RIGHTS: send `data` (one byte) with the fds `fds`. */
static int send_fds(int sock, char data, const int *fds, int n) {
    union {
        char buf[CMSG_SPACE(4 * sizeof(int))];
        struct cmsghdr align;
    } u;
    struct iovec iov = {&data, 1};
    struct msghdr m;
    memset(&m, 0, sizeof m);
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    if (n > 0) {
        memset(&u, 0, sizeof u);
        m.msg_control = u.buf;
        m.msg_controllen = CMSG_SPACE(n * sizeof(int));
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(n * sizeof(int));
        memcpy(CMSG_DATA(c), fds, n * sizeof(int));
    }
    return sendmsg(sock, &m, 0) == 1 ? 0 : -1;
}

/* Receive up to `len` bytes and up to `room` fds (the control buffer's
 * room): the bytes, with the fds in `fds`, their count in `*n` and the
 * message flags in `*flags`. */
static int recv_fds(int sock, char *buf, int len, int *fds, int room, int *n, int *flags) {
    union {
        char buf[CMSG_SPACE(4 * sizeof(int))];
        struct cmsghdr align;
    } u;
    struct iovec iov = {buf, (size_t)len};
    struct msghdr m;
    memset(&m, 0, sizeof m);
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = u.buf;
    /* Exactly `room` fds' worth: CMSG_SPACE would round up to room for more. */
    m.msg_controllen = room > 0 ? CMSG_LEN(room * sizeof(int)) : 0;
    if (room == 0) {
        m.msg_control = NULL;
    }
    int r = (int)recvmsg(sock, &m, 0);
    *n = 0;
    *flags = m.msg_flags;
    for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); r >= 0 && c != NULL; c = CMSG_NXTHDR(&m, c)) {
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) {
            int k = (int)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
            memcpy(fds + *n, CMSG_DATA(c), k * sizeof(int));
            *n += k;
        }
    }
    return r;
}

/* Seals on a memfd (glycin's image loaders seal the ones they pass back):
 * kept and reported, those of the memfd whichever fd names it (one
 * received over a unix socket too); F_SEAL_SEAL stops more; a file that
 * is no memfd has none (EINVAL). */
static const char *memfd_seals(void) {
    const int all = F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_WRITE | F_SEAL_SEAL;
    int fd = memfd_create("linux-smoke-seals", MFD_CLOEXEC | MFD_ALLOW_SEALING);
    int sv[2], got[4], n = 0, fl;
    char c;
    if (fd < 0) {
        return "seals: memfd_create(MFD_ALLOW_SEALING)";
    }
    if (fcntl(fd, F_GET_SEALS) != 0) {
        return "seals: none on a new memfd";
    }
    if (fcntl(fd, F_ADD_SEALS, F_SEAL_GROW) != 0 || fcntl(fd, F_GET_SEALS) != F_SEAL_GROW) {
        return "seals: F_ADD_SEALS kept";
    }
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0 || send_fds(sv[0], 's', &fd, 1) != 0 ||
        recv_fds(sv[1], &c, 1, got, 4, &n, &fl) != 1 || n != 1) {
        return "seals: send a memfd";
    }
    if (fcntl(got[0], F_ADD_SEALS, F_SEAL_SHRINK | F_SEAL_WRITE | F_SEAL_SEAL) != 0) {
        return "seals: F_ADD_SEALS on the received memfd";
    }
    if (fcntl(got[0], F_GET_SEALS) != all || fcntl(fd, F_GET_SEALS) != all) {
        return "seals: the memfd's, whichever fd names it";
    }
    if (fcntl(fd, F_ADD_SEALS, F_SEAL_GROW) != -1 || errno != EPERM) {
        return "seals: F_SEAL_SEAL stops more";
    }
    close(got[0]);
    close(sv[0]);
    close(sv[1]);
    close(fd);
    fd = open("/tmp/linux-smoke-seals", O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0 || fcntl(fd, F_GET_SEALS) != -1 || errno != EINVAL) {
        return "seals: none on a file";
    }
    close(fd);
    unlink("/tmp/linux-smoke-seals");
    return NULL;
}

/* The sender's pid of what a read returns (SO_PASSCRED, SCM_CREDENTIALS):
 * how WebKit learns its web process's pid. A read never returns two
 * senders' bytes. */
static pid_t recv_cred(int sock) {
    char c, control[CMSG_SPACE(sizeof(struct ucred))];
    struct iovec iov = { &c, 1 };
    struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control };
    if (recvmsg(sock, &msg, 0) != 1) {
        return -1;
    }
    struct cmsghdr *h = CMSG_FIRSTHDR(&msg);
    if (h == NULL || h->cmsg_level != SOL_SOCKET || h->cmsg_type != SCM_CREDENTIALS ||
        h->cmsg_len != CMSG_LEN(sizeof(struct ucred))) {
        return -1;
    }
    struct ucred cred;
    memcpy(&cred, CMSG_DATA(h), sizeof cred);
    return cred.uid == 0 && cred.gid == 0 ? cred.pid : -1;
}

static const char *pass_creds(void) {
    int sv[2], on = 1, got = 0;
    socklen_t len = sizeof got;
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0 || setsockopt(sv[0], SOL_SOCKET, SO_PASSCRED, &on, sizeof on) != 0 ||
        getsockopt(sv[0], SOL_SOCKET, SO_PASSCRED, &got, &len) != 0 || got != 1) {
        return "SCM_CREDENTIALS: SO_PASSCRED";
    }
    /* The peer's pidfd is not there, as on a kernel without it: an answer of
     * 0 would be taken for a pidfd (zbus then closes fd 0, its stdin). */
    if (getsockopt(sv[0], SOL_SOCKET, 77 /* SO_PEERPIDFD */, &got, &len) != -1 || errno != ENOPROTOOPT) {
        return "SO_PEERPIDFD: ENOPROTOOPT";
    }
    pid_t pid = fork();
    if (pid == 0) {
        _exit(write(sv[1], "k", 1) != 1);
    }
    int status = 0;
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0 ||
        write(sv[1], "p", 1) != 1) {
        return "SCM_CREDENTIALS: a child writes";
    }
    if (recv_cred(sv[0]) != pid) {
        return "SCM_CREDENTIALS: the child's pid";
    }
    if (recv_cred(sv[0]) != getpid()) {
        return "SCM_CREDENTIALS: the next read, the parent's";
    }
    close(sv[0]);
    close(sv[1]);
    return NULL;
}

/* Fds over a unix socket (SCM_RIGHTS): each comes with the message it was
 * sent with; a pipe end from a child that has exited still reads what the
 * child wrote; a socket received works; fds a too small control buffer
 * has no room for are closed (MSG_CTRUNC), and so are fds never received.
 * NULL, or what failed. */
static const char *pass_fds(void) {
    int sv[2], p[2], q[2], fds[4], n, flags;
    char buf[8];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        return "SCM_RIGHTS: socketpair";
    }
    pid_t pid = fork();
    if (pid == 0) {
        int kp[2];
        close(sv[0]);
        _exit(pipe(kp) != 0 || write(kp[1], "kid", 3) != 3 || send_fds(sv[1], 'A', &kp[0], 1) != 0);
    }
    int status = 0;
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return "SCM_RIGHTS: a child sends a pipe's read end";
    }
    if (recv_fds(sv[0], buf, sizeof buf, fds, 4, &n, &flags) != 1 || buf[0] != 'A' || n != 1 || flags != 0
        || read(fds[0], buf, 3) != 3 || memcmp(buf, "kid", 3) != 0) {
        return "SCM_RIGHTS: the pipe end, received after the child exited, reads";
    }
    close(fds[0]);

    /* Two messages with fds: each read takes its own. */
    if (pipe(p) != 0 || send_fds(sv[1], 'B', &p[0], 1) != 0 || send_fds(sv[1], 'C', &p[1], 1) != 0) {
        return "SCM_RIGHTS: send two messages";
    }
    if (recv_fds(sv[0], buf, sizeof buf, fds, 4, &n, &flags) != 1 || buf[0] != 'B' || n != 1) {
        return "SCM_RIGHTS: the first read stops before the second message's fds";
    }
    int r = fds[0];
    if (recv_fds(sv[0], buf, sizeof buf, fds, 4, &n, &flags) != 1 || buf[0] != 'C' || n != 1) {
        return "SCM_RIGHTS: the second read takes the second message's fds";
    }
    if (write(fds[0], "w", 1) != 1 || read(r, buf, 1) != 1 || buf[0] != 'w') {
        return "SCM_RIGHTS: both ends of a pipe received";
    }
    close(r);
    close(fds[0]);

    /* A socket received works. */
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, q) != 0 || send_fds(sv[1], 'D', &q[1], 1) != 0) {
        return "SCM_RIGHTS: send a socket";
    }
    close(q[1]);
    if (recv_fds(sv[0], buf, sizeof buf, fds, 4, &n, &flags) != 1 || n != 1 || write(fds[0], "s", 1) != 1
        || read(q[0], buf, 1) != 1 || buf[0] != 's') {
        return "SCM_RIGHTS: a socket received";
    }
    close(fds[0]);
    close(q[0]);

    /* Room for one of two: the other is closed. */
    int two[2] = {p[0], p[1]};
    if (send_fds(sv[1], 'E', two, 2) != 0 || recv_fds(sv[0], buf, sizeof buf, fds, 1, &n, &flags) != 1 || n != 1
        || !(flags & MSG_CTRUNC)) {
        return "SCM_RIGHTS: MSG_CTRUNC";
    }
    close(fds[0]);
    close(p[0]);
    close(p[1]);

    /* Never received: closed. The pipe's last write end goes with the
     * conversation, and its read end sees EOF. */
    if (pipe(p) != 0) {
        return "SCM_RIGHTS: pipe";
    }
    if (send_fds(sv[1], 'G', &p[1], 1) != 0) {
        return "SCM_RIGHTS: send a write end";
    }
    close(p[1]);
    close(sv[0]);
    close(sv[1]);
    if (read(p[0], buf, 1) != 0) {
        return "SCM_RIGHTS: fds never received are closed";
    }
    close(p[0]);
    return NULL;
}

/* Record sockets (SOCK_SEQPACKET): each write a record read whole, writev's
 * pieces one record, a record cut short says MSG_TRUNC, one over 8 KiB is
 * EMSGSIZE, a record socket received in SCM_RIGHTS is
 * still one, and a stream client of a record listener is refused. NULL, or
 * what failed. */
static const char *seqpacket(void) {
    static char big[9000];
    char buf[64];
    int sv[2], q[2], fds[4], n, flags, type = 0;
    socklen_t len = sizeof type;
    if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sv) != 0
        || getsockopt(sv[0], SOL_SOCKET, SO_TYPE, &type, &len) != 0 || type != SOCK_SEQPACKET) {
        return "SOCK_SEQPACKET: socketpair, SO_TYPE";
    }
    if (write(sv[0], "one", 3) != 3 || write(sv[0], "three", 5) != 5 || read(sv[1], buf, sizeof buf) != 3
        || read(sv[1], buf, sizeof buf) != 5 || memcmp(buf, "three", 5) != 0) {
        return "SOCK_SEQPACKET: two writes are two records";
    }
    struct iovec iov[2] = {{"ab", 2}, {"cd", 2}};
    if (writev(sv[0], iov, 2) != 4 || read(sv[1], buf, sizeof buf) != 4 || memcmp(buf, "abcd", 4) != 0) {
        return "SOCK_SEQPACKET: writev's pieces are one record";
    }
    if (write(sv[0], "0123456789", 10) != 10 || write(sv[0], "next", 4) != 4
        || recv_fds(sv[1], buf, 4, fds, 0, &n, &flags) != 4 || !(flags & MSG_TRUNC)
        || read(sv[1], buf, sizeof buf) != 4 || memcmp(buf, "next", 4) != 0) {
        return "SOCK_SEQPACKET: MSG_TRUNC, then the next record";
    }
    errno = 0;
    if (write(sv[0], big, sizeof big) != -1 || errno != EMSGSIZE) {
        return "SOCK_SEQPACKET: EMSGSIZE";
    }
    if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, q) != 0 || send_fds(sv[0], 'R', &q[1], 1) != 0) {
        return "SOCK_SEQPACKET: send a record socket";
    }
    close(q[1]);
    if (recv_fds(sv[1], buf, sizeof buf, fds, 4, &n, &flags) != 1 || n != 1 || writev(fds[0], iov, 2) != 4
        || read(q[0], buf, sizeof buf) != 4) {
        return "SOCK_SEQPACKET: a record socket received keeps records";
    }
    close(fds[0]);
    close(q[0]);
    close(sv[0]);
    close(sv[1]);
    struct sockaddr_un a;
    socklen_t alen = un_addr(&a, "/tmp/.linux-smoke-seq");
    int ls = socket(AF_UNIX, SOCK_SEQPACKET, 0);
    if (ls < 0 || bind(ls, (struct sockaddr *)&a, alen) != 0 || listen(ls, 4) != 0) {
        return "SOCK_SEQPACKET: a record listener";
    }
    int c = socket(AF_UNIX, SOCK_STREAM, 0);
    if (c < 0 || connect(c, (struct sockaddr *)&a, alen) == 0) {
        return "SOCK_SEQPACKET: a stream client of a record listener is refused";
    }
    close(c);
    close(ls);
    return NULL;
}

static void check_unix_sockets(void) {
    const char *name = "/tmp/.linux-smoke";
    int ls = un_listener(name);
    check(ls >= 0 && un_named(ls, 0, name), "AF_UNIX bind, listen, getsockname");
    check(un_listener(name) < 0 && errno == EADDRINUSE, "AF_UNIX listen: EADDRINUSE");
    check(un_connect("/tmp/.linux-smoke-none") < 0 && errno == ECONNREFUSED, "AF_UNIX connect: ECONNREFUSED");
    int fl = fcntl(ls, F_GETFL);
    check(fcntl(ls, F_SETFL, fl | O_NONBLOCK) == 0 && accept(ls, NULL, NULL) < 0 && errno == EAGAIN &&
              fcntl(ls, F_SETFL, fl) == 0,
          "AF_UNIX nonblocking accept: EAGAIN");

    pid_t pid = fork();
    if (pid == 0) {
        char b[5];
        int fd = un_connect(name);
        int ok = fd >= 0 && un_named(fd, 1, name) && write(fd, "hello", 5) == 5 && read(fd, b, 5) == 5 &&
                 memcmp(b, "world", 5) == 0;
        _exit(ok ? 0 : 1);
    }
    struct pollfd p = {.fd = ls, .events = POLLIN};
    struct sockaddr_un peer;
    socklen_t plen = sizeof peer;
    char b[5];
    check(poll(&p, 1, 10000) == 1 && (p.revents & POLLIN), "AF_UNIX poll: a connection is queued");
    int fd = accept4(ls, (struct sockaddr *)&peer, &plen, SOCK_CLOEXEC);
    check(fd >= 0 && plen == sizeof(sa_family_t) && (fcntl(fd, F_GETFD) & FD_CLOEXEC) && un_named(fd, 0, name),
          "AF_UNIX accept4: an unnamed peer, the listener's name");
    check(read(fd, b, 5) == 5 && memcmp(b, "hello", 5) == 0 && write(fd, "world", 5) == 5, "AF_UNIX exchange");
    int status = 0;
    check(pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "AF_UNIX client");
    close(fd);
    close(ls);
    check((ls = un_listener(name)) >= 0, "AF_UNIX: a closed listener's name is free again");
    close(ls);

    ls = un_listener("@linux-smoke");
    fd = un_connect("@linux-smoke");
    int sfd = ls < 0 ? -1 : accept(ls, NULL, NULL);
    check(ls >= 0 && fd >= 0 && sfd >= 0 && un_named(ls, 0, "@linux-smoke") && un_named(fd, 1, "@linux-smoke") &&
              write(fd, "x", 1) == 1 && read(sfd, b, 1) == 1 && b[0] == 'x',
          "AF_UNIX abstract name");
    close(sfd);
    close(fd);
    close(ls);
    un_shut();
    const char *e = pass_fds();
    check(e == NULL, e != NULL ? e : "SCM_RIGHTS");
    e = memfd_seals();
    check(e == NULL, e != NULL ? e : "memfd seals");
    e = pass_creds();
    check(e == NULL, e != NULL ? e : "SCM_CREDENTIALS");
    e = seqpacket();
    check(e == NULL, e != NULL ? e : "SOCK_SEQPACKET");
}

/* select and pselect (musl: the select syscall on x86_64, pselect6 on
 * aarch64 and riscv64; pselect is pselect6 everywhere), as FLTK's event
 * loop waits: an empty pipe is not readable and a zero timeout returns at
 * once with the sets cleared, a short timeout waits it out, a pipe's write
 * end is writable, a byte makes the read end readable, a byte written by
 * a child later wakes a select without a timeout, a socket's readiness is
 * seen, and a closed fd is EBADF. */
static void check_select(void) {
    int p[2], sv[2];
    char c = 'x';
    fd_set r, w;
    struct timeval tv = {0, 0};
    check(pipe(p) == 0, "select: pipe");
    FD_ZERO(&r);
    FD_SET(p[0], &r);
    check(select(p[0] + 1, &r, NULL, NULL, &tv) == 0 && !FD_ISSET(p[0], &r), "select: empty pipe, zero timeout");
    struct timespec t0, t1, ts = {0, 50000000};
    FD_ZERO(&r);
    FD_SET(p[0], &r);
    clock_gettime(CLOCK_MONOTONIC, &t0);
    int n = pselect(p[0] + 1, &r, NULL, NULL, &ts, NULL);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
    check(n == 0 && ms >= 40, "pselect: a 50 ms timeout waits");
    FD_ZERO(&r);
    FD_ZERO(&w);
    FD_SET(p[0], &r);
    FD_SET(p[1], &w);
    check(select(p[1] + 1, &r, &w, NULL, &tv) == 1 && !FD_ISSET(p[0], &r) && FD_ISSET(p[1], &w),
          "select: a pipe's write end is writable");
    FD_ZERO(&r);
    FD_SET(p[0], &r);
    check(write(p[1], &c, 1) == 1 && select(p[0] + 1, &r, NULL, NULL, NULL) == 1 && FD_ISSET(p[0], &r) &&
              read(p[0], &c, 1) == 1,
          "select: a byte makes the read end readable");
    pid_t pid = fork();
    if (pid == 0) {
        usleep(100000);
        _exit(write(p[1], &c, 1) == 1 ? 0 : 1);
    }
    FD_ZERO(&r);
    FD_SET(p[0], &r);
    n = select(p[0] + 1, &r, NULL, NULL, NULL);
    int status = 0;
    check(n == 1 && FD_ISSET(p[0], &r) && read(p[0], &c, 1) == 1 && waitpid(pid, &status, 0) == pid &&
              WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "select: a child's write wakes a select without a timeout");
    FD_ZERO(&r);
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0 && write(sv[0], "s", 1) == 1, "select: socketpair");
    FD_SET(sv[1], &r);
    check(select(sv[1] + 1, &r, NULL, NULL, NULL) == 1 && FD_ISSET(sv[1], &r), "select: a socket is readable");
    close(sv[0]);
    close(sv[1]);
    close(p[1]);
    FD_ZERO(&r);
    FD_SET(p[1], &r);
    check(select(p[1] + 1, &r, NULL, NULL, &tv) == -1 && errno == EBADF, "select: a closed fd is EBADF");
    close(p[0]);
}

/* eventfd and timerfd (docs/events.md): a counter adds up its writes and a
 * read takes them (one at a time as a semaphore, from the initial value);
 * an empty nonblocking read is EAGAIN; a child's write wakes a blocked
 * read; a one-shot timer expires once after its delay, a periodic one
 * counts its expirations, gettime shows what is left, disarming stops it. */
/* `tty`, with fd 0 a terminal nothing is typed on (inherited, not opened
 * here, as a login shell's child gets it): musl's ttyname finds it (fstat
 * and stat of /proc/self/fd/0's target agree), and with no input poll,
 * select and epoll wait out their timeout and a nonblocking read is
 * EAGAIN, on fd 0 and on the terminal opened again by name (Bun's tty
 * reader does both). */
static long elapsed_ms(const struct timespec *t0) {
    struct timespec t1;
    clock_gettime(CLOCK_MONOTONIC, &t1);
    return (t1.tv_sec - t0->tv_sec) * 1000 + (t1.tv_nsec - t0->tv_nsec) / 1000000;
}

static void check_tty_idle(int fd, const char *what) {
    char c;
    struct timespec t0;
    struct pollfd p = { fd, POLLIN, 0 };
    out(what);
    out(":\n");
    clock_gettime(CLOCK_MONOTONIC, &t0);
    check(poll(&p, 1, 50) == 0 && elapsed_ms(&t0) >= 40, "tty: poll with no input times out");
    fd_set rd;
    FD_ZERO(&rd);
    FD_SET(fd, &rd);
    struct timeval tv = { 0, 50000 };
    clock_gettime(CLOCK_MONOTONIC, &t0);
    check(select(fd + 1, &rd, NULL, NULL, &tv) == 0 && elapsed_ms(&t0) >= 40, "tty: select with no input times out");
    int ep = epoll_create1(EPOLL_CLOEXEC);
    struct epoll_event ev = { .events = EPOLLIN, .data.fd = fd }, got;
    check(ep >= 0 && epoll_ctl(ep, EPOLL_CTL_ADD, fd, &ev) == 0, "tty: epoll_ctl");
    clock_gettime(CLOCK_MONOTONIC, &t0);
    check(epoll_wait(ep, &got, 1, 50) == 0 && elapsed_ms(&t0) >= 40, "tty: epoll_wait with no input times out");
    close(ep);
    int fl = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    errno = 0;
    check(read(fd, &c, 1) == -1 && errno == EAGAIN, "tty: a nonblocking read with no input is EAGAIN");
    fcntl(fd, F_SETFL, fl);
}

static void check_tty(void) {
    char link[256] = { 0 };
    struct stat a, b;
    check(isatty(0), "tty: fd 0 is a terminal");
    ssize_t n = readlink("/proc/self/fd/0", link, sizeof link - 1);
    check(n > 0 && link[0] == '/', "tty: readlink /proc/self/fd/0");
    memset(&a, 0, sizeof a);
    memset(&b, 0, sizeof b);
    int same = n > 0 && stat(link, &a) == 0 && fstat(0, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino;
    check(same, "tty: fstat(0) is stat of its path");
    if (!same) {
        out(link);
        out(": dev/ino ");
        out_hex(a.st_dev);
        out("/");
        out_hex(a.st_ino);
        out(", fstat ");
        out_hex(b.st_dev);
        out("/");
        out_hex(b.st_ino);
        out("\n");
    }
    const char *name = ttyname(0);
    check(name && n > 0 && strcmp(name, link) == 0, "tty: ttyname(0)");
    check_tty_idle(0, "tty fd 0");
    int fd = name ? open(name, O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC) : -1;
    check(fd >= 0, "tty: open(ttyname(0))");
    if (fd >= 0) {
        check_tty_idle(fd, "tty by name");
        close(fd);
    }
}

static void check_evfd(void) {
    uint64_t v = 0;
    struct pollfd p;
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    check(fd >= 0, "eventfd");
    check(read(fd, &v, 8) == -1 && errno == EAGAIN, "eventfd: an empty nonblocking read is EAGAIN");
    v = 3;
    check(write(fd, &v, 8) == 8 && (v = 4, write(fd, &v, 8) == 8) && read(fd, &v, 8) == 8 && v == 7,
          "eventfd: a read takes the whole count");
    p.fd = fd;
    p.events = POLLIN | POLLOUT;
    check(poll(&p, 1, 0) == 1 && p.revents == POLLOUT, "eventfd: an empty counter is only writable");
    close(fd);
    fd = eventfd(2, EFD_SEMAPHORE);
    check(fd >= 0 && read(fd, &v, 8) == 8 && v == 1 && read(fd, &v, 8) == 8 && v == 1,
          "eventfd: a semaphore takes one per read, from the initial value");
    pid_t pid = fork();
    if (pid == 0) {
        usleep(100000);
        v = 1;
        _exit(write(fd, &v, 8) == 8 ? 0 : 1);
    }
    int status = 0;
    check(read(fd, &v, 8) == 8 && v == 1 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) &&
              WEXITSTATUS(status) == 0,
          "eventfd: a child's write wakes a blocked read");
    close(fd);

    struct itimerspec its = {{0, 0}, {0, 50000000}}, cur;
    struct timespec t0, t1;
    fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC);
    check(fd >= 0, "timerfd_create");
    p.fd = fd;
    p.events = POLLIN;
    check(poll(&p, 1, 0) == 0, "timerfd: a disarmed timer is not readable");
    clock_gettime(CLOCK_MONOTONIC, &t0);
    check(timerfd_settime(fd, 0, &its, NULL) == 0 && timerfd_gettime(fd, &cur) == 0 && cur.it_value.tv_nsec > 0 &&
              cur.it_value.tv_nsec <= 50000000 && cur.it_interval.tv_nsec == 0,
          "timerfd: a one-shot armed 50 ms ahead");
    check(read(fd, &v, 8) == 8 && v == 1, "timerfd: a read waits for the expiry");
    clock_gettime(CLOCK_MONOTONIC, &t1);
    long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
    check(ms >= 40, "timerfd: not before 50 ms");
    check(poll(&p, 1, 0) == 0 && timerfd_gettime(fd, &cur) == 0 && cur.it_value.tv_nsec == 0,
          "timerfd: a one-shot is disarmed after its expiry");
    its.it_value.tv_nsec = 20000000;
    its.it_interval.tv_nsec = 20000000;
    check(timerfd_settime(fd, 0, &its, NULL) == 0, "timerfd: periodic");
    usleep(100000);
    check(read(fd, &v, 8) == 8 && v >= 3 && v <= 15, "timerfd: the expirations of 100 ms");
    memset(&its, 0, sizeof its);
    check(timerfd_settime(fd, 0, &its, &cur) == 0 && cur.it_interval.tv_nsec == 20000000,
          "timerfd: disarming returns the old setting");
    usleep(50000);
    check(poll(&p, 1, 0) == 0, "timerfd: disarmed");
    close(fd);
}

/* epoll (docs/events.md): a pipe's write end is reported writable, its
 * read end once a byte is in it; a timeout elapses; a child's write ends a
 * wait; EPOLLET reports once while the data stays; EPOLLONESHOT once until
 * EPOLL_CTL_MOD; EEXIST and ENOENT; a member goes with its last fd. */
static void check_epoll(void) {
    struct epoll_event ev[4];
    int p[2] = {-1, -1}, q[2] = {-1, -1}, ep, n;
    char c = 'x';
    ep = epoll_create1(EPOLL_CLOEXEC);
    check(ep >= 0 && pipe(p) == 0 && pipe(q) == 0, "epoll_create1");
    if (ep < 0 || p[0] < 0 || q[0] < 0) {
        return; /* the waits below would read whatever fd a missing pipe left */
    }
    ev[0].events = EPOLLIN;
    ev[0].data.u64 = 10;
    check(epoll_ctl(ep, EPOLL_CTL_ADD, p[0], &ev[0]) == 0, "epoll_ctl: add the read end");
    ev[0].events = EPOLLOUT;
    ev[0].data.u64 = 11;
    check(epoll_ctl(ep, EPOLL_CTL_ADD, p[1], &ev[0]) == 0, "epoll_ctl: add the write end");
    check(epoll_ctl(ep, EPOLL_CTL_ADD, p[1], &ev[0]) == -1 && errno == EEXIST, "epoll_ctl: a second add is EEXIST");
    check(epoll_ctl(ep, EPOLL_CTL_MOD, q[0], &ev[0]) == -1 && errno == ENOENT, "epoll_ctl: mod of a non-member is ENOENT");
    n = epoll_wait(ep, ev, 4, 0);
    check(n == 1 && ev[0].data.u64 == 11 && ev[0].events == EPOLLOUT, "epoll_wait: an empty pipe's write end only");
    check(epoll_ctl(ep, EPOLL_CTL_DEL, p[1], NULL) == 0, "epoll_ctl: del");
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    n = epoll_wait(ep, ev, 4, 100);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    long ms = (t1.tv_sec - t0.tv_sec) * 1000 + (t1.tv_nsec - t0.tv_nsec) / 1000000;
    check(n == 0 && ms >= 80, "epoll_wait: a 100 ms timeout elapses");
    check(write(p[1], &c, 1) == 1 && epoll_wait(ep, ev, 4, 1000) == 1 && ev[0].data.u64 == 10 && ev[0].events == EPOLLIN &&
              read(p[0], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 0,
          "epoll_wait: a byte makes the read end readable, a read takes it back");
    pid_t pid = fork();
    if (pid == 0) {
        usleep(100000);
        _exit(write(p[1], &c, 1) == 1 ? 0 : 1);
    }
    int status = 0;
    check(epoll_wait(ep, ev, 4, -1) == 1 && ev[0].data.u64 == 10 && read(p[0], &c, 1) == 1 &&
              waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "epoll_wait: a child's write ends a wait");
    ev[0].events = EPOLLIN | EPOLLET;
    ev[0].data.u64 = 30;
    check(epoll_ctl(ep, EPOLL_CTL_ADD, q[0], &ev[0]) == 0 && write(q[1], "ab", 2) == 2 && epoll_wait(ep, ev, 4, 0) == 1 &&
              ev[0].data.u64 == 30 && epoll_wait(ep, ev, 4, 0) == 0,
          "EPOLLET: reported once while the data stays");
    check(read(q[0], &c, 1) == 1 && read(q[0], &c, 1) == 1 && write(q[1], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 1 &&
              ev[0].data.u64 == 30 && read(q[0], &c, 1) == 1,
          "EPOLLET: reported again after a drain");
    /* Only the member's own object counts (issue #456): another pipe's
     * traffic is no edge, a new byte is one, drained or not. */
    int r[2] = {-1, -1};
    check(pipe(r) == 0 && write(q[1], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 1 && ev[0].data.u64 == 30 &&
              write(r[1], &c, 1) == 1 && read(r[0], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 0,
          "EPOLLET: another pipe's traffic is no edge");
    check(write(q[1], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 1 && ev[0].data.u64 == 30 && epoll_wait(ep, ev, 4, 0) == 0 &&
              read(q[0], &c, 1) == 1 && read(q[0], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 0,
          "EPOLLET: new data is a new edge, once");
    close(r[0]);
    close(r[1]);
    ev[0].events = EPOLLIN | EPOLLONESHOT;
    ev[0].data.u64 = 31;
    check(epoll_ctl(ep, EPOLL_CTL_MOD, q[0], &ev[0]) == 0 && write(q[1], &c, 1) == 1 && epoll_wait(ep, ev, 4, 0) == 1 &&
              ev[0].data.u64 == 31 && epoll_wait(ep, ev, 4, 0) == 0,
          "EPOLLONESHOT: once");
    ev[0].events = EPOLLIN;
    ev[0].data.u64 = 32;
    check(epoll_ctl(ep, EPOLL_CTL_MOD, q[0], &ev[0]) == 0 && epoll_wait(ep, ev, 4, 0) == 1 && ev[0].data.u64 == 32 &&
              read(q[0], &c, 1) == 1,
          "EPOLLONESHOT: re-armed by mod");
    close(q[0]);
    check(epoll_ctl(ep, EPOLL_CTL_DEL, q[0], NULL) == -1 && errno == EBADF, "epoll: a closed member's fd is EBADF");
    close(q[1]);
    close(p[0]);
    close(p[1]);
    close(ep);
}

/* signalfd (docs/events.md): a blocked signal makes the fd readable and a
 * read takes it as a struct signalfd_siginfo; an empty nonblocking read is
 * EAGAIN; a child's kill ends a blocked read; the mask changes. */
/* Every signal's disposition can be read and set, the ones myos has no
 * native number for (SIGSTKFLT, SIGPWR, the real-time ones) too: Node resets
 * 1 to 31 at startup and aborts on the first failure, Go installs a handler
 * on all of them. A handler and an ignore stick; exec keeps the ignore and
 * drops the handler (the child execs this program, which reports). */
static void on_extra(int sig) { (void)sig; }

static void check_sigaction_all(char *self) {
    struct sigaction sa, old;
    for (int sig = 1; sig < 32; sig++) {
        check(sigaction(sig, NULL, &old) == 0, "sigaction: read every signal 1..31");
    }
    for (int sig = SIGRTMIN; sig <= SIGRTMAX; sig++) {
        check(sigaction(sig, NULL, &old) == 0 && old.sa_handler == SIG_DFL,
              "sigaction: read the real-time signals");
    }
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_extra;
    sa.sa_flags = SA_RESTART;
    sigaddset(&sa.sa_mask, SIGUSR1);
    check(sigaction(SIGPWR, &sa, NULL) == 0 && sigaction(SIGPWR, NULL, &old) == 0 && old.sa_handler == on_extra &&
              (old.sa_flags & SA_RESTART) && sigismember(&old.sa_mask, SIGUSR1),
          "sigaction: SIGPWR's handler, flags and mask stick");
    sa.sa_handler = SIG_IGN;
    check(sigaction(SIGSTKFLT, &sa, NULL) == 0 && sigaction(SIGRTMIN + 1, &sa, NULL) == 0,
          "sigaction: ignore SIGSTKFLT and a real-time signal");
    pid_t pid = fork();
    if (pid == 0) {
        execl(self, self, "extra-signals", (char *)NULL);
        _exit(9);
    }
    int status = 0;
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "sigaction: exec keeps an ignore and drops a handler");
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGPWR, &sa, NULL);
    sigaction(SIGSTKFLT, &sa, NULL);
    sigaction(SIGRTMIN + 1, &sa, NULL);
}

/* sigaltstack: an SA_ONSTACK handler runs on the alternate stack, which
 * reports SS_ONSTACK there and cannot be changed from it (EPERM); a stack
 * too small is ENOMEM, SS_DISABLE takes it away, and a new thread starts
 * without one. Go gives every thread a stack and aborts in its handler
 * ("non-Go code disabled sigaltstack") when the kernel says there is none:
 * gh, every Go program, died at its first preemption signal. */
static char *alt_base;
static size_t alt_size;
static volatile int alt_on, alt_flags, alt_change;

static void on_alt(int sig) {
    char here;
    stack_t now, other;
    (void)sig;
    alt_on = &here > alt_base && &here <= alt_base + alt_size;
    alt_flags = sigaltstack(NULL, &now) == 0 ? now.ss_flags : -1;
    other.ss_sp = alt_base;
    other.ss_size = alt_size;
    other.ss_flags = 0;
    alt_change = sigaltstack(&other, NULL) == -1 && errno == EPERM;
}

static void *alt_thread(void *arg) {
    stack_t st;
    (void)arg;
    return (void *)(intptr_t)(sigaltstack(NULL, &st) == 0 && (st.ss_flags & SS_DISABLE));
}

static void check_sigaltstack(void) {
    stack_t st, old;
    struct sigaction sa;
    alt_size = 64 * 1024;
    alt_base = malloc(alt_size);
    check(sigaltstack(NULL, &old) == 0 && (old.ss_flags & SS_DISABLE), "sigaltstack: none at first");
    st.ss_sp = alt_base;
    st.ss_size = 1024;
    st.ss_flags = 0;
    errno = 0;
    check(sigaltstack(&st, NULL) == -1 && errno == ENOMEM, "sigaltstack: a stack too small is ENOMEM");
    st.ss_size = alt_size;
    check(sigaltstack(&st, NULL) == 0 && sigaltstack(NULL, &old) == 0 && old.ss_sp == alt_base &&
              old.ss_size == alt_size && old.ss_flags == 0,
          "sigaltstack: set, and reported off it");
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_alt;
    sa.sa_flags = SA_ONSTACK;
    sigaction(SIGUSR2, &sa, NULL);
    raise(SIGUSR2);
    check(alt_on, "sigaltstack: an SA_ONSTACK handler runs on the stack");
    check(alt_flags == SS_ONSTACK, "sigaltstack: SS_ONSTACK in the handler");
    check(alt_change, "sigaltstack: no change while on it (EPERM)");
    pthread_t t;
    void *fresh = NULL;
    check(pthread_create(&t, NULL, alt_thread, NULL) == 0 && pthread_join(t, &fresh) == 0 && fresh,
          "sigaltstack: a new thread has none");
    st.ss_flags = SS_DISABLE;
    check(sigaltstack(&st, NULL) == 0 && sigaltstack(NULL, &old) == 0 && (old.ss_flags & SS_DISABLE),
          "sigaltstack: SS_DISABLE takes it away");
    sa.sa_handler = SIG_DFL;
    sa.sa_flags = 0;
    sigaction(SIGUSR2, &sa, NULL);
    free(alt_base);
}

/* Timers that signal (issue #766): alarm and setitimer (the kernel's
 * ITIMER_REAL), the POSIX timers to the process and to one thread, and the
 * overruns; a timer's signal ends a nanosleep with EINTR. */
static volatile sig_atomic_t timer_hits;
static volatile long timer_hit_tid;
static void on_timer(int sig) {
    (void)sig;
    timer_hits++;
    timer_hit_tid = syscall(SYS_gettid);
}

/* `struct sigevent` as the kernel reads it, for SIGEV_THREAD_ID (musl's
 * header names the thread id differently across versions). */
struct ksigevent {
    union sigval value;
    int signo, notify, tid;
    int pad[11];
};

static volatile long timer_thread_tid;
static void *timer_thread(void *arg) {
    (void)arg;
    timer_thread_tid = syscall(SYS_gettid);
    struct timespec ts = {5, 0};
    for (int i = 0; i < 4 && timer_hit_tid != timer_thread_tid; i++) {
        nanosleep(&ts, NULL);
    }
    return NULL;
}

/* A nanosleep of up to 5 s: whether a signal ended it (EINTR). */
static int sleep_interrupted(void) {
    struct timespec ts = {5, 0};
    errno = 0;
    return nanosleep(&ts, NULL) == -1 && errno == EINTR;
}

static void check_timers(char *self) {
    struct sigaction sa, old;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_timer;
    sigaction(SIGALRM, &sa, &old);
    sigaction(SIGUSR1, &sa, NULL);

    timer_hits = 0;
    check(alarm(1) == 0 && alarm(1) == 1, "alarm: none before, then the seconds left");
    check(sleep_interrupted() && timer_hits == 1, "alarm: SIGALRM ends a nanosleep (EINTR)");
    check(alarm(0) == 0, "alarm: none left after it fired");

    struct itimerval iv = {{0, 20000}, {0, 20000}}, cur;
    timer_hits = 0;
    check(setitimer(ITIMER_REAL, &iv, NULL) == 0 && getitimer(ITIMER_REAL, &cur) == 0 &&
              cur.it_interval.tv_usec == 20000 && cur.it_value.tv_sec == 0 && cur.it_value.tv_usec > 0,
          "setitimer, getitimer");
    for (int i = 0; i < 100 && timer_hits < 3; i++) {
        sleep_interrupted();
    }
    memset(&iv, 0, sizeof iv);
    check(timer_hits >= 3 && setitimer(ITIMER_REAL, &iv, &cur) == 0 && cur.it_interval.tv_usec == 20000,
          "setitimer: it re-arms, and is disarmed");
    errno = 0;
    check(setitimer(ITIMER_PROF, &iv, NULL) == -1 && errno == EINVAL, "setitimer: ITIMER_PROF is EINVAL");

    /* A fork starts without the timers, exec keeps ITIMER_REAL and drops
     * the POSIX ones (the `timers-after-exec` mode). */
    timer_t t;
    struct sigevent ev;
    memset(&ev, 0, sizeof ev);
    ev.sigev_notify = SIGEV_SIGNAL;
    ev.sigev_signo = SIGALRM;
    struct itimerspec its = {{0, 0}, {30, 0}}, got, was;
    check(timer_create(CLOCK_REALTIME, &ev, &t) == 0 && timer_settime(t, 0, &its, NULL) == 0 &&
              timer_gettime(t, &got) == 0 && got.it_value.tv_sec >= 29 && got.it_value.tv_sec < 30,
          "timer_create, timer_settime, timer_gettime");
    /* Armed right before the sleep, with room for a slow emulator: the
     * signal must come during the sleep to end it. */
    its.it_value = (struct timespec){0, 200000000};
    timer_hits = 0;
    check(timer_settime(t, 0, &its, &was) == 0 && sleep_interrupted() && timer_hits == 1,
          "timer_create: its signal ends a nanosleep (EINTR)");
    check(was.it_value.tv_sec >= 29 && timer_gettime(t, &got) == 0 && got.it_value.tv_sec == 0 &&
              got.it_value.tv_nsec == 0,
          "timer_settime: the old setting; disarmed after its one expiry");

    /* An absolute time on the monotonic clock. */
    timer_t m;
    check(timer_create(CLOCK_MONOTONIC, &ev, &m) == 0, "timer_create: CLOCK_MONOTONIC");
    clock_gettime(CLOCK_MONOTONIC, &its.it_value);
    its.it_value.tv_nsec += 300000000;
    if (its.it_value.tv_nsec >= 1000000000) {
        its.it_value.tv_sec++;
        its.it_value.tv_nsec -= 1000000000;
    }
    timer_hits = 0;
    check(timer_settime(m, TIMER_ABSTIME, &its, NULL) == 0 && sleep_interrupted() && timer_hits == 1 &&
              timer_delete(m) == 0,
          "timer_settime: TIMER_ABSTIME on CLOCK_MONOTONIC");

    /* The expiries while its signal is blocked are one signal; the
     * others count as overruns (here while it is still pending). */
    sigset_t alrm;
    sigemptyset(&alrm);
    sigaddset(&alrm, SIGALRM);
    sigprocmask(SIG_BLOCK, &alrm, NULL);
    its = (struct itimerspec){{0, 10000000}, {0, 10000000}};
    struct timespec pause_ts = {0, 150000000};
    timer_hits = 0;
    check(timer_settime(t, 0, &its, NULL) == 0 && nanosleep(&pause_ts, NULL) == 0,
          "timer_settime: a blocked signal does not end a nanosleep");
    int over = timer_getoverrun(t);
    memset(&its, 0, sizeof its);
    timer_settime(t, 0, &its, NULL);
    sigprocmask(SIG_UNBLOCK, &alrm, NULL);
    check(over >= 3 && timer_hits == 1, "timer_getoverrun: the expiries while blocked, one signal");
    check(timer_delete(t) == 0, "timer_delete");
    errno = 0;
    check(timer_gettime(t, &got) == -1 && errno == EINVAL, "timer_gettime: a deleted timer is EINVAL");

    /* SIGEV_THREAD_ID: the signal goes to that thread, not to the caller. */
    pthread_t th;
    timer_hit_tid = 0;
    timer_thread_tid = 0;
    check(pthread_create(&th, NULL, timer_thread, NULL) == 0, "SIGEV_THREAD_ID: thread");
    while (!timer_thread_tid) {
        sched_yield();
    }
    struct ksigevent kev = {.signo = SIGUSR1, .notify = 4 /* SIGEV_THREAD_ID */, .tid = (int)timer_thread_tid};
    int kid = -1;
    struct itimerspec once = {{0, 0}, {0, 100000000}};
    check(syscall(SYS_timer_create, CLOCK_MONOTONIC, &kev, &kid) == 0 &&
              syscall(SYS_timer_settime, kid, 0, &once, NULL) == 0,
          "SIGEV_THREAD_ID: timer_create");
    pthread_join(th, NULL);
    check(timer_hit_tid == timer_thread_tid, "SIGEV_THREAD_ID: the thread gets the signal");
    check(syscall(SYS_timer_delete, kid) == 0, "SIGEV_THREAD_ID: timer_delete");

    /* The real-time signals have no native number (issue #738). */
    ev.sigev_signo = SIGRTMIN;
    errno = 0;
    check(timer_create(CLOCK_MONOTONIC, &ev, &m) == -1 && errno == EINVAL, "timer_create: SIGRTMIN is EINVAL");

    ev.sigev_signo = SIGALRM;
    iv = (struct itimerval){{0, 0}, {30, 0}};
    its = (struct itimerspec){{0, 0}, {30, 0}};
    check(setitimer(ITIMER_REAL, &iv, NULL) == 0 && timer_create(CLOCK_MONOTONIC, &ev, &t) == 0 &&
              timer_settime(t, 0, &its, NULL) == 0,
          "timers: armed for the fork and the exec");
    pid_t pid = fork();
    if (pid == 0) {
        errno = 0;
        int fresh = getitimer(ITIMER_REAL, &cur) == 0 && !cur.it_value.tv_sec && !cur.it_value.tv_usec &&
                    timer_gettime(t, &got) == -1 && errno == EINVAL;
        if (!fresh) {
            _exit(2);
        }
        /* The child's own, for the exec to drop. */
        if (setitimer(ITIMER_REAL, &iv, NULL) || timer_create(CLOCK_MONOTONIC, &ev, &t)) {
            _exit(3);
        }
        execl(self, self, "timers-after-exec", (char *)0);
        _exit(4);
    }
    int st = 0;
    check(pid > 0 && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == 0,
          "timers: a fork has none; exec keeps ITIMER_REAL, not timer_create's");
    memset(&iv, 0, sizeof iv);
    setitimer(ITIMER_REAL, &iv, NULL);
    timer_delete(t);
    sigaction(SIGALRM, &old, NULL);
    sa.sa_handler = SIG_DFL;
    sigaction(SIGUSR1, &sa, NULL);
}

/* /dev/fd, /dev/stdin, /dev/stdout and /dev/stderr (issue #770): the
 * process's own fds, as /proc/self/fd names them. A pipe opens as a dup of
 * its end, a file again by its name (its own offset). */
static int read_is(int fd, const char *want) {
    char b[16] = {0};
    size_t n = strlen(want);
    return fd >= 0 && read(fd, b, sizeof b - 1) == (ssize_t)n && memcmp(b, want, n) == 0;
}

/* `prefix` and fd `n` into `name` (no printf here). */
static void fd_name(char *name, const char *prefix, int n) {
    char digits[12];
    int i = sizeof digits;
    digits[--i] = 0;
    do {
        digits[--i] = '0' + n % 10;
        n /= 10;
    } while (n);
    strcpy(name, prefix);
    strcat(name, digits + i);
}

static void check_dev_fd(void) {
    char name[32];
    int p[2];
    struct stat st;
    check(pipe(p) == 0 && write(p[1], "pipe", 4) == 4, "/dev/fd: a pipe");
    fd_name(name, "/dev/fd/", p[0]);
    int fd = open(name, O_RDONLY | O_CLOEXEC);
    check(read_is(fd, "pipe"), "/dev/fd/N: a pipe's end opens, and reads");
    check(fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC), "/dev/fd/N: O_CLOEXEC on the new fd");
    close(fd);
    check(stat(name, &st) == 0 && S_ISFIFO(st.st_mode), "/dev/fd/N: stat of a pipe is a FIFO");
    fd_name(name, "/proc/self/fd/", p[1]);
    fd = open(name, O_WRONLY);
    check(fd >= 0 && write(fd, "proc", 4) == 4 && read_is(p[0], "proc"), "/proc/self/fd/N: a pipe's end opens");
    close(fd);

    /* /dev/stdin is fd 0, here a pipe. */
    int saved = dup(0);
    check(write(p[1], "stdin", 5) == 5 && dup2(p[0], 0) == 0, "/dev/stdin: a pipe on fd 0");
    fd = open("/dev/stdin", O_RDONLY);
    check(read_is(fd, "stdin"), "/dev/stdin: opens fd 0");
    close(fd);
    dup2(saved, 0);
    close(saved);
    check(access("/dev/stdout", F_OK) == 0 && access("/dev/stderr", W_OK) == 0, "/dev/stdout, /dev/stderr: there");
    close(p[0]);
    close(p[1]);

    /* A file opens by its name again, with an offset of its own. */
    int f = open("/tmp/linux-smoke.devfd", O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(f >= 0 && write(f, "file", 4) == 4, "/dev/fd: a file");
    fd_name(name, "/dev/fd/", f);
    fd = open(name, O_RDONLY);
    check(read_is(fd, "file") && lseek(f, 0, SEEK_CUR) == 4, "/dev/fd/N: a file reopens at offset 0");
    close(fd);

    /* /dev/fd lists the open fds. */
    DIR *d = opendir("/dev/fd");
    int seen = 0;
    struct dirent *e;
    while (d && (e = readdir(d))) {
        seen |= atoi(e->d_name) == f;
    }
    check(d && seen, "/dev/fd: lists the open fds");
    if (d) {
        closedir(d);
    }
    close(f);
    unlink("/tmp/linux-smoke.devfd");
    errno = 0;
    check(open("/dev/fd/250", O_RDONLY) == -1 && errno == ENOENT, "/dev/fd/N: a closed fd is ENOENT");
}

/* execve from a process with threads (issue #761): from the leader (the
 * main thread) it ends the others and runs the new image, where it used
 * to die of their SIGKILL (`Killed`, exit 137: rustup's proxies); from
 * another thread it is EAGAIN here (Linux lets that thread take over the
 * pid: on a Linux host the exec goes through). */
static void *exec_park(void *arg) {
    (void)arg;
    for (;;) {
        pause();
    }
    return NULL;
}

static void *exec_from_thread(void *arg) {
    char *self = arg;
    errno = 0;
    execl(self, self, "exec-threaded-ok", (char *)0);
    _exit(errno == EAGAIN ? 7 : 8);
}

static void check_exec_threads(char *self) {
    int myos = access("/proc/platform", F_OK) == 0;
    int st = 0;
    pid_t pid = fork();
    if (pid == 0) {
        pthread_t t;
        if (pthread_create(&t, NULL, exec_park, NULL) != 0) {
            _exit(9);
        }
        usleep(50000);
        execl(self, self, "exec-threaded-ok", (char *)0);
        _exit(10);
    }
    check(pid > 0 && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == 0,
          "execve from the leader of a process with threads runs the new image");
    pid = fork();
    if (pid == 0) {
        pthread_t t;
        if (pthread_create(&t, NULL, exec_from_thread, self) != 0) {
            _exit(9);
        }
        for (;;) {
            pause();
        }
    }
    check(pid > 0 && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && WEXITSTATUS(st) == (myos ? 7 : 0),
          "execve from another thread of a process with threads: EAGAIN (runs on Linux)");
}

static volatile sig_atomic_t info_pid = -1, info_uid = -1;

static void on_info(int sig, siginfo_t *si, void *uc) {
    (void)sig;
    (void)uc;
    info_pid = si->si_pid;
    info_uid = si->si_uid;
}

/* A signal sent says who sent it: si_pid and si_uid in the handler's
 * siginfo_t, and in sigtimedwait's. */
static void check_sender(void) {
    struct sigaction sa;
    sigset_t set;
    siginfo_t si;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_info;
    sa.sa_flags = SA_SIGINFO;
    sigemptyset(&sa.sa_mask);
    check(sigaction(SIGUSR2, &sa, NULL) == 0 && kill(getpid(), SIGUSR2) == 0 && info_pid == getpid() &&
              info_uid == (int)getuid(),
          "SA_SIGINFO: si_pid and si_uid of the sender");
    signal(SIGUSR2, SIG_DFL);
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    memset(&si, 0, sizeof si);
    check(sigprocmask(SIG_BLOCK, &set, NULL) == 0 && kill(getpid(), SIGUSR2) == 0 && sigwaitinfo(&set, &si) == SIGUSR2 &&
              si.si_pid == getpid(),
          "sigwaitinfo: si_pid of the sender");
    sigprocmask(SIG_UNBLOCK, &set, NULL);
}

static void check_signalfd(void) {
    struct signalfd_siginfo si;
    sigset_t set;
    struct pollfd p;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    check(sigprocmask(SIG_BLOCK, &set, NULL) == 0, "signalfd: block SIGUSR1");
    int fd = signalfd(-1, &set, SFD_NONBLOCK | SFD_CLOEXEC);
    check(fd >= 0, "signalfd");
    p.fd = fd;
    p.events = POLLIN;
    check(poll(&p, 1, 0) == 0 && read(fd, &si, sizeof si) == -1 && errno == EAGAIN,
          "signalfd: nothing pending, EAGAIN");
    check(kill(getpid(), SIGUSR1) == 0 && poll(&p, 1, 1000) == 1 && (p.revents & POLLIN) &&
              read(fd, &si, sizeof si) == (ssize_t)sizeof si && si.ssi_signo == SIGUSR1 && poll(&p, 1, 0) == 0,
          "signalfd: a pending signal is read, not delivered");
    check(si.ssi_pid == (uint32_t)getpid(), "signalfd: ssi_pid is the sender");
    fcntl(fd, F_SETFL, 0);
    pid_t pid = fork();
    if (pid == 0) {
        usleep(100000);
        _exit(kill(getppid(), SIGUSR1) == 0 ? 0 : 1);
    }
    int status = 0;
    check(read(fd, &si, sizeof si) == (ssize_t)sizeof si && si.ssi_signo == SIGUSR1 &&
              waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "signalfd: a child's kill ends a blocked read");
    check(si.ssi_pid == (uint32_t)pid, "signalfd: ssi_pid is the child that sent it");
    sigaddset(&set, SIGUSR2);
    check(sigprocmask(SIG_BLOCK, &set, NULL) == 0 && signalfd(fd, &set, 0) == fd && kill(getpid(), SIGUSR2) == 0 &&
              read(fd, &si, sizeof si) == (ssize_t)sizeof si && si.ssi_signo == SIGUSR2,
          "signalfd: the mask changes");
    sigprocmask(SIG_UNBLOCK, &set, NULL);
    close(fd);
}

/* `unix NAME`: connect to a server listening under NAME (a native one,
 * user/tests/kernel.sh; it may not listen yet: retried for 20 s), send a
 * line, read it back. */
static int unix_client(const char *name) {
    char b[16];
    int fd = -1;
    for (int i = 0; i < 200 && (fd = un_connect(name)) < 0; i++) {
        usleep(100000);
    }
    int ok = fd >= 0 && un_named(fd, 1, name) && write(fd, "linux-unix\n", 11) == 11;
    for (int got = 0, n; ok && got < 11; got += n) {
        n = read(fd, b + got, 11 - got);
        ok = n > 0;
    }
    ok = ok && memcmp(b, "linux-unix\n", 11) == 0;
    out(ok ? "LINUX-UNIX OK\n" : "LINUX-UNIX FAIL\n");
    return ok ? 0 : 1;
}

/* A thread setting fd flags while its process forks: the layer's fork hook
 * runs under the core's task lock and takes the fd tables' locks, which the
 * flag calls hold while asking the core for the pid; taken in the other
 * order that was a deadlock of two CPUs (both spinning, interrupts off). */
static volatile int flagging_done;

static void *flagger(void *arg) {
    int fd = *(int *)arg;
    while (!flagging_done) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFD, 0);
    }
    return NULL;
}

/* The clocks (issue #317): CLOCK_MONOTONIC and CLOCK_BOOTTIME count from
 * boot, not from 1970, which also puts their absolute deadlines there
 * (clock_nanosleep, timerfd and a FUTEX_WAIT_BITSET wait, through
 * pthread_cond_timedwait on a monotonic condition); a wall-clock deadline
 * still works; the resolutions; an id no clock has is EINVAL. */
static long long ns_of(const struct timespec *ts) {
    return (long long)ts->tv_sec * 1000000000LL + ts->tv_nsec;
}

static void check_clocks(void) {
    struct timespec wall, mono, boot, res, t0, t1, at;
    check(clock_gettime(CLOCK_REALTIME, &wall) == 0 && clock_gettime(CLOCK_MONOTONIC, &mono) == 0 &&
              clock_gettime(CLOCK_BOOTTIME, &boot) == 0 && mono.tv_sec < wall.tv_sec / 2 &&
              ns_of(&boot) >= ns_of(&mono) && ns_of(&boot) - ns_of(&mono) < 60000000000LL,
          "CLOCK_MONOTONIC and CLOCK_BOOTTIME count from boot");
    check(clock_getres(CLOCK_MONOTONIC, &res) == 0 && res.tv_sec == 0 && res.tv_nsec == 1 &&
              clock_getres(CLOCK_REALTIME, &res) == 0 && res.tv_nsec == 1000,
          "clock_getres");
    errno = 0;
    check(clock_gettime((clockid_t)1234, &res) == -1 && errno == EINVAL, "clock_gettime: an unknown clock is EINVAL");

    /* 50 ms ahead on each clock, absolute: none returns before then. */
    clockid_t clocks[2] = {CLOCK_MONOTONIC, CLOCK_REALTIME};
    for (int i = 0; i < 2; i++) {
        clock_gettime(CLOCK_MONOTONIC, &t0);
        clock_gettime(clocks[i], &at);
        at.tv_nsec += 50000000;
        if (at.tv_nsec >= 1000000000) {
            at.tv_sec++;
            at.tv_nsec -= 1000000000;
        }
        check(clock_nanosleep(clocks[i], TIMER_ABSTIME, &at, NULL) == 0, "clock_nanosleep: TIMER_ABSTIME");
        clock_gettime(CLOCK_MONOTONIC, &t1);
        check(ns_of(&t1) - ns_of(&t0) >= 40000000LL && ns_of(&t1) - ns_of(&t0) < 5000000000LL,
              i ? "clock_nanosleep: 50 ms ahead on CLOCK_REALTIME" : "clock_nanosleep: 50 ms ahead on CLOCK_MONOTONIC");

        struct itimerspec its = {{0, 0}, {0, 0}};
        uint64_t v;
        int fd = timerfd_create(clocks[i], 0);
        clock_gettime(CLOCK_MONOTONIC, &t0);
        clock_gettime(clocks[i], &its.it_value);
        its.it_value.tv_nsec += 50000000;
        if (its.it_value.tv_nsec >= 1000000000) {
            its.it_value.tv_sec++;
            its.it_value.tv_nsec -= 1000000000;
        }
        check(fd >= 0 && timerfd_settime(fd, TFD_TIMER_ABSTIME, &its, NULL) == 0 && read(fd, &v, 8) == 8 && v == 1,
              "timerfd: TFD_TIMER_ABSTIME");
        clock_gettime(CLOCK_MONOTONIC, &t1);
        check(ns_of(&t1) - ns_of(&t0) >= 40000000LL && ns_of(&t1) - ns_of(&t0) < 5000000000LL,
              i ? "timerfd: 50 ms ahead on CLOCK_REALTIME" : "timerfd: 50 ms ahead on CLOCK_MONOTONIC");
        close(fd);
    }

    pthread_condattr_t ca;
    pthread_cond_t cv;
    pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    check(pthread_condattr_init(&ca) == 0 && pthread_condattr_setclock(&ca, CLOCK_MONOTONIC) == 0 &&
              pthread_cond_init(&cv, &ca) == 0,
          "pthread_condattr_setclock(CLOCK_MONOTONIC)");
    clock_gettime(CLOCK_MONOTONIC, &t0);
    at = t0;
    at.tv_nsec += 50000000;
    if (at.tv_nsec >= 1000000000) {
        at.tv_sec++;
        at.tv_nsec -= 1000000000;
    }
    pthread_mutex_lock(&mu);
    int r = pthread_cond_timedwait(&cv, &mu, &at);
    pthread_mutex_unlock(&mu);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    check(r == ETIMEDOUT && ns_of(&t1) - ns_of(&t0) >= 40000000LL && ns_of(&t1) - ns_of(&t0) < 5000000000LL,
          "pthread_cond_timedwait: 50 ms ahead on CLOCK_MONOTONIC");
    pthread_cond_destroy(&cv);
}

/* The parent-death signal (issue #491): a process whose parent is killed
 * gets the signal it asked for with PR_SET_PDEATHSIG, as bubblewrap's
 * helpers do (gdk-pixbuf's loader outlived WebKitGTK's crashed UI
 * process); a forked child starts without one. A middle process forks
 * the one that asks, and is killed once that one is ready; the asker
 * holds a pipe's write end, whose EOF says it ended. */
static void check_pdeathsig(void) {
    int ready[2], gone[2];
    if (pipe(ready) != 0 || pipe(gone) != 0) {
        check(0, "pipe");
        return;
    }
    pid_t mid = fork();
    if (mid == 0) {
        pid_t c = fork();
        if (c == 0) {
            int sig = -1;
            if (prctl(PR_SET_PDEATHSIG, SIGTERM) != 0 || prctl(PR_GET_PDEATHSIG, &sig) != 0 || sig != SIGTERM) {
                _exit(1);
            }
            pid_t inner = fork();
            if (inner == 0) {
                sig = -1;
                _exit(prctl(PR_GET_PDEATHSIG, &sig) == 0 && sig == 0 ? 0 : 1);
            }
            int st;
            if (inner < 0 || waitpid(inner, &st, 0) != inner || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
                _exit(1);
            }
            pid_t me = getpid();
            close(ready[0]);
            close(gone[0]);
            write(ready[1], &me, sizeof me);
            for (;;) {
                pause();
            }
        }
        close(ready[0]);
        close(ready[1]);
        close(gone[0]);
        close(gone[1]);
        for (;;) {
            pause();
        }
    }
    close(ready[1]);
    close(gone[1]);
    pid_t asker = 0;
    int got = mid > 0 && read(ready[0], &asker, sizeof asker) == sizeof asker;
    check(got, "pdeathsig: the child set it, and its own fork has none");
    if (mid > 0) {
        kill(mid, SIGKILL);
        waitpid(mid, NULL, 0);
    }
    struct pollfd p = { gone[0], POLLIN, 0 };
    char c;
    int ended = got && poll(&p, 1, 5000) == 1 && read(gone[0], &c, 1) == 0;
    check(ended, "pdeathsig: sent when the parent is killed");
    if (got && !ended) {
        kill(asker, SIGKILL);
    }
    close(ready[0]);
    close(gone[0]);
}

/* What Firefox asked for at startup: posix_fallocate (fallocate mode 0)
 * grows a file and other modes are EOPNOTSUPP; getresuid; getpriority;
 * prctl names a thread and refuses seccomp; mremap shrinks in place and
 * cannot grow; readahead is a hint. */
static void check_misc_calls(void) {
    int fd = open("/tmp/linux-smoke.falloc", O_RDWR | O_CREAT | O_TRUNC, 0644);
    struct stat st;
    check(fd >= 0 && posix_fallocate(fd, 0, 8192) == 0 && fstat(fd, &st) == 0 && st.st_size == 8192 &&
              posix_fallocate(fd, 0, 100) == 0 && fstat(fd, &st) == 0 && st.st_size == 8192,
          "posix_fallocate grows a file, never shrinks it");
    check(fd >= 0 && syscall(SYS_fallocate, fd, 1, 0, 100) == -1 && errno == EOPNOTSUPP,
          "fallocate FALLOC_FL_KEEP_SIZE: EOPNOTSUPP");
    check(fd >= 0 && syscall(SYS_readahead, fd, 0, 4096) == 0, "readahead");
    /* No extended attributes, as on a Linux file system without them:
     * what shutil.copy2 (ensurepip, pipx) copies and skips. */
    char xa[16];
    check(listxattr("/tmp", xa, sizeof xa) == 0 && flistxattr(fd, xa, sizeof xa) == 0,
          "listxattr: no attributes");
    check(getxattr("/tmp", "user.x", xa, sizeof xa) == -1 && errno == ENODATA, "getxattr: ENODATA");
    check(setxattr("/tmp", "user.x", "1", 1, 0) == -1 && errno == EOPNOTSUPP, "setxattr: EOPNOTSUPP");
    check(listxattr("/no/such", xa, sizeof xa) == -1 && errno == ENOENT, "listxattr of nothing: ENOENT");
    close(fd);
    unlink("/tmp/linux-smoke.falloc");
    uid_t r = 1, e = 1, s = 1;
    gid_t gr = 1, ge = 1, gs = 1;
    check(getresuid(&r, &e, &s) == 0 && r == 0 && e == 0 && s == 0 && getresgid(&gr, &ge, &gs) == 0 && gr == 0 &&
              ge == 0 && gs == 0,
          "getresuid, getresgid");
    errno = 0;
    check(getpriority(PRIO_PROCESS, 0) == 0 && errno == 0 && setpriority(PRIO_PROCESS, 0, 0) == 0,
          "getpriority, setpriority");
    check(prctl(PR_SET_NAME, "smoke") == 0 && prctl(PR_GET_SECCOMP) == -1 && errno == EINVAL,
          "prctl: a name, no seccomp");
    /* What bubblewrap and glycin (WebKitGTK's image loaders) set up a
     * sandbox with: no namespaces (glycin then runs its loaders as they
     * are), no capabilities, the parent-death signal and no_new_privs
     * accepted, the overflow ids. */
    int pdeath = -1;
    check(prctl(PR_SET_PDEATHSIG, SIGKILL) == 0 && prctl(PR_GET_PDEATHSIG, &pdeath) == 0 && pdeath == SIGKILL &&
              prctl(PR_SET_PDEATHSIG, 0) == 0 && prctl(PR_GET_PDEATHSIG, &pdeath) == 0 && pdeath == 0 &&
              prctl(PR_SET_PDEATHSIG, 99) == -1 && errno == EINVAL &&
              prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0 && prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0) == 1,
          "prctl: pdeathsig, no_new_privs");
    check(unshare(0) == 0 && unshare(CLONE_NEWUSER) == -1 && errno == EINVAL &&
              syscall(SYS_clone, CLONE_NEWPID | SIGCHLD, 0, 0, 0, 0) == -1 && errno == EINVAL,
          "unshare, clone: no namespaces");
    struct { uint32_t version; int pid; } caphdr = { 0x20080522, 0 };
    uint32_t caps[6] = { 1, 1, 1, 1, 1, 1 };
    check(syscall(SYS_capget, &caphdr, caps) == 0 && !(caps[0] | caps[1] | caps[2] | caps[3] | caps[4] | caps[5]) &&
              syscall(SYS_capset, &caphdr, caps) == 0,
          "capget: none");
    caphdr.version = 1;
    check(syscall(SYS_capget, &caphdr, NULL) == -1 && errno == EINVAL && caphdr.version == 0x20080522,
          "capget: an unknown version is told the current one");
    char ov[16] = "";
    fd = open("/proc/sys/kernel/overflowuid", O_RDONLY);
    check(fd >= 0 && read(fd, ov, sizeof ov - 1) == 6 && strcmp(ov, "65534\n") == 0, "overflowuid");
    close(fd);
    char *m = mmap(NULL, 3 * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    check(m != MAP_FAILED && mremap(m, 3 * 4096, 4096, 0) == m && mremap(m, 4096, 8192, MREMAP_MAYMOVE) == MAP_FAILED &&
              errno == ENOMEM,
          "mremap: shrink in place, no growth");
    if (m != MAP_FAILED) {
        /* The raw call: musl's mremap answers a new size this large itself
         * (ENOMEM), and the kernel is the one being asked. */
        check(syscall(SYS_mremap, m, SIZE_MAX, (size_t)4096, 0) == -1 && errno == EINVAL &&
                  syscall(SYS_mremap, m, (size_t)4096, SIZE_MAX, 0) == -1 && errno == EINVAL,
              "mremap: sizes that overflow when rounded to a page are EINVAL");
        munmap(m, 4096);
        check(mremap(m, 4096, 8192, 0) == MAP_FAILED && errno == EFAULT, "mremap of a hole: EFAULT");
    }
    /* A reservation bigger than the memory (WebKit's JavaScript engine
     * takes 4 GiB aligned to 4 GiB): address space only, its pages
     * mapped as they are touched; unmapped again at once. */
    const size_t big = (size_t)5 << 30;
    char *r5 = mmap(NULL, big, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    check(r5 != MAP_FAILED, "mmap: a 5 GiB reservation");
    if (r5 != MAP_FAILED) {
        char *last = r5 + big - 4096;
        check(mprotect(r5, 4096, PROT_READ | PROT_WRITE) == 0 && mprotect(last, 4096, PROT_READ | PROT_WRITE) == 0 &&
                  (r5[0] = 1, last[0] = 2, r5[0] + last[0] == 3),
              "mmap: both ends of the reservation usable");
        check(munmap(r5, big) == 0, "munmap: the reservation");
    }
    // musl measures the main thread's stack by growing one page after
    // another below it until mremap says EFAULT.
    pthread_attr_t a;
    void *low = NULL;
    size_t size = 0;
    char here;
    check(pthread_getattr_np(pthread_self(), &a) == 0 && pthread_attr_getstack(&a, &low, &size) == 0 &&
              (char *)low <= &here && &here < (char *)low + size,
          "pthread_getattr_np: the main thread's stack");
    struct sysinfo si;
    check(sysinfo(&si) == 0 && si.totalram > 0 && si.freeram <= si.totalram && si.mem_unit == 1, "sysinfo");
    // Firefox's IPC aborts on a socket that says it buffers nothing.
    int sv[2], snd = 0, rcv = 0;
    socklen_t l1 = sizeof snd, l2 = sizeof rcv;
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0 && getsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &snd, &l1) == 0 &&
              getsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &rcv, &l2) == 0 && snd > 0 && rcv > 0 && l1 == sizeof snd,
          "getsockopt SO_SNDBUF, SO_RCVBUF");
    close(sv[0]);
    close(sv[1]);
    // Fds past 64 keep their flags (256 per process).
    struct rlimit nofile;
    int hi = dup3(1, 200, O_CLOEXEC);
    check(getrlimit(RLIMIT_NOFILE, &nofile) == 0 && nofile.rlim_cur == 256 && hi == 200 &&
              fcntl(hi, F_GETFD) == FD_CLOEXEC && fcntl(hi, F_SETFL, O_NONBLOCK) == 0 &&
              (fcntl(hi, F_GETFL) & O_NONBLOCK) != 0,
          "fd 200: RLIMIT_NOFILE, FD_CLOEXEC, O_NONBLOCK");
    close(hi);
    // CPU time: the process's grows while it computes.
    struct timespec c0, c1;
    struct rusage ru;
    volatile unsigned long spin = 0;
    check(clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &c0) == 0, "clock_gettime(CLOCK_PROCESS_CPUTIME_ID)");
    for (unsigned long i = 0; i < 20000000; i++) {
        spin += i;
    }
    check(clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &c1) == 0 &&
              (c1.tv_sec > c0.tv_sec || (c1.tv_sec == c0.tv_sec && c1.tv_nsec > c0.tv_nsec)),
          "CPU time grows while computing");
    check(getrusage(RUSAGE_SELF, &ru) == 0 && (ru.ru_utime.tv_sec > 0 || ru.ru_utime.tv_usec > 0) &&
              getrusage(RUSAGE_CHILDREN, &ru) == 0 && getrusage(42, &ru) == -1 && errno == EINVAL,
          "getrusage");
    int ffd = open("/tmp/linux-smoke.fadvise", O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(ffd >= 0 && posix_fadvise(ffd, 0, 0, POSIX_FADV_SEQUENTIAL) == 0 && posix_fadvise(ffd, 0, 0, 99) == EINVAL,
          "posix_fadvise: a hint");
    close(ffd);
    unlink("/tmp/linux-smoke.fadvise");
    long mb = syscall(SYS_membarrier, 0, 0);
    check(mb > 0 && (mb & 8) && syscall(SYS_membarrier, 16, 0) == 0 && syscall(SYS_membarrier, 8, 0) == 0,
          "membarrier: query, register, private expedited");
}

static void check_fork_vs_fds(void) {
    int fd = open("/dev/null", O_RDONLY);
    pthread_t t;
    int ok = fd >= 0 && pthread_create(&t, NULL, flagger, &fd) == 0;
    for (int i = 0; ok && i < 100; i++) {
        pid_t c = fork();
        if (c == 0) {
            _exit(0);
        }
        int status = 0;
        ok = c > 0 && waitpid(c, &status, 0) == c && WIFEXITED(status) && WEXITSTATUS(status) == 0;
    }
    flagging_done = 1;
    if (fd >= 0) {
        pthread_join(t, NULL);
        close(fd);
    }
    check(ok, "fork while a thread sets fd flags");
}

/* sendfile and copy_file_range (libuv's fs.copyFile, which npm's install
 * scripts use): a whole file, a piece at an offset that moves while the
 * file position stays, and into a pipe. */
static void check_copy_calls(void) {
    const char *a = "/tmp/linux-smoke.copy-a", *b = "/tmp/linux-smoke.copy-b";
    char big[100000], got[100000];
    for (size_t i = 0; i < sizeof big; i++) {
        big[i] = (char)(i * 7 + 3);
    }
    int in = open(a, O_RDWR | O_CREAT | O_TRUNC, 0644);
    int out = open(b, O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(in >= 0 && out >= 0 && write(in, big, sizeof big) == (ssize_t)sizeof big && lseek(in, 0, SEEK_SET) == 0,
          "sendfile: the files");
    check(sendfile(out, in, NULL, sizeof big) == (ssize_t)sizeof big && lseek(in, 0, SEEK_CUR) == (off_t)sizeof big &&
              pread(out, got, sizeof got, 0) == (ssize_t)sizeof got && memcmp(big, got, sizeof big) == 0,
          "sendfile: a whole file, the position moved");
    off_t off = 1000;
    check(sendfile(out, in, &off, 10) == 10 && off == 1010 && lseek(in, 0, SEEK_CUR) == (off_t)sizeof big,
          "sendfile: at an offset, which moves and the position does not");
    int p[2];
    check(pipe(p) == 0, "sendfile: a pipe");
    off = 5;
    char small[3];
    check(sendfile(p[1], in, &off, 3) == 3 && read(p[0], small, 3) == 3 && memcmp(small, big + 5, 3) == 0,
          "sendfile: into a pipe");
    /* Offset -1 is the fd's own position: Bun writes a piped stdout so
     * (RWF_NOWAIT), and wrote nothing when the pipe took it for one. */
    struct iovec iv = { .iov_base = "pw", .iov_len = 2 };
    check(syscall(SYS_pwritev2, p[1], &iv, 1, -1L, 0, 8) == 2 && read(p[0], small, 2) == 2 && memcmp(small, "pw", 2) == 0,
          "pwritev2 at offset -1: a pipe's write");
    off_t at = lseek(out, 0, SEEK_END);
    check(syscall(SYS_pwritev2, out, &iv, 1, -1L, 0, 0) == 2 && lseek(out, 0, SEEK_CUR) == at + 2,
          "pwritev2 at offset -1: a file's write at its position, which moves");
    close(p[0]);
    close(p[1]);
    loff_t ia = 200, ib = 10;
    check(ftruncate(out, 0) == 0 && copy_file_range(in, &ia, out, &ib, 50, 0) == 50 && ia == 250 && ib == 60 &&
              pread(out, got, 50, 10) == 50 && memcmp(got, big + 200, 50) == 0,
          "copy_file_range: offsets on both sides");
    errno = 0;
    check(copy_file_range(in, NULL, out, NULL, 1, 1) == -1 && errno == EINVAL, "copy_file_range: flags are EINVAL");
    close(in);
    close(out);
    unlink(a);
    unlink(b);
}

static void check_argv_layout(char *self) {
    pid_t pid = fork();
    if (pid == 0) {
        char *args[] = {self, "argv-layout", "a", "bb", "ccc", NULL};
        char *env[] = {"A=1", "B=22", NULL};
        execve(self, args, env);
        _exit(9);
    }
    int status = 0;
    check(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "exec: argv's then envp's strings in one ascending block");
}

/* The scheduling policy calls: every thread is SCHED_OTHER at priority 0
 * (musl's pthread_getschedparam; V8 printed "pthread_getschedparam failed:
 * 38" for each mutex), the real-time policies are refused as for an
 * unprivileged process, and the priority ranges are Linux's. musl's own
 * sched_setscheduler and friends are ENOSYS stubs: the syscalls, then. */
static void check_sched_policy(void) {
    struct sched_param sp = {.sched_priority = 7};
    int policy = -1;
    check(pthread_getschedparam(pthread_self(), &policy, &sp) == 0 && policy == SCHED_OTHER && sp.sched_priority == 0,
          "pthread_getschedparam: SCHED_OTHER, priority 0");
    sp.sched_priority = 7;
    check(syscall(SYS_sched_getscheduler, 0) == SCHED_OTHER && syscall(SYS_sched_getparam, 0, &sp) == 0 &&
              sp.sched_priority == 0,
          "sched_getscheduler, sched_getparam");
    sp.sched_priority = 0;
    check(syscall(SYS_sched_setscheduler, 0, SCHED_BATCH, &sp) == 0 && syscall(SYS_sched_setparam, 0, &sp) == 0,
          "sched_setscheduler: SCHED_BATCH; sched_setparam");
    sp.sched_priority = 10;
    errno = 0;
    check(syscall(SYS_sched_setscheduler, 0, SCHED_FIFO, &sp) == -1 && errno == EPERM,
          "sched_setscheduler: SCHED_FIFO is EPERM");
    check(sched_get_priority_max(SCHED_RR) == 99 && sched_get_priority_min(SCHED_FIFO) == 1 &&
              sched_get_priority_max(SCHED_OTHER) == 0,
          "sched_get_priority_max, _min");
}

static void check_toolchain_calls(char *self) {
    /* posix_spawn: musl's clone(CLONE_VM | CLONE_VFORK) on a stack of its own. */
    pid_t c;
    int status = 0;
    char *args[] = {self, "child", NULL};
    check(posix_spawn(&c, self, NULL, NULL, args, NULL) == 0 &&
              waitpid(c, &status, 0) == c && WIFEXITED(status) && WEXITSTATUS(status) == 5,
          "posix_spawn");

    /* The online CPUs, as cargo and rustc count them for their jobs. */
    unsigned long cpus[16] = {0};
    long got = syscall(SYS_sched_getaffinity, 0, sizeof cpus, cpus);
    int n = 0;
    for (int i = 0; got > 0 && i < got / 8; i++) {
        n += __builtin_popcountl(cpus[i]);
    }
    check(got > 0 && n >= 1 && n == sysconf(_SC_NPROCESSORS_ONLN), "sched_getaffinity");

    /* A `#!` script runs its interpreter (here this binary, as "child"); a
     * file that is neither fails the exec and leaves the caller as it was. */
    const char *script = "/tmp/linux-smoke.sh";
    int sfd = open(script, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (sfd >= 0) {
        write(sfd, "#!", 2);
        write(sfd, self, strlen(self));
        write(sfd, " child\n", 7);
        close(sfd);
    }
    char *sargs[] = {(char *)script, NULL};
    check(sfd >= 0 && posix_spawn(&c, script, NULL, NULL, sargs, NULL) == 0 &&
              waitpid(c, &status, 0) == c && WIFEXITED(status) && WEXITSTATUS(status) == 5,
          "#! script");
    sfd = open(script, O_WRONLY | O_TRUNC);
    if (sfd >= 0) {
        write(sfd, "echo not an executable\n", 23);
        close(sfd);
    }
    check(sfd >= 0 && execv(script, sargs) == -1 && errno == ENOEXEC, "exec of a non-ELF: ENOEXEC");
    unlink(script);

    /* pipe2 flags: close-on-exec kept per fd, an empty non-blocking end. */
    int p[2];
    char ch;
    check(pipe2(p, O_CLOEXEC | O_NONBLOCK) == 0 && (fcntl(p[0], F_GETFD) & FD_CLOEXEC) &&
              read(p[0], &ch, 1) == -1 && errno == EAGAIN,
          "pipe2 O_CLOEXEC|O_NONBLOCK");
    close(p[0]);
    close(p[1]);

    uint64_t v = 1;
    int efd = eventfd(0, EFD_CLOEXEC);
    check(efd >= 0 && write(efd, &v, 8) == 8 && read(efd, &v, 8) == 8 && v >= 1, "eventfd");
    close(efd);

    int sv[2];
    char b[4] = {0};
    check(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0 && write(sv[0], "to", 2) == 2 &&
              read(sv[1], b, 2) == 2 && write(sv[1], "fro", 3) == 3 && read(sv[0], b, 3) == 3 &&
              memcmp(b, "fro", 3) == 0,
          "socketpair");
    close(sv[0]);
    close(sv[1]);
    check_unix_sockets();
    check_select();
    check_evfd();
    check_epoll();
    check_signalfd();
    check_sender();
    check_argv_layout(self);
    check_sigaction_all(self);
    check_sigaltstack();
    check_timers(self);
    check_exec_threads(self);
    check_dev_fd();
    check_copy_calls();
    check_sched_policy();

    /* A file cut, grown and written at a position, with locks and fsync. */
    struct stat st;
    int fd = open("/tmp/linux-smoke.trunc", O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(fd >= 0 && write(fd, "hello", 5) == 5 && ftruncate(fd, 0) == 0 && fstat(fd, &st) == 0 &&
              st.st_size == 0 && ftruncate(fd, 100) == 0 && fstat(fd, &st) == 0 && st.st_size == 100,
          "ftruncate");
    check(pwrite(fd, "ab", 2, 10) == 2 && pread(fd, b, 2, 10) == 2 && memcmp(b, "ab", 2) == 0,
          "pwrite");
    check(flock(fd, LOCK_EX) == 0 && fsync(fd) == 0 && flock(fd, LOCK_UN) == 0, "flock, fsync");
    /* Locks are kept: another process meets them. */
    struct flock fl = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 0, .l_len = 10};
    check(flock(fd, LOCK_EX) == 0 && fcntl(fd, F_SETLK, &fl) == 0, "F_SETLK");
    pid_t pid = fork();
    if (pid == 0) {
        int mine = open("/tmp/linux-smoke.trunc", O_RDWR);
        struct flock want = {.l_type = F_RDLCK, .l_whence = SEEK_SET, .l_start = 5, .l_len = 1};
        struct flock ofd = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 9, .l_len = 1};
        struct flock free_ = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 10, .l_len = 0};
        int ok = flock(mine, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK &&
                 fcntl(mine, F_SETLK, &want) < 0 && errno == EAGAIN &&
                 fcntl(mine, F_GETLK, &want) == 0 && want.l_type == F_WRLCK && want.l_pid == getppid() &&
                 fcntl(mine, F_OFD_SETLK, &ofd) < 0 && errno == EAGAIN && fcntl(mine, F_SETLK, &free_) == 0;
        _exit(ok ? 0 : 1);
    }
    int lstatus = 0;
    check(pid > 0 && waitpid(pid, &lstatus, 0) == pid && WIFEXITED(lstatus) && WEXITSTATUS(lstatus) == 0,
          "flock and record locks are kept");
    close(fd);
    /* No hard links; O_NOFOLLOW and O_DIRECTORY are kept. */
    check(link("/tmp/linux-smoke.trunc", "/tmp/linux-smoke.link") < 0 && errno == EPERM, "link: EPERM");
    unlink("/tmp/linux-smoke.link");
    check(symlink("linux-smoke.trunc", "/tmp/linux-smoke.link") == 0 &&
              open("/tmp/linux-smoke.link", O_RDONLY | O_NOFOLLOW) < 0 && errno == ELOOP,
          "O_NOFOLLOW");
    check(open("/tmp/linux-smoke.trunc", O_RDONLY | O_DIRECTORY) < 0 && errno == ENOTDIR, "O_DIRECTORY");
    /* A trailing slash names a directory: a file with one is ENOTDIR, a
     * symlink to a directory is followed through it (issue #583). */
    check(stat("/tmp/linux-smoke.trunc/", &st) < 0 && errno == ENOTDIR, "stat of FILE/: ENOTDIR");
    check(open("/tmp/linux-smoke.trunc/", O_RDONLY) < 0 && errno == ENOTDIR, "open of FILE/: ENOTDIR");
    check(symlink("/tmp", "/tmp/linux-smoke.dirlink") == 0 && stat("/tmp/linux-smoke.dirlink/", &st) == 0 &&
              S_ISDIR(st.st_mode) && lstat("/tmp/linux-smoke.dirlink/", &st) == 0 && S_ISDIR(st.st_mode),
          "LINK-TO-DIR/ follows the link");
    unlink("/tmp/linux-smoke.dirlink");
    unlink("/tmp/linux-smoke.link");
    unlink("/tmp/linux-smoke.trunc");
    /* A dangling link's own owner and mode can be set (apk sets a .so.N
     * link's before it unpacks the library), not what it points to. */
    check(symlink("linux-smoke.nothing", "/tmp/linux-smoke.dangle") == 0 && lchown("/tmp/linux-smoke.dangle", 0, 0) == 0 &&
              fchownat(AT_FDCWD, "/tmp/linux-smoke.dangle", 0, 0, AT_SYMLINK_NOFOLLOW) == 0 &&
              chown("/tmp/linux-smoke.dangle", 0, 0) < 0 && errno == ENOENT,
          "lchown of a dangling link");
    unlink("/tmp/linux-smoke.dangle");

    /* MADV_DONTNEED: the pages read as zero again (allocators count on it). */
    char *m = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (m != MAP_FAILED) {
        memset(m, 0x5a, 8192);
    }
    check(m != MAP_FAILED && madvise(m, 8192, MADV_DONTNEED) == 0 && m[0] == 0 && m[8191] == 0,
          "madvise MADV_DONTNEED");
    if (m != MAP_FAILED) {
        munmap(m, 8192);
    }
}

/* One raw query for github.com's A record, sent as the resolver sends
 * it (`__res_msend`), with what came back: run when `dns` failed, to say
 * which step loses the answer. Each probe has its own socket: a query to
 * `ns` alone; to `ns` then to `dead`; to `dead` then to `ns`, and `ns`
 * again after a wait. (No printf: musl's wants the quad-float builtins the
 * static link has not.) */
static void out_num(long n) {
    char b[24];
    int i = sizeof b;
    unsigned long u = n < 0 ? -(unsigned long)n : (unsigned long)n;
    b[--i] = 0;
    do {
        b[--i] = '0' + u % 10;
        u /= 10;
    } while (u);
    if (n < 0) {
        b[--i] = '-';
    }
    out(b + i);
}

static void probe_wait(int fd, const char *what) {
    struct pollfd p = { .fd = fd, .events = POLLIN };
    struct sockaddr_in from = { 0 };
    socklen_t fl = sizeof from;
    unsigned char a[512];
    int ready = poll(&p, 1, 3000);
    ssize_t n = ready > 0 ? recvfrom(fd, a, sizeof a, 0, (struct sockaddr *)&from, &fl) : -1;
    out("probe: ");
    out(what);
    out(": poll ");
    out_num(ready);
    out(", recvfrom ");
    out_num(n);
    if (n < 0) {
        out(" ");
        out(strerror(errno));
    }
    out(" from ");
    // (inet_ntoa is a printf too.)
    for (int i = 0; i < 4; i++) {
        out_num(((unsigned char *)&from.sin_addr)[i]);
        out(i < 3 ? "." : ":");
    }
    out_num(ntohs(from.sin_port));
    out(" rcode ");
    out_num(n >= 4 ? a[3] & 15 : -1);
    out("\n");
}

static void probe_send(int fd, const unsigned char *q, size_t len, const struct sockaddr_in *to, const char *what) {
    ssize_t n = sendto(fd, q, len, 0, (const struct sockaddr *)to, sizeof *to);
    out("probe: sendto ");
    out(what);
    out(" ");
    out_num(n);
    if (n < 0) {
        out(" ");
        out(strerror(errno));
    }
    out("\n");
}

/* `inet6`: IPv6 datagrams through the layer, between two of its own
 * sockets: an AF_INET6 one's port is on `::` (getsockname names it), a
 * datagram to [::1] reaches it from ::1, and one from an AF_INET socket
 * to 127.0.0.1 from ::ffff:127.0.0.1 (dual stack, as on Linux). */
static int inet6_udp(void) {
    static const unsigned char mapped[16] = { [10] = 0xff, [11] = 0xff, [12] = 127, [15] = 1 };
    struct sockaddr_in6 me = { 0 }, to = { 0 }, from;
    struct sockaddr_in to4 = { 0 };
    socklen_t len = sizeof me;
    char buf[8];
    int s = socket(AF_INET6, SOCK_DGRAM, 0);
    int c6 = socket(AF_INET6, SOCK_DGRAM, 0);
    int c4 = socket(AF_INET, SOCK_DGRAM, 0);
    check(s >= 0 && c6 >= 0 && c4 >= 0, "socket AF_INET6/AF_INET SOCK_DGRAM");
    check(getsockname(s, (struct sockaddr *)&me, &len) == 0 && me.sin6_family == AF_INET6
              && me.sin6_port != 0 && IN6_IS_ADDR_UNSPECIFIED(&me.sin6_addr),
          "getsockname: [::]:port");
    to.sin6_family = AF_INET6;
    to.sin6_port = me.sin6_port;
    to.sin6_addr = in6addr_loopback;
    check(sendto(c6, "six", 3, 0, (struct sockaddr *)&to, sizeof to) == 3, "sendto [::1]");
    len = sizeof from;
    check(recvfrom(s, buf, sizeof buf, 0, (struct sockaddr *)&from, &len) == 3 && memcmp(buf, "six", 3) == 0
              && from.sin6_family == AF_INET6 && IN6_IS_ADDR_LOOPBACK(&from.sin6_addr),
          "recvfrom: from ::1");
    to4.sin_family = AF_INET;
    to4.sin_port = me.sin6_port;
    to4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    check(sendto(c4, "four", 4, 0, (struct sockaddr *)&to4, sizeof to4) == 4, "sendto 127.0.0.1");
    len = sizeof from;
    check(recvfrom(s, buf, sizeof buf, 0, (struct sockaddr *)&from, &len) == 4 && memcmp(buf, "four", 4) == 0
              && memcmp(from.sin6_addr.s6_addr, mapped, 16) == 0,
          "recvfrom: from ::ffff:127.0.0.1");
    close(s);
    close(c6);
    close(c4);
    out(failures ? "LINUX-INET6 FAIL\n" : "LINUX-INET6 OK\n");
    return failures != 0;
}

/* A TCP client of 127.0.0.1:port (network order), connected. */
static int tcp_client(in_port_t port) {
    struct sockaddr_in to = { .sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd >= 0 && connect(fd, (struct sockaddr *)&to, sizeof to) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/* A TCP listener on a free port of 127.0.0.1, `me` its address. */
static int tcp_listener(struct sockaddr_in *me) {
    socklen_t len = sizeof *me;
    int ls = socket(AF_INET, SOCK_STREAM, 0);
    *me = (struct sockaddr_in){ .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    check(ls >= 0 && bind(ls, (struct sockaddr *)me, sizeof *me) == 0 && listen(ls, 8) == 0
              && getsockname(ls, (struct sockaddr *)me, &len) == 0,
          "TCP listener on a free port");
    return ls;
}

/* The connection from `c` accepted as `a` carries a byte each way. */
static int tcp_carries(int c, int a) {
    char b = 0;
    return a >= 0 && write(c, "x", 1) == 1 && read(a, &b, 1) == 1 && b == 'x' && write(a, "y", 1) == 1
        && read(c, &b, 1) == 1 && b == 'y';
}

/* An accept with no fd free is EMFILE, and the connection waits for the
 * next, TCP and AF_UNIX. */
static void accept_without_fd(void) {
    static int fds[4096];
    struct sockaddr_in me;
    for (int i = 0; i < 2; i++) {
        int ls = i ? un_listener("@linux-emfile") : tcp_listener(&me);
        int c = i ? un_connect("@linux-emfile") : tcp_client(me.sin_port);
        struct pollfd p = { .fd = ls, .events = POLLIN };
        int n = 0, a, err;
        check(c >= 0 && poll(&p, 1, 5000) == 1, "a connection to accept with no fd free");
        while (n < 4096 && (fds[n] = dup(0)) >= 0) {
            n++;
        }
        a = accept(ls, NULL, NULL);
        err = errno;
        while (n > 0) {
            close(fds[--n]);
        }
        check(a < 0 && err == EMFILE, "accept with no fd free: EMFILE");
        check(poll(&p, 1, 5000) == 1 && tcp_carries(c, a = accept(ls, NULL, NULL)),
              "accept with no fd free leaves the connection to the next");
        close(a);
        close(c);
        close(ls);
    }
}

static volatile int accepting;

static void *accept_on(void *arg) {
    accepting = 1;
    return (void *)(long)accept(*(int *)arg, NULL, NULL);
}

/* A listener closed under another thread's accept lives until that
 * returns, and the next listener's connections are its own. */
static void tcp_closed_under_accept(void) {
    struct sockaddr_in first, second;
    int l = tcp_listener(&first), closed = l;
    pthread_t t;
    void *r;
    check(pthread_create(&t, NULL, accept_on, &closed) == 0, "a thread to accept");
    while (!accepting) {
        usleep(1000);
    }
    usleep(500 * 1000);
    close(l);
    usleep(300 * 1000);
    l = tcp_listener(&second);
    int c = tcp_client(second.sin_port);
    struct pollfd p = { .fd = l, .events = POLLIN };
    int a = c >= 0 && poll(&p, 1, 5000) == 1 ? accept(l, NULL, NULL) : -1;
    check(tcp_carries(c, a), "TCP the connection of a listener after one closed under an accept");
    int c1 = tcp_client(first.sin_port);
    check(c1 >= 0, "TCP a listener closed under an accept takes that one's connection");
    if (c1 >= 0) {
        pthread_join(t, &r);
        check(tcp_carries(c1, (int)(long)r), "TCP accept on a listener closed under it");
        close((int)(long)r);
    }
    close(a);
    close(c);
    close(c1);
    close(l);
}

static void on_tick(int sig) {
    (void)sig;
}

/* accepts interrupted by signals while netd's request ring is full of
 * another process's datagrams: EINTR, and no connection is lost to it. */
static void tcp_accept_signalled(void) {
    struct sockaddr_in me, sink = { .sin_family = AF_INET, .sin_port = htons(6001),
                                    .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    struct sigaction sa = { .sa_handler = on_tick }, was;
    struct itimerval tick = { { 0, 1000 }, { 0, 1000 } }, off = { { 0, 0 }, { 0, 0 } };
    int ls = tcp_listener(&me), got = 0, tries;
    pid_t flood[2];
    for (int i = 0; i < 2; i++) {
        if ((flood[i] = fork()) == 0) {
            int u = socket(AF_INET, SOCK_DGRAM, 0);
            for (;;) {
                sendto(u, "x", 1, 0, (struct sockaddr *)&sink, sizeof sink);
            }
        }
    }
    sigaction(SIGALRM, &sa, &was);
    for (int i = 0; i < 20 && got == i; i++) {
        struct pollfd p = { .fd = ls, .events = POLLIN };
        int c = tcp_client(me.sin_port), a = -1;
        if (c < 0 || poll(&p, 1, 5000) != 1) {
            break;
        }
        setitimer(ITIMER_REAL, &tick, NULL);
        for (tries = 0; (a = accept(ls, NULL, NULL)) < 0 && errno == EINTR; tries++) {
            /* A slow machine may give it no time between two signals. */
            if (tries == 200) {
                setitimer(ITIMER_REAL, &off, NULL);
            }
        }
        setitimer(ITIMER_REAL, &off, NULL);
        got += tcp_carries(c, a);
        close(a);
        close(c);
    }
    for (int i = 0; i < 2; i++) {
        kill(flood[i], SIGKILL);
        waitpid(flood[i], NULL, 0);
    }
    sigaction(SIGALRM, &was, NULL);
    check(got == 20, "TCP accept interrupted by signals loses no connection");
    close(ls);
}

/* Two processes accept from one listener: each of its connections is one
 * process's, and both accepts end with EINVAL when it is shut down. */
static void tcp_shared_listener(void) {
    struct sockaddr_in me = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t len = sizeof me;
    int ls = socket(AF_INET, SOCK_STREAM, 0), got[2], served = 0, once = 0, ended = 0;
    pid_t pids[2];
    char b;
    check(ls >= 0 && bind(ls, (struct sockaddr *)&me, sizeof me) == 0 && listen(ls, 8) == 0
              && getsockname(ls, (struct sockaddr *)&me, &len) == 0 && pipe(got) == 0,
          "TCP a listener to share");
    for (int i = 0; i < 2; i++) {
        pids[i] = fork();
        if (pids[i] == 0) {
            int a;
            while ((a = accept(ls, NULL, NULL)) >= 0) {
                b = read(a, &b, 1) == 1 ? 'y' : 'n';
                if (write(got[1], &b, 1) != 1 || write(a, "x", 1) != 1) {
                    _exit(1);
                }
                close(a);
            }
            _exit(errno != EINVAL);
        }
    }
    close(got[1]);
    for (int i = 0; i < 30; i++) {
        struct pollfd p = { .fd = tcp_client(me.sin_port), .events = POLLIN };
        served += p.fd >= 0 && write(p.fd, "x", 1) == 1 && poll(&p, 1, 5000) == 1 && read(p.fd, &b, 1) == 1;
        close(p.fd);
    }
    shutdown(ls, SHUT_RDWR);
    for (int i = 0; i < 2; i++) {
        int st = -1, tries = 0;
        while (waitpid(pids[i], &st, WNOHANG) == 0 && tries++ < 100) {
            usleep(100 * 1000);
        }
        if (tries > 100) {
            kill(pids[i], SIGKILL);
            waitpid(pids[i], &st, 0);
        }
        ended += st == 0;
    }
    while (read(got[0], &b, 1) == 1) {
        once += b == 'y' ? 1 : 100;
    }
    check(served == 30 && once == 30, "TCP listener two processes share: each connection one's");
    check(ended == 2, "TCP accept on a listener another process shut down: EINVAL");
    close(got[0]);
    close(ls);
}

/* `tcp`: a TCP server over loopback, set up as Bun's HTTP server does
 * (Claude Code's sign-in listener): non-blocking, SO_REUSEADDR, bound to
 * 127.0.0.1 port 0, TCP_DEFER_ACCEPT, the port from getsockname;
 * connections accepted after epoll and after poll; an IPv6 listener on ::
 * takes IPv4 connections too; two processes share one. */
static int tcp_server(void) {
    struct sockaddr_in me = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) }, got, peer;
    struct sockaddr_in6 me6 = { .sin6_family = AF_INET6 }, peer6;
    static const unsigned char mapped[16] = { [10] = 0xff, [11] = 0xff, [12] = 127, [15] = 1 };
    struct epoll_event ev = { .events = EPOLLIN, .data.u64 = 7 };
    socklen_t len = sizeof got;
    int on = 1;
    char b[8];
    int ls = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, IPPROTO_TCP);
    check(ls >= 0 && setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &on, sizeof on) == 0
              && bind(ls, (struct sockaddr *)&me, sizeof me) == 0 && listen(ls, 512) == 0
              && setsockopt(ls, IPPROTO_TCP, TCP_DEFER_ACCEPT, &on, sizeof on) == 0,
          "TCP socket, bind 127.0.0.1:0, listen");
    check(getsockname(ls, (struct sockaddr *)&got, &len) == 0 && got.sin_family == AF_INET && got.sin_port != 0
              && got.sin_addr.s_addr == htonl(INADDR_LOOPBACK),
          "TCP getsockname: the port listen chose");
    int other = socket(AF_INET, SOCK_STREAM, 0);
    me.sin_port = got.sin_port;
    check(other >= 0 && bind(other, (struct sockaddr *)&me, sizeof me) == 0 && listen(other, 1) < 0 && errno == EADDRINUSE,
          "TCP listen on a taken port: EADDRINUSE");
    close(other);
    check(accept4(ls, NULL, NULL, 0) < 0 && errno == EAGAIN, "TCP nonblocking accept: EAGAIN");

    int ep = epoll_create1(EPOLL_CLOEXEC);
    check(ep >= 0 && epoll_ctl(ep, EPOLL_CTL_ADD, ls, &ev) == 0, "epoll_ctl add the listener");
    int c = tcp_client(got.sin_port);
    check(c >= 0, "TCP connect to the listener");
    struct epoll_event out_ev;
    check(epoll_wait(ep, &out_ev, 1, 10000) == 1 && out_ev.data.u64 == 7, "epoll_wait: a connection to accept");
    len = sizeof peer;
    int a = accept4(ls, (struct sockaddr *)&peer, &len, SOCK_CLOEXEC);
    check(a >= 0 && peer.sin_family == AF_INET && peer.sin_addr.s_addr == htonl(INADDR_LOOPBACK) && peer.sin_port != 0,
          "TCP accept4: the peer is 127.0.0.1");
    check(accept4(ls, NULL, NULL, 0) < 0 && errno == EAGAIN, "TCP accept: taken, nothing more waiting");
    len = sizeof got;
    check(getsockname(a, (struct sockaddr *)&me, &len) == 0 && me.sin_port == got.sin_port,
          "TCP getsockname of an accepted socket: the listener's port");
    check(write(c, "ping", 4) == 4 && read(a, b, 4) == 4 && memcmp(b, "ping", 4) == 0
              && write(a, "pong", 4) == 4 && read(c, b, 4) == 4 && memcmp(b, "pong", 4) == 0,
          "TCP exchange over an accepted socket");
    close(a);
    close(c);

    struct pollfd p = { .fd = ls, .events = POLLIN };
    c = tcp_client(got.sin_port);
    check(c >= 0 && poll(&p, 1, 10000) == 1 && (p.revents & POLLIN), "TCP poll: a second connection");
    a = accept(ls, NULL, NULL);
    check(a >= 0 && write(c, "x", 1) == 1 && read(a, b, 1) == 1 && b[0] == 'x', "TCP accept of the second");
    close(a);
    close(c);
    close(ep);
    close(ls);

    /* SO_REUSEPORT on both sockets, as Caddy sets it on its listeners: two
     * of them on one port, and the second has it once the first closed (a
     * reload: the new listener is up before the old one goes). */
    struct sockaddr_in shared = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    int first = socket(AF_INET, SOCK_STREAM, 0);
    int second = socket(AF_INET, SOCK_STREAM, 0);
    int set = 0;
    len = sizeof shared;
    check(first >= 0 && setsockopt(first, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on) == 0
              && bind(first, (struct sockaddr *)&shared, sizeof shared) == 0 && listen(first, 8) == 0
              && getsockname(first, (struct sockaddr *)&shared, &len) == 0 && shared.sin_port != 0,
          "TCP SO_REUSEPORT: a listener");
    len = sizeof set;
    check(getsockopt(first, SOL_SOCKET, SO_REUSEPORT, &set, &len) == 0 && set == 1, "TCP getsockopt SO_REUSEPORT");
    check(second >= 0 && setsockopt(second, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on) == 0
              && bind(second, (struct sockaddr *)&shared, sizeof shared) == 0 && listen(second, 8) == 0,
          "TCP SO_REUSEPORT: a second listener on the port");
    close(first);
    c = tcp_client(shared.sin_port);
    p.fd = second;
    p.revents = 0;
    check(c >= 0 && poll(&p, 1, 10000) == 1 && (p.revents & POLLIN), "TCP SO_REUSEPORT: a connection once the first closed");
    a = accept(second, NULL, NULL);
    check(a >= 0 && write(c, "y", 1) == 1 && read(a, b, 1) == 1 && b[0] == 'y', "TCP SO_REUSEPORT: accepted by the second");
    close(a);
    close(c);

    /* The option is the socket's: set through a duplicate, in this process
     * or a child, the original has it. */
    for (int child = 0; child < 2; child++) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        int d = fcntl(s, F_DUPFD, 0);
        pid_t pid = child ? fork() : 0;
        if (pid == 0) {
            int r = setsockopt(d, SOL_SOCKET, SO_REUSEPORT, &on, sizeof on);
            if (child) {
                _exit(r != 0);
            }
        } else {
            int st = -1;
            check(pid > 0 && waitpid(pid, &st, 0) == pid && st == 0, "TCP SO_REUSEPORT: set by a child");
        }
        set = 0;
        len = sizeof set;
        check(getsockopt(s, SOL_SOCKET, SO_REUSEPORT, &set, &len) == 0 && set == 1,
              "TCP SO_REUSEPORT: set on a duplicate, read on the original");
        check(bind(s, (struct sockaddr *)&shared, sizeof shared) == 0 && listen(s, 8) == 0,
              "TCP SO_REUSEPORT: listen on the original of a duplicate that asked");
        close(d);
        close(s);
    }
    close(second);

    ls = socket(AF_INET6, SOCK_STREAM, 0);
    len = sizeof me6;
    check(ls >= 0 && bind(ls, (struct sockaddr *)&me6, sizeof me6) == 0 && listen(ls, 8) == 0
              && getsockname(ls, (struct sockaddr *)&me6, &len) == 0 && me6.sin6_port != 0,
          "TCP listen on [::]:0");
    c = tcp_client(me6.sin6_port);
    len = sizeof peer6;
    a = c >= 0 ? accept(ls, (struct sockaddr *)&peer6, &len) : -1;
    check(a >= 0 && peer6.sin6_family == AF_INET6 && memcmp(peer6.sin6_addr.s6_addr, mapped, 16) == 0,
          "TCP [::] listener: an IPv4 peer is ::ffff:127.0.0.1");
    close(a);
    close(c);
    close(ls);
    tcp_shared_listener();
    accept_without_fd();
    tcp_closed_under_accept();
    tcp_accept_signalled();
    out(failures ? "LINUX-TCP FAIL\n" : "LINUX-TCP OK\n");
    return failures != 0;
}

static void dns_probe(const char *ns, const char *dead) {
    static const unsigned char q[] = { 0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 6, 'g', 'i', 't', 'h', 'u',
                                       'b', 3, 'c', 'o', 'm', 0, 0, 1, 0, 1 };
    struct sockaddr_in to_ns = { .sin_family = AF_INET, .sin_port = htons(53) }, to_dead = to_ns;
    inet_pton(AF_INET, ns, &to_ns.sin_addr);
    inet_pton(AF_INET, dead, &to_dead.sin_addr);
    for (int step = 0; step < 3; step++) {
        int fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0);
        if (step == 2) {
            probe_send(fd, q, sizeof q, &to_dead, "dead");
            probe_send(fd, q, sizeof q, &to_ns, "ns");
        } else {
            probe_send(fd, q, sizeof q, &to_ns, "ns");
            if (step == 1) {
                probe_send(fd, q, sizeof q, &to_dead, "dead");
            }
        }
        probe_wait(fd, step == 0 ? "ns alone" : step == 1 ? "ns then dead" : "dead then ns");
        if (step == 2) {
            probe_send(fd, q, sizeof q, &to_ns, "ns again");
            probe_wait(fd, "ns again");
        }
        close(fd);
    }
}

/* The answer to a query sent to `ns` is read after a query to `dead` went
 * from the same socket: it is still there, and from `ns` (a layer that
 * connected the socket to the last address sent to reported that as the
 * sender, and dropped what the earlier one had answered). */
static void dns_sender(const char *ns, const char *dead) {
    static const unsigned char q[] = { 0x56, 0x78, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 6, 'g', 'i', 't', 'h', 'u',
                                       'b', 3, 'c', 'o', 'm', 0, 0, 1, 0, 1 };
    struct sockaddr_in to_ns = { .sin_family = AF_INET, .sin_port = htons(53) }, to_dead = to_ns, from = { 0 };
    struct pollfd p;
    socklen_t fl = sizeof from;
    unsigned char a[512];
    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    inet_pton(AF_INET, ns, &to_ns.sin_addr);
    inet_pton(AF_INET, dead, &to_dead.sin_addr);
    p.fd = fd;
    p.events = POLLIN;
    int sent = sendto(fd, q, sizeof q, 0, (struct sockaddr *)&to_ns, sizeof to_ns) == (ssize_t)sizeof q;
    int ready = sent && poll(&p, 1, 10000) == 1;
    int later = ready && sendto(fd, q, sizeof q, 0, (struct sockaddr *)&to_dead, sizeof to_dead) == (ssize_t)sizeof q;
    ssize_t n = later ? recvfrom(fd, a, sizeof a, 0, (struct sockaddr *)&from, &fl) : -1;
    check(n >= 12 && a[0] == 0x56 && a[1] == 0x78 && from.sin_addr.s_addr == to_ns.sin_addr.s_addr &&
              from.sin_port == htons(53),
          "a datagram's sender is its own, after a send elsewhere");
    close(fd);
}

/* CPU faults raise their signals (user/c/fault_smoke.c natively): SIGILL
 * for an undefined instruction and SIGSEGV for a PROT_NONE page, with
 * si_code and si_addr, left with siglongjmp; then a SIGSEGV handler that
 * makes the page writable and returns, after which the store has run with
 * the registers it had (the ones a syscall's return does not keep: x86's
 * rcx, r11 and flags, aarch64's NZCV, the result and number registers). */
static sigjmp_buf fault_env;
static volatile int fault_sig, fault_code;
static void *volatile fault_addr;
static char *fault_page;

static void on_fault_leave(int sig, siginfo_t *si, void *uc) {
    (void)uc;
    fault_sig = sig;
    fault_code = si->si_code;
    fault_addr = si->si_addr;
    siglongjmp(fault_env, 1);
}

static void on_fault_fix(int sig, siginfo_t *si, void *uc) {
    (void)uc;
    fault_sig = sig;
    fault_addr = si->si_addr;
    mprotect(fault_page, 4096, PROT_READ | PROT_WRITE);
}

static void fault_catch(int sig, void (*fn)(int, siginfo_t *, void *)) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = fn;
    sa.sa_flags = SA_SIGINFO;
    sigaction(sig, &sa, NULL);
}

static int fault_store_resumes(volatile char *p) {
#if defined(__x86_64__)
    register unsigned long rax __asm__("rax") = 0x1111111111111111UL;
    register unsigned long rcx __asm__("rcx") = 0x2222222222222222UL;
    register unsigned long r11 __asm__("r11") = 0x3333333333333333UL;
    unsigned char cf;
    __asm__ volatile("stc\n\tmovb $1, (%[p])\n\tsetc %[cf]"
                     : "+r"(rax), "+r"(rcx), "+r"(r11), [cf] "=r"(cf)
                     : [p] "r"(p)
                     : "memory");
    return rax == 0x1111111111111111UL && rcx == 0x2222222222222222UL && r11 == 0x3333333333333333UL && cf == 1 &&
           p[0] == 1;
#elif defined(__aarch64__)
    register unsigned long x0 __asm__("x0") = 0x1111111111111111UL;
    register unsigned long x8 __asm__("x8") = 0x2222222222222222UL;
    unsigned long nzcv;
    __asm__ volatile("cmp xzr, xzr\n\tstrb %w[one], [%[p]]\n\tmrs %[f], nzcv"
                     : "+r"(x0), "+r"(x8), [f] "=r"(nzcv)
                     : [p] "r"(p), [one] "r"(1)
                     : "memory", "cc");
    return x0 == 0x1111111111111111UL && x8 == 0x2222222222222222UL && nzcv >> 28 == 0x6 && p[0] == 1;
#else
    register unsigned long a0 __asm__("a0") = 0x1111111111111111UL;
    register unsigned long a7 __asm__("a7") = 0x2222222222222222UL;
    __asm__ volatile("sb %[one], 0(%[p])" : "+r"(a0), "+r"(a7) : [p] "r"(p), [one] "r"(1) : "memory");
    return a0 == 0x1111111111111111UL && a7 == 0x2222222222222222UL && p[0] == 1;
#endif
}

#if defined(__x86_64__)
/* x86's single step: three SIGTRAPs, one per instruction after popfq; the
 * handler starts with TF clear (else it would trap again with SIGTRAP
 * blocked), rt_sigreturn puts it back, and the third handler turns it off
 * in the ucontext. */
static volatile int steps;
static void on_step(int sig, siginfo_t *si, void *ucv) {
    ucontext_t *uc = ucv;
    unsigned long flags;
    (void)sig;
    __asm__ volatile("pushfq\n\tpopq %0" : "=r"(flags));
    if ((flags & 0x100) != 0 || si->si_code != TRAP_TRACE) {
        steps = -100;
    }
    if (++steps == 3) {
        uc->uc_mcontext.gregs[REG_EFL] &= ~0x100L;
    }
}

static void check_single_step(void) {
    fault_catch(SIGTRAP, on_step);
    steps = 0;
    __asm__ volatile("pushfq\n\torq $0x100, (%%rsp)\n\tpopfq\n\tnop\n\tnop\n\tnop\n\tnop\n\tnop" ::: "memory", "cc");
    signal(SIGTRAP, SIG_DFL);
    check(steps == 3, "single step: a SIGTRAP per instruction, the handler without TF");
}

#define NON_CANONICAL 0x0000800000001000UL

static void poison_return_sp(int sig, siginfo_t *si, void *ucv) {
    (void)sig;
    (void)si;
    ucontext_t *uc = ucv;
    uc->uc_mcontext.gregs[REG_RSP] = NON_CANONICAL;
}

static void check_invalid_signal_returns(void) {
    int status = 0;
    pid_t child = fork();
    if (child == 0) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = poison_return_sp;
        sa.sa_flags = SA_SIGINFO;
        sigaction(SIGUSR1, &sa, NULL);
        raise(SIGUSR1);
        _exit(1);
    }
    check(child > 0 && waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV,
          "rt_sigreturn rejects a non-canonical stack");

    status = 0;
    child = fork();
    if (child == 0) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = (void (*)(int))(uintptr_t)NON_CANONICAL;
        sigaction(SIGUSR1, &sa, NULL);
        raise(SIGUSR1);
        _exit(1);
    }
    check(child > 0 && waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV,
          "signal delivery rejects a non-canonical handler");
}
#endif

static void check_faults(void) {
    fault_catch(SIGILL, on_fault_leave);
    fault_sig = 0;
    if (sigsetjmp(fault_env, 1) == 0) {
#if defined(__x86_64__)
        __asm__ volatile("ud2");
#elif defined(__aarch64__)
        __asm__ volatile("udf #0");
#else
        __asm__ volatile("unimp");
#endif
    }
    signal(SIGILL, SIG_DFL);
#if defined(__x86_64__)
    int ill = ILL_ILLOPN;
#else
    int ill = ILL_ILLOPC;
#endif
    check(fault_sig == SIGILL && fault_code == ill && fault_addr != NULL, "SIGILL from an undefined instruction");

    fault_page = mmap(NULL, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    check(fault_page != MAP_FAILED, "mmap PROT_NONE");
    if (fault_page == MAP_FAILED) {
        return;
    }
    fault_catch(SIGSEGV, on_fault_leave);
    fault_sig = 0;
    if (sigsetjmp(fault_env, 1) == 0) {
        (void)*(volatile char *)(fault_page + 8);
    }
    sigset_t now;
    sigprocmask(SIG_BLOCK, NULL, &now);
    check(fault_sig == SIGSEGV && fault_code == SEGV_ACCERR && fault_addr == fault_page + 8 &&
              !sigismember(&now, SIGSEGV),
          "SIGSEGV from a PROT_NONE page, si_addr, mask back after siglongjmp");

    fault_catch(SIGSEGV, on_fault_fix);
    fault_sig = 0;
    int kept = fault_store_resumes(fault_page + 16);
    signal(SIGSEGV, SIG_DFL);
    check(fault_sig == SIGSEGV && fault_addr == fault_page + 16 && kept,
          "a SIGSEGV handler returns to the store, registers kept");
    munmap(fault_page, 4096);
#if defined(__x86_64__)
    check_single_step();
    check_invalid_signal_returns();
#endif
}

/* The calling thread's syscall count in the layer's trace (level 2,
 * `/proc/linux_trace`), or -1. */
static long traced_calls(void) {
    int fd = open("/proc/linux_trace", O_WRONLY);
    if (fd < 0 || write(fd, "2", 1) != 1) {
        if (fd >= 0) close(fd);
        return -1;
    }
    close(fd);
    static char text[65536];
    fd = open("/proc/linux_trace", O_RDONLY);
    long n = fd < 0 ? -1 : read(fd, text, sizeof text - 1);
    if (fd >= 0) close(fd);
    if (n <= 0) return -1;
    text[n] = 0;
    /* "tid N pid ", without stdio (its printf needs long double helpers
     * this build does not link on aarch64). */
    char num[24], want[40];
    long tid = (long)syscall(SYS_gettid);
    int k = sizeof num;
    num[--k] = 0;
    do num[--k] = (char)('0' + tid % 10); while ((tid /= 10) && k > 0);
    strcpy(want, "tid ");
    strcat(want, num + k);
    strcat(want, " pid ");
    for (char *p = text; (p = strstr(p, want)); p++) {
        if (p == text || p[-1] == '\n') {
            char *colon = strchr(p, ':');
            return colon ? strtol(colon + 1, 0, 10) : -1;
        }
    }
    return -1;
}

/* The vDSO's symbol `name`, from its DT_HASH symbol table (its addresses
 * are offsets from where it is mapped); NULL when absent. */
static void *vdso_sym(const char *name) {
    const unsigned char *base = (const unsigned char *)getauxval(AT_SYSINFO_EHDR);
    if (!base) return NULL;
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)base;
    const Elf64_Phdr *ph = (const Elf64_Phdr *)(base + eh->e_phoff);
    const Elf64_Dyn *dyn = NULL;
    for (int i = 0; i < eh->e_phnum; i++) {
        if (ph[i].p_type == PT_DYNAMIC) dyn = (const Elf64_Dyn *)(base + ph[i].p_vaddr);
    }
    const Elf64_Sym *sym = NULL;
    const char *str = NULL;
    const Elf32_Word *hash = NULL;
    for (; dyn && dyn->d_tag != DT_NULL; dyn++) {
        if (dyn->d_tag == DT_SYMTAB) sym = (const Elf64_Sym *)(base + dyn->d_un.d_ptr);
        if (dyn->d_tag == DT_STRTAB) str = (const char *)(base + dyn->d_un.d_ptr);
        if (dyn->d_tag == DT_HASH) hash = (const Elf32_Word *)(base + dyn->d_un.d_ptr);
    }
    if (!sym || !str || !hash) return NULL;
    for (Elf32_Word i = 0; i < hash[1]; i++) {
        if (sym[i].st_name && sym[i].st_shndx != SHN_UNDEF && strcmp(str + sym[i].st_name, name) == 0) {
            return (void *)(base + sym[i].st_value);
        }
    }
    return NULL;
}

/* The vDSO (docs/linux-compat.md, "vDSO"): AT_SYSINFO_EHDR names it, the
 * monotonic clock read through it agrees with the syscall's and never goes
 * back, and reading it makes no syscall (the trace's count of this thread
 * hardly moves over a thousand reads). The wall clock still answers,
 * through the syscall, which the vDSO makes itself for a caller that uses
 * it directly, as Go does (it never falls back). */
static void check_vdso(void) {
    const unsigned char *eh = (const unsigned char *)getauxval(AT_SYSINFO_EHDR);
    check(eh && memcmp(eh, "\177ELF", 4) == 0, "AT_SYSINFO_EHDR names the vDSO");
    struct timespec a, b, c;
    int back = 0;
    for (int i = 0; i < 200; i++) {
        clock_gettime(CLOCK_MONOTONIC, &a);
        syscall(SYS_clock_gettime, CLOCK_MONOTONIC, &b);
        clock_gettime(CLOCK_MONOTONIC, &c);
        long long ta = a.tv_sec * 1000000000LL + a.tv_nsec;
        long long tb = b.tv_sec * 1000000000LL + b.tv_nsec;
        long long tc = c.tv_sec * 1000000000LL + c.tv_nsec;
        if (tb < ta || tc < tb || a.tv_nsec < 0 || a.tv_nsec >= 1000000000L) back++;
    }
    check(back == 0, "vDSO and syscall monotonic times in order");
    struct timespec r;
    check(clock_gettime(CLOCK_REALTIME, &r) == 0 && r.tv_sec > 1600000000L, "CLOCK_REALTIME through the syscall");
#if defined(__aarch64__)
    int (*vdso_cgt)(clockid_t, struct timespec *) = (int (*)(clockid_t, struct timespec *))vdso_sym("__kernel_clock_gettime");
#else
    int (*vdso_cgt)(clockid_t, struct timespec *) = (int (*)(clockid_t, struct timespec *))vdso_sym("__vdso_clock_gettime");
#endif
    struct timespec v = { 0, -1 }, s;
    check(vdso_cgt && vdso_cgt(CLOCK_REALTIME, &v) == 0 && syscall(SYS_clock_gettime, CLOCK_REALTIME, &s) == 0 &&
              v.tv_nsec >= 0 && v.tv_sec <= s.tv_sec && s.tv_sec - v.tv_sec < 5,
          "the vDSO's clock_gettime answers CLOCK_REALTIME itself (Go's way)");
    long before = traced_calls();
    for (int i = 0; i < 1000; i++) clock_gettime(CLOCK_MONOTONIC, &a);
    long after = traced_calls();
    if (before < 0 || after < 0) {
        out("vdso: no /proc/linux_trace: syscall count not checked\n");
    } else {
        check(after - before < 50, "a thousand vDSO reads make no syscalls");
    }
    int fd = open("/proc/linux_trace", O_WRONLY);
    if (fd >= 0) {
        if (write(fd, "0", 1) != 1) out("vdso: trace not reset\n");
        close(fd);
    }
}

/* Paths up to PATH_MAX, 4096 with the NUL (docs/fs.md): a file at a
 * 4095-byte path is made and stat'ed, by the path and by its name from a
 * deep cwd; one of 4096 bytes fails with ENAMETOOLONG. myos counts the
 * limit on the whole path it comes to, so a short name the cwd makes 4096
 * bytes long fails too; Linux, counting the path as given, makes it. */
static void check_path_max(void) {
    static char dir[PATH_MAX + 2], path[PATH_MAX + 2], name[256];
    const char *top = "/tmp/linux-smoke-pathmax";
    int whole = access("/proc/platform", F_OK) == 0;
    struct stat st;
    size_t n;
    int fd, ok;

    strcpy(dir, top);
    mkdir(dir, 0700);
    while ((n = strlen(dir)) + 101 <= 4000) {
        dir[n] = '/';
        memset(dir + n + 1, 'd', 100);
        dir[n + 101] = '\0';
        mkdir(dir, 0700);
    }
    n = PATH_MAX - 1 - strlen(dir) - 1;
    memset(name, 'f', n);
    name[n] = '\0';
    /* No stdio: printf's long double needs builtins the static link has
     * not on aarch64 and riscv64. */
    strcpy(path, dir);
    strcat(path, "/");
    strcat(path, name);
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    ok = fd >= 0 && strlen(path) == PATH_MAX - 1 && stat(path, &st) == 0 && chdir(dir) == 0 && stat(name, &st) == 0;
    if (fd >= 0) {
        close(fd);
    }
    check(ok, "a 4095-byte path: open, stat, its name from the deep cwd");

    strcat(path, "g");
    errno = 0;
    check(open(path, O_WRONLY | O_CREAT, 0600) < 0 && errno == ENAMETOOLONG, "a 4096-byte path: open ENAMETOOLONG");
    errno = 0;
    check(stat(path, &st) < 0 && errno == ENAMETOOLONG, "a 4096-byte path: stat ENAMETOOLONG");
    strcat(name, "g");
    errno = 0;
    fd = open(name, O_WRONLY | O_CREAT, 0600);
    check(whole ? fd < 0 && errno == ENAMETOOLONG : fd >= 0, "4096 bytes with the cwd: open");
    errno = 0;
    check(whole ? mkdir(name, 0700) < 0 && errno == ENAMETOOLONG : stat(name, &st) == 0,
          "4096 bytes with the cwd: mkdir, stat");
    if (fd >= 0) {
        close(fd);
        unlink(name);
    }

    chdir("/");
    path[strlen(path) - 1] = '\0';
    unlink(path);
    while (strlen(dir) > strlen(top)) {
        rmdir(dir);
        *strrchr(dir, '/') = '\0';
    }
    rmdir(dir);
}

static volatile sig_atomic_t pipe_signals;

static void on_pipe(int sig) {
    (void)sig;
    pipe_signals++;
}

/* SIGPIPE: a write to a pipe whose reader closed kills the writer (a
 * forked child) at the default action, and is EPIPE with the handler run
 * when caught; on a stream socket whose peer closed, send with
 * MSG_NOSIGNAL is EPIPE alone, a plain write EPIPE with the signal. */
static void check_sigpipe(void) {
    int p[2], sv[2], status;
    char ch = 'x';
    pid_t pid;
    if (pipe(p) != 0 || close(p[0]) != 0) {
        check(0, "sigpipe: pipe");
        return;
    }
    pid = fork();
    if (pid == 0) {
        write(p[1], &ch, 1);
        _exit(3);
    }
    check(pid > 0 && waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGPIPE,
          "sigpipe: a write without a reader ends the writer");
    signal(SIGPIPE, on_pipe);
    errno = 0;
    check(write(p[1], &ch, 1) == -1 && errno == EPIPE && pipe_signals == 1, "sigpipe: caught, EPIPE and the handler");
    close(p[1]);
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0 || close(sv[1]) != 0) {
        check(0, "sigpipe: socketpair");
        return;
    }
    /* The hangup reaches the other end through netd: give it a moment. */
    for (int i = 0; i < 50; i++) {
        struct pollfd pfd = { sv[0], POLLOUT, 0 };
        if (poll(&pfd, 1, 100) == 1 && (pfd.revents & (POLLHUP | POLLERR))) {
            break;
        }
    }
    errno = 0;
    check(send(sv[0], &ch, 1, MSG_NOSIGNAL) == -1 && errno == EPIPE && pipe_signals == 1,
          "sigpipe: send MSG_NOSIGNAL to a closed peer is EPIPE without the signal");
    errno = 0;
    check(write(sv[0], &ch, 1) == -1 && errno == EPIPE && pipe_signals == 2,
          "sigpipe: write to a closed peer is EPIPE with the signal");
    close(sv[0]);
    signal(SIGPIPE, SIG_DFL);
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "sigpipe") == 0) {
        check_sigpipe();
        out(failures ? "LINUX-SIGPIPE FAIL\n" : "LINUX-SIGPIPE OK\n");
        return failures != 0;
    }
    if (argc > 1 && strcmp(argv[1], "child") == 0) {
        return 5;
    }
    /* The exec strings are one ascending block, argv's then envp's, as on
     * Linux: libuv (Node) takes argv[0] to the end of the last argument as
     * the process title's room and clears it all (npm segfaulted). */
    if (argc > 1 && strcmp(argv[1], "argv-layout") == 0) {
        char *next = argv[0];
        for (int i = 0; i < argc; i++) {
            if (argv[i] != next) {
                return 1;
            }
            next = argv[i] + strlen(argv[i]) + 1;
        }
        return environ[0] && environ[0] != next ? 2 : 0;
    }
    /* `timers-after-exec`: the exec kept ITIMER_REAL and dropped the POSIX
     * timer (the child of check_timers made them, timer 0). */
    /* `exec-threaded-ok`: the image check_exec_threads execs into. */
    if (argc > 1 && strcmp(argv[1], "exec-threaded-ok") == 0) {
        return 0;
    }
    if (argc > 1 && strcmp(argv[1], "timers-after-exec") == 0) {
        struct itimerval cur;
        struct itimerspec got;
        if (getitimer(ITIMER_REAL, &cur) || !cur.it_value.tv_sec) {
            return 5;
        }
        errno = 0;
        return syscall(SYS_timer_gettime, 0, &got) == -1 && errno == EINVAL ? 0 : 6;
    }
    if (argc > 1 && strcmp(argv[1], "extra-signals") == 0) {
        struct sigaction a, b, c;
        return sigaction(SIGPWR, NULL, &a) || sigaction(SIGSTKFLT, NULL, &b) || sigaction(SIGRTMIN + 1, NULL, &c) ||
               a.sa_handler != SIG_DFL || b.sa_handler != SIG_IGN || c.sa_handler != SIG_IGN;
    }
    /* `mtime FILE`: the file's modification time is a real date (after
     * 2001), as a filesystem that keeps times reports it. */
    if (argc > 2 && strcmp(argv[1], "mtime") == 0) {
        struct stat st;
        return stat(argv[2], &st) == 0 && st.st_mtime > 1000000000 ? 0 : 1;
    }
    if (argc > 1 && strcmp(argv[1], "inet6") == 0) {
        return inet6_udp();
    }
    if (argc > 1 && strcmp(argv[1], "tcp") == 0) {
        return tcp_server();
    }
    /* `exec N`: fork and exec this program N times (the `child` mode, exit
     * status 5), for the kernel heap's growth per exec (kernel.sh). */
    if (argc > 2 && strcmp(argv[1], "exec") == 0) {
        for (long i = atol(argv[2]); i > 0; i--) {
            pid_t p = fork();
            if (p == 0) {
                execl(argv[0], argv[0], "child", (char *)0);
                _exit(9);
            }
            int st = 0;
            if (p < 0 || waitpid(p, &st, 0) != p || !WIFEXITED(st) || WEXITSTATUS(st) != 5) {
                out("LINUX-EXEC FAIL\n");
                return 1;
            }
        }
        out("LINUX-EXEC OK\n");
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "unix") == 0) {
        return unix_client(argv[2]);
    }
    /* `enospc FILE`: on a full filesystem (fileio_smoke filled it) a write
     * says ENOSPC, as does a pwrite into the hole a grown file has; apk
     * used to see EIO and stop with "I/O error". */
    if (argc > 2 && strcmp(argv[1], "enospc") == 0) {
        static char mib[1 << 20];
        int fd = open(argv[2], O_RDWR | O_CREAT | O_TRUNC, 0644);
        check(fd >= 0, "open on a full filesystem");
        errno = 0;
        check(write(fd, mib, sizeof mib) == -1 && errno == ENOSPC, "write: ENOSPC");
        errno = 0;
        check(ftruncate(fd, 1 << 20) == 0 && pwrite(fd, mib, 4096, 4096) == -1 && errno == ENOSPC,
              "pwrite into a hole: ENOSPC");
        out(failures ? "LINUX-ENOSPC FAIL\n" : "LINUX-ENOSPC OK\n");
        return failures != 0;
    }
    /* `efbig PATH`: a write or truncate past the size tmpfs allows a file
     * (128 MiB) is EFBIG, as on Linux (the layer said EBADF: npm's
     * TAR_ENTRY_ERROR, issue #725). */
    if (argc > 2 && strcmp(argv[1], "efbig") == 0) {
        const off_t cap = (off_t)128 << 20;
        int fd = open(argv[2], O_RDWR | O_CREAT | O_TRUNC, 0644);
        check(fd >= 0, "open on tmpfs");
        errno = 0;
        check(pwrite(fd, "z", 1, cap) == -1 && errno == EFBIG, "pwrite at the cap: EFBIG");
        errno = 0;
        check(ftruncate(fd, cap + 1) == -1 && errno == EFBIG, "ftruncate past the cap: EFBIG");
        close(fd);
        unlink(argv[2]);
        out(failures ? "LINUX-EFBIG FAIL\n" : "LINUX-EFBIG OK\n");
        return failures != 0;
    }
    /* `enosys`: a syscall no arch has gets ENOSYS (with the layer's trace
     * on, user/tests/kernel.sh, it is also reported on the console). */
    if (argc > 1 && strcmp(argv[1], "enosys") == 0) {
        errno = 0;
        int ok = syscall(4000, 1, 2, 3) == -1 && errno == ENOSYS;
        out(ok ? "LINUX-ENOSYS OK\n" : "LINUX-ENOSYS FAIL\n");
        return !ok;
    }
    /* `cwd`: getcwd names the cwd as the root sees it, also when the root
     * lies under a bind (`linux --root /mnt/x`, /mnt being /tmp/mnt). */
    if (argc > 1 && strcmp(argv[1], "cwd") == 0) {
        char b[256];
        check(getcwd(b, sizeof b) && strcmp(b, "/") == 0, "getcwd at the root");
        mkdir("/d", 0755);
        check(chdir("/d") == 0 && getcwd(b, sizeof b) && strcmp(b, "/d") == 0, "getcwd after chdir");
        int d = open("/d", O_RDONLY | O_DIRECTORY);
        check(chdir("/") == 0 && d >= 0 && fchdir(d) == 0 && getcwd(b, sizeof b) && strcmp(b, "/d") == 0,
              "getcwd after fchdir");
        check(getcwd(b, 2) == NULL && errno == ERANGE, "getcwd: a short buffer is ERANGE");
        close(d);
        rmdir("/d");
        out(failures ? "LINUX-CWD FAIL\n" : "LINUX-CWD OK\n");
        return failures != 0;
    }
    /* `dns NS DEAD`: musl's resolver (Alpine's programs: GLib, python),
     * from a root whose /etc/resolv.conf names a dead address and the
     * system's nameserver NS (kernel.sh says why in that order). It asks
     * both at once from one socket and takes the answer from whichever:
     * the layer must report each datagram's real sender (`hdata`), not the
     * last address sent to, which `dns_sender` checks directly. */
    if (argc > 1 && strcmp(argv[1], "dns") == 0) {
        struct addrinfo hints = { .ai_family = AF_INET, .ai_socktype = SOCK_STREAM }, *res = NULL;
        int r = getaddrinfo("github.com", "80", &hints, &res);
        check(r == 0 && res != NULL, r == 0 ? "getaddrinfo" : gai_strerror(r));
        if (res != NULL) {
            freeaddrinfo(res);
        }
        if (argc > 3) {
            if (r == 0) {
                dns_sender(argv[2], argv[3]);
            } else {
                dns_probe(argv[2], argv[3]);
            }
        }
        out(failures ? "LINUX-DNS FAIL\n" : "LINUX-DNS OK\n");
        return failures != 0;
    }
    if (argc > 1 && strcmp(argv[1], "tty") == 0) {
        check_tty();
        out(failures ? "LINUX-TTY FAIL\n" : "LINUX-TTY OK\n");
        return failures != 0;
    }
    /* `sysinfo`: what the layer answers from the kernel's own files, for a
     * run chrooted into a root (`linux --root`), whose /proc is the
     * launcher's bind: the memory sysinfo reports (JavaScriptCore sizes its
     * heap by it: told 0, it collected on every allocation), the CPUs,
     * uname's host name. */
    if (argc > 1 && strcmp(argv[1], "sysinfo") == 0) {
        struct sysinfo si;
        memset(&si, 0, sizeof si);
        check(sysinfo(&si) == 0 && si.totalram > 0 && si.mem_unit > 0, "sysinfo: total memory");
        check(sysconf(_SC_PHYS_PAGES) > 0, "sysconf: physical pages");
        check(sysconf(_SC_NPROCESSORS_ONLN) >= 1, "sysconf: online CPUs");
        /* /proc/meminfo in Linux's form (the layer's view of the kernel's
         * file, issue #653): "MemTotal:  N kB" is sysinfo's total, no
         * more is available than there is, and there is no swap. */
        {
            char text[2048] = { 0 };
            unsigned long total = 0, avail = 0, swap = 1;
            FILE *f = fopen("/proc/meminfo", "r");
            size_t got = f != NULL ? fread(text, 1, sizeof text - 1, f) : 0;
            if (f != NULL)
                fclose(f);
            /* strtoul, not sscanf: musl's scanf brings in long double
             * arithmetic the static link has no builtins for. */
            const char *t = strstr(text, "MemTotal:"), *a = strstr(text, "\nMemAvailable:");
            const char *s = strstr(text, "\nSwapTotal:");
            char *end = NULL;
            int ok = got > 0 && t == text && a != NULL && s != NULL;
            if (ok) {
                total = strtoul(t + strlen("MemTotal:"), &end, 10);
                ok = strncmp(end, " kB\n", 4) == 0;
                avail = strtoul(a + strlen("\nMemAvailable:"), NULL, 10);
                swap = strtoul(s + strlen("\nSwapTotal:"), NULL, 10);
            }
            check(ok && total == si.totalram * si.mem_unit / 1024 && avail > 0 && avail <= total && swap == 0,
                  "/proc/meminfo: Linux's lines, sysinfo's total");
            if (!ok)
                out(text);
        }
        struct utsname un;
        check(uname(&un) == 0 && un.nodename[0] != 0, "uname: a host name");
        out(failures ? "LINUX-SYSINFO FAIL\n" : "LINUX-SYSINFO OK\n");
        return failures != 0;
    }
    /* `evfd`: the event fds alone, for a run chrooted into a bare root
     * (`linux --root`), where /dev is a bind of the system's. */
    if (argc > 1 && strcmp(argv[1], "vdso") == 0) {
        check_vdso();
        out(failures ? "LINUX-VDSO FAIL\n" : "LINUX-VDSO OK\n");
        return failures != 0;
    }
    if (argc > 1 && strcmp(argv[1], "evfd") == 0) {
        check_evfd();
        check_epoll();
        check_signalfd();
        out(failures ? "LINUX-EVFD FAIL\n" : "LINUX-EVFD OK\n");
        return failures != 0;
    }

    struct utsname u;
    check(uname(&u) == 0 && strcmp(u.sysname, "Linux") == 0, "uname");

    /* /proc/self/statm, Linux's memory line: seven numbers, the resident
     * one above zero (JavaScriptCore reads its footprint from it on every
     * collection: unreadable, Bun's heap was over its memory limit by
     * garbage and collected on every allocation). */
    {
        char statm[256] = { 0 };
        int sfd = open("/proc/self/statm", O_RDONLY);
        ssize_t got = sfd >= 0 ? read(sfd, statm, sizeof statm - 1) : -1;
        if (sfd >= 0)
            close(sfd);
        unsigned long v[7] = { 0 };
        char *p = statm, *end = statm;
        int fields = 0;
        while (fields < 7 && got > 0) {
            v[fields] = strtoul(p, &end, 10);
            if (end == p)
                break;
            fields++;
            p = end;
        }
        check(got > 0 && fields == 7 && *end == '\n' && v[1] > 0 && v[1] <= v[0], "/proc/self/statm: seven numbers, resident pages");
    }

    /* The host name is the kernel's: sethostname sets what uname reports. */
    char host[65];
    strcpy(host, u.nodename);
    check(sethostname("lxhost", 6) == 0 && uname(&u) == 0 && strcmp(u.nodename, "lxhost") == 0
              && sethostname(host, strlen(host)) == 0,
          "sethostname");

    /* reboot(2): an init's Ctrl-Alt-Del setting is accepted (and does
     * nothing), an unknown command refused; nothing here takes the
     * system down. */
    check(reboot(RB_DISABLE_CAD) == 0 && reboot(0x12345678) == -1 && errno == EINVAL, "reboot");

    char cwd[256];
    check(getcwd(cwd, sizeof cwd) != NULL && cwd[0] == '/', "getcwd");

    /* stdio file write, raw read back, fstat. */
    const char *path = "/tmp/linux-smoke.txt";
    FILE *f = fopen(path, "w");
    check(f != NULL && fputs("hello linux\n", f) >= 0 && fclose(f) == 0, "fopen/fputs");
    char buf[64] = {0};
    int fd = open(path, O_RDONLY);
    struct stat st;
    check(fd >= 0 && read(fd, buf, sizeof buf) == 12 && strcmp(buf, "hello linux\n") == 0,
          "open/read");
    check(fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_size == 12, "fstat");

    /* File times: a new tmpfs file's are real dates; utimensat sets both,
     * futimens one of them (UTIME_OMIT keeps the other). */
    check(st.st_mtime > 1000000000 && st.st_atime > 1000000000, "tmpfs times");
    struct timespec ts[2] = {{1000, 0}, {2000, 0}};
    check(utimensat(AT_FDCWD, path, ts, 0) == 0 && stat(path, &st) == 0 && st.st_atime == 1000
              && st.st_mtime == 2000,
          "utimensat");
    ts[0].tv_nsec = UTIME_OMIT;
    ts[1].tv_sec = 3000;
    check(fd >= 0 && futimens(fd, ts) == 0 && stat(path, &st) == 0 && st.st_atime == 1000
              && st.st_mtime == 3000,
          "futimens");

    /* statvfs and fstatvfs (musl calls statfs and fstatfs): /tmp's
     * filesystem has blocks, some free, and the fd's is the same one. */
    struct statvfs sv, fsv;
    check(statvfs("/tmp", &sv) == 0 && sv.f_frsize > 0 && sv.f_blocks > 0 && sv.f_bfree > 0
              && sv.f_bfree <= sv.f_blocks && sv.f_bavail <= sv.f_bfree,
          "statvfs");
    check(fd >= 0 && fstatvfs(fd, &fsv) == 0 && fsv.f_blocks == sv.f_blocks && fsv.f_frsize == sv.f_frsize,
          "fstatvfs");
    close(fd);

    /* readdir. */
    int found = 0;
    DIR *d = opendir("/tmp");
    if (d) {
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            if (strcmp(e->d_name, "linux-smoke.txt") == 0) {
                found = 1;
            }
        }
        closedir(d);
    }
    check(found, "opendir/readdir");

    /* A directory of more names than one listing buffer held, emptied
     * while it is read (what rm -rf does): every entry is seen once and
     * the directory is left empty; rmdir of it with an entry left is
     * ENOTEMPTY (issue #584). */
    const char *bigdir = "/tmp/linux-smoke.big";
    char name[128];
    int made = 0, seen = 0;
    mkdir(bigdir, 0755);
    for (int i = 0; i < 300; i++) {
        /* No printf family here: on aarch64 and riscv64 it needs the
         * 128-bit float builtins this static program is not linked with. */
        strcpy(name, bigdir);
        strcat(name, "/an-entry-whose-name-is-long-000");
        size_t at = strlen(name);
        name[at - 3] = (char)('0' + i / 100);
        name[at - 2] = (char)('0' + i / 10 % 10);
        name[at - 1] = (char)('0' + i % 10);
        int f = open(name, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (f >= 0) {
            made++;
            close(f);
        }
    }
    check(made == 300, "300 files in a directory");
    check(rmdir(bigdir) < 0 && errno == ENOTEMPTY, "rmdir of a directory with entries: ENOTEMPTY");
    d = opendir(bigdir);
    if (d) {
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            if (e->d_name[0] == '.') {
                continue;
            }
            strcpy(name, bigdir);
            strcat(name, "/");
            strncat(name, e->d_name, sizeof name - strlen(name) - 1);
            if (unlink(name) == 0) {
                seen++;
            }
        }
        closedir(d);
    }
    check(seen == 300, "readdir while unlinking sees every entry once");
    check(rmdir(bigdir) == 0, "rmdir of the emptied directory");

    /* Large malloc: musl serves it with mmap (the native mmap window is
     * 1 MiB in total). */
    size_t sz = 256 << 10;
    char *big = malloc(sz);
    if (big) {
        memset(big, 0x5a, sz);
    }
    check(big != NULL && big[sz - 1] == 0x5a, "malloc 256K (mmap)");
    free(big);

    /* pipe + fork + exit status. */
    int p[2];
    int status = 0;
    if (pipe(p) == 0) {
        pid_t c = fork();
        if (c == 0) {
            close(p[0]);
            write(p[1], "ping", 4);
            _exit(7);
        }
        close(p[1]);
        char pb[8] = {0};
        int n = read(p[0], pb, sizeof pb);
        close(p[0]);
        check(c > 0 && n == 4 && memcmp(pb, "ping", 4) == 0, "pipe+fork");
        check(waitpid(c, &status, 0) == c && WIFEXITED(status) && WEXITSTATUS(status) == 7,
              "waitpid exit status");
    } else {
        check(0, "pipe");
    }

    /* fork + execve (this binary again, Linux personality kept). */
    pid_t c = fork();
    if (c == 0) {
        char *args[] = {argv[0], "child", NULL};
        execv("/proc/self/exe", args);
        execvp(argv[0], args);
        _exit(99);
    }
    check(waitpid(c, &status, 0) == c && WIFEXITED(status) && WEXITSTATUS(status) == 5,
          "fork+execve");

    /* Signal numbers are Linux ones: SIGUSR1 is 10 here, 30 natively. */
    c = fork();
    if (c == 0) {
        for (;;) {
            usleep(10000);
        }
    }
    usleep(20000);
    /* waitid: WNOHANG on a live child reports nobody; WNOWAIT reports the
     * death and leaves the child to waitpid. */
    siginfo_t si;
    memset(&si, 0xff, sizeof si);
    check(waitid(P_PID, c, &si, WEXITED | WNOHANG) == 0 && si.si_pid == 0, "waitid WNOHANG");
    check(kill(c, SIGUSR1) == 0, "kill");
    check(waitid(P_PID, c, &si, WEXITED | WNOWAIT) == 0 && si.si_signo == SIGCHLD &&
              si.si_code == CLD_KILLED && si.si_pid == c && si.si_status == SIGUSR1,
          "waitid WNOWAIT");
    check(waitpid(c, &status, 0) == c && WIFSIGNALED(status) && WTERMSIG(status) == SIGUSR1,
          "WTERMSIG(SIGUSR1)");

    /* Handlers: SA_SIGINFO handler run by raise(). */
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = on_siginfo;
    sa.sa_flags = SA_SIGINFO;
    sigaction(SIGUSR1, &sa, NULL);
    got_sig = got_info_sig = got_uc = 0;
    raise(SIGUSR1);
    check(got_sig == SIGUSR1 && got_info_sig == SIGUSR1 && got_uc, "SA_SIGINFO handler");
    struct sigaction old;
    check(sigaction(SIGUSR1, NULL, &old) == 0 && old.sa_sigaction == on_siginfo &&
              (old.sa_flags & SA_SIGINFO),
          "sigaction reports the handler");

    /* Blocked: stays pending, runs on unblock. */
    sigset_t set, pend;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    handle(SIGUSR2, 0);
    got_sig = 0;
    sigprocmask(SIG_BLOCK, &set, NULL);
    raise(SIGUSR2);
    sigpending(&pend);
    check(got_sig == 0 && sigismember(&pend, SIGUSR2), "blocked signal pending");
    sigprocmask(SIG_UNBLOCK, &set, NULL);
    check(got_sig == SIGUSR2, "handler runs on unblock");

    /* sigwait takes a blocked signal instead of running the handler. */
    got_sig = 0;
    sigprocmask(SIG_BLOCK, &set, NULL);
    raise(SIGUSR2);
    int taken = 0;
    check(sigwait(&set, &taken) == 0 && taken == SIGUSR2 && got_sig == 0, "sigwait");
    sigprocmask(SIG_UNBLOCK, &set, NULL);

    check_interrupted_read(0);
    check_interrupted_read(1);
    check_faults();
    check_threads();

    check(unlink(path) == 0 && stat(path, &st) == -1 && errno == ENOENT, "unlink/ENOENT");

    /* Shared memory: a POSIX segment, a memfd and an anonymous MAP_SHARED
     * mapping, each shared with a forked child (docs/linux-compat.md). */
    check_shared_memory();

    /* The terminal: the boot test runs this with stdout in a file and stdin
     * on the console. musl's tty calls are the Linux ioctls, which the layer
     * serves from the terminal's ctl file (docs/tty.md). */
    struct termios t;
    struct winsize ws;
    char link[64];
    ssize_t ln = readlink("/proc/self/fd/0", link, sizeof link - 1);
    link[ln > 0 ? ln : 0] = '\0';
    check(isatty(0) == 1 && isatty(1) == 0, "isatty");
    check(tcgetattr(0, &t) == 0 && (t.c_lflag & ICANON) && t.c_cc[VINTR] == 3, "tcgetattr");
    check(ioctl(0, TIOCGWINSZ, &ws) == 0 && ws.ws_row > 0 && ws.ws_col > 0, "TIOCGWINSZ");
    check(ln > 5 && strcmp(link + ln - 5, "/data") == 0, "fd link names the terminal");
    check(readlink("/no/such/link", link, sizeof link) == -1 && errno == ENOENT, "readlink of nothing: ENOENT");
    check(tcgetattr(1, &t) == -1 && errno == ENOTTY, "tcgetattr on a file: ENOTTY");

    check_toolchain_calls(argv[0]);
    check_fork_vs_fds();
    check_misc_calls();
    check_path_max();
    check_pdeathsig();
    check_clocks();

    if (failures) {
        out("LINUX-SMOKE FAIL\n");
        return 1;
    }
    out("LINUX-SMOKE OK\n");
    return 0;
}
