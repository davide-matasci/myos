/* The libc functions libgloss gained for the ports' shims to go
 * (toolchain/newlib/libgloss/myos/posix_extra.c, netdb.c): getrandom from
 * /dev/urandom, vfork, daemon, the service lookups that find nothing, the
 * resolver (localhost, a missing name failing in bounded time), and the
 * termios and netinet constants the headers now carry; the long double
 * conversions;
 * the interval timer and alarm (SIGALRM on time, a blocking read cut short,
 * the default action); the clocks (CLOCK_MONOTONIC and CLOCK_BOOTTIME
 * since boot, not moved by setting the wall clock, clock_getres, an unknown
 * clock refused); on mlibc, getauxval over the kernel's auxiliary vector
 * (the page size, the entry, AT_SECURE 0), getrlimit and the main thread's
 * stack from pthread_attr_get_np; a 64 MiB malloc, which newlib takes from
 * the brk heap (256 MiB: an X server's screen-sized pixmaps); on mlibc,
 * readdir's d_type and d_ino, a symbolic link's own and not its target's;
 * the set-id calls, which take the ids the process has and refuse any
 * other with EPERM (alone with the argument `setid`: the security tests
 * run it as another user, and `setid-ns UID` in a namespace that hides or
 * replaces /proc/self/ctx).
 * Prints one `[ OK ] libc` or a `[ FAIL ] libc ...` line; the boot test
 * reads the exit status. */
#define _GNU_SOURCE /* CLOCK_BOOTTIME */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <float.h>
#include <grp.h>
#include <math.h>
#include <netdb.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

static int fail(const char *what) {
    printf("[ FAIL ] libc %s (errno %d)\n", what, errno);
    return 1;
}

static int check_getrandom(void) {
    unsigned char a[32], b[32];
    memset(a, 0, sizeof a);
    memset(b, 0, sizeof b);
    if (getrandom(a, sizeof a, 0) != (ssize_t)sizeof a) {
        return fail("getrandom");
    }
    if (getrandom(b, sizeof b, GRND_NONBLOCK) != (ssize_t)sizeof b) {
        return fail("getrandom GRND_NONBLOCK");
    }
    int zero = 1;
    for (size_t i = 0; i < sizeof a; i++) {
        if (a[i] != 0) {
            zero = 0;
        }
    }
    if (zero || memcmp(a, b, sizeof a) == 0) {
        return fail("getrandom bytes");
    }
    errno = 0;
    if (getrandom(a, sizeof a, 0x80) != -1 || errno != EINVAL) {
        return fail("getrandom bad flags");
    }
    return 0;
}

static int check_vfork(void) {
    pid_t pid = vfork();
    if (pid < 0) {
        return fail("vfork");
    }
    if (pid == 0) {
        _exit(7);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 7) {
        return fail("vfork child");
    }
    return 0;
}

/* A child daemonizes with its descriptors kept, then writes its pid and
 * session id to a file: a different pid from the child we forked (daemon
 * forked once more), leading a session of its own. */
static int check_daemon(void) {
    const char *path = "/tmp/libc-smoke-daemon";
    unlink(path);
    pid_t pid = fork();
    if (pid < 0) {
        return fail("fork");
    }
    if (pid == 0) {
        if (daemon(1, 1) != 0) {
            _exit(1);
        }
        /* Written under another name and renamed: the parent polls for
         * the file and must not read it half-written. */
        FILE *f = fopen("/tmp/libc-smoke-daemon.tmp", "w");
        if (f == NULL) {
            _exit(2);
        }
        fprintf(f, "%d %d\n", (int)getpid(), (int)getsid(0));
        fclose(f);
        if (rename("/tmp/libc-smoke-daemon.tmp", path) != 0) {
            _exit(3);
        }
        _exit(0);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return fail("daemon parent exit");
    }
    FILE *f = NULL;
    for (int i = 0; i < 300 && f == NULL; i++) {
        f = fopen(path, "r");
        if (f == NULL) {
            struct timespec ts = { 0, 10 * 1000 * 1000 };
            nanosleep(&ts, NULL);
        }
    }
    if (f == NULL) {
        return fail("daemon never wrote");
    }
    int dpid = 0, dsid = 0;
    int n = fscanf(f, "%d %d", &dpid, &dsid);
    fclose(f);
    unlink(path);
    if (n != 2 || dpid == (int)pid || dpid <= 0 || dsid != dpid) {
        printf("[ FAIL ] libc daemon: pid %d sid %d (forked %d)\n", dpid, dsid, (int)pid);
        return 1;
    }
    return 0;
}

static int check_netdb(void) {
    if (getservbyname("http", "tcp") != NULL || getservbyport(htons(80), "tcp") != NULL) {
        return fail("getservbyname found a service");
    }
    if (hstrerror(HOST_NOT_FOUND) == NULL || strlen(hstrerror(NO_DATA)) == 0) {
        return fail("hstrerror");
    }
    h_errno = TRY_AGAIN;
    if (h_errno != TRY_AGAIN) {
        return fail("h_errno");
    }
    struct in6_addr lo = IN6ADDR_LOOPBACK_INIT;
    struct in6_addr any = IN6ADDR_ANY_INIT;
    if (!IN6_IS_ADDR_LOOPBACK(&lo) || IN6_IS_ADDR_LOOPBACK(&any) || !IN6_IS_ADDR_UNSPECIFIED(&any)
        || IN6_IS_ADDR_V4MAPPED(&lo)) {
        return fail("IN6_IS_ADDR");
    }
    char host[NI_MAXHOST];
    (void)host;
    if (IPPORT_RESERVED != 1024) {
        return fail("IPPORT_RESERVED");
    }
    /* localhost resolves without a lookup; a name no server knows fails,
     * and in bounded time: the resolver used to read its socket 400000
     * times over instead of waiting for the answer (an X client falling
     * back to localhost:6000 spun for minutes on it). */
    struct addrinfo hints;
    struct addrinfo *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    if (getaddrinfo("localhost", NULL, &hints, &res) != 0 || res == NULL
        || ((struct sockaddr_in *)res->ai_addr)->sin_addr.s_addr != htonl(INADDR_LOOPBACK)) {
        return fail("getaddrinfo localhost");
    }
    freeaddrinfo(res);
    struct timeval t0, t1;
    gettimeofday(&t0, NULL);
    int rc = getaddrinfo("nonexistent.invalid", NULL, &hints, &res);
    gettimeofday(&t1, NULL);
    long ms = (t1.tv_sec - t0.tv_sec) * 1000L + (t1.tv_usec - t0.tv_usec) / 1000L;
    if (rc == 0) {
        freeaddrinfo(res);
        return fail("nonexistent.invalid resolved");
    }
    if (ms > 10000) {
        printf("[ FAIL ] libc getaddrinfo of a missing name took %ld ms\n", ms);
        return 1;
    }
    return 0;
}

static int check_termios(void) {
    /* The constants exist and fit the fields; the kernel ignores them. */
    struct termios t;
    memset(&t, 0, sizeof t);
    t.c_iflag |= IXANY;
    t.c_cflag |= PARENB | PARODD | CS7;
    t.c_cc[VSTART] = 021;
    t.c_cc[VSTOP] = 023;
    t.c_cc[VEOL] = 0;
    return (t.c_cflag & CSIZE) == CS7 && VSTART < NCCS && VEOL < NCCS ? 0 : fail("termios");
}

/* Floating point: arithmetic, compares, the integer conversions, and
 * printf and strtod through them (with the long-double conversions of
 * ports/sbase/trunctfdf2.c on aarch64 and riscv64). riscv64 was
 * soft-float once, and hand-written helpers made 80 + 100 give 116 and
 * a == a false. volatile keeps the compiler from folding the arithmetic
 * at build time. */
static int check_double(void) {
    volatile double a = 80.0, b = 100.0, c = 1000.0, nan = 0.0;
    volatile float f = 1.5f;
    char buf[64];
    nan = nan / nan;
    if (a + b != 180.0 || a * c != 80000.0 || (a + b) / 8 != 22.5 || b - c != -900.0) {
        return fail("double arithmetic");
    }
    if (!(a == a) || a == b || !(a < b) || !(b >= a) || a > b || !(a <= a) || !(a != b)) {
        return fail("double compares");
    }
    if (nan == nan || nan < a || nan > a || !(nan != nan)) {
        return fail("nan compares");
    }
    if ((int)(a * c) != 80000 || (long long)-(a + b) != -180 || (unsigned)(b / 8) != 12
        || (double)(int)-7 != -7.0 || (double)4000000000ULL != 4e9) {
        return fail("double conversions");
    }
    if (f * 2 != 3.0f || !(f < 2.0f) || (double)f != 1.5) {
        return fail("float arithmetic");
    }
    snprintf(buf, sizeof buf, "%.1f %g %.3f", (double)(a + b), (double)(a * c), (double)(a + b) / 8);
    if (strcmp(buf, "180.0 80000 22.500") != 0) {
        printf("printf: %s\n", buf);
        return fail("double printf");
    }
    if (strtod("2.5e2", NULL) != 250.0 || atof("0.125") * 8 != 1.0) {
        return fail("strtod");
    }
    /* scanf's: a lone 0 is a number (mlibc took its leading 0 for a
     * prefix and converted nothing: toolchain/mlibc/patch.sh). */
    {
        double zero = 1, half = 0, big = 0;
        if (sscanf("0", "%lg", &zero) != 1 || zero != 0 || sscanf("0.5 7", "%lg", &half) != 1 || half != 0.5
            || sscanf("-2.5e2", "%lg", &big) != 1 || big != -250.0) {
            printf("sscanf: %g %g %g\n", zero, half, big);
            return fail("scanf of a double");
        }
    }
    return 0;
}

/* The long double conversions (binary128 on aarch64 and riscv64, the
 * helpers of ports/sbase/trunctfdf2.c; x87 on x86_64): to and from double
 * and float, exact both ways for what fits, rounding to nearest-even, the
 * denormals, inf and NaN, and printf and strtold through them. The helpers
 * once called themselves (issue #374). Doubles compare the results, so no
 * long double compare helper is needed. */
static int check_long_double(void) {
    volatile double d[] = { 1.5, -0.1, DBL_MIN, DBL_TRUE_MIN, -DBL_MAX, 1e300, INFINITY };
    volatile float f[] = { 1.5f, -0.1f, FLT_MIN, FLT_TRUE_MIN, FLT_MAX };
    volatile long double above_half = 0x1.000000000000081p0L, tie_even = 0x1.00000000000008p0L,
                         tie_odd = 0x1.00000000000018p0L, denorm_tie = 0x1.8p-1074L,
                         big = 0x1p200L, nanl_ = NAN;
    volatile double nan_d;
    char buf[64];
    unsigned i;
    for (i = 0; i < sizeof d / sizeof d[0]; i++) {
        volatile long double l = d[i];
        if ((double)l != d[i]) {
            return fail("long double <-> double");
        }
    }
    for (i = 0; i < sizeof f / sizeof f[0]; i++) {
        volatile long double l = f[i];
        if ((float)l != f[i] || (double)l != (double)f[i]) {
            return fail("long double <-> float");
        }
    }
    if ((double)above_half != 0x1.0000000000001p0 || (double)tie_even != 1.0
        || (double)tie_odd != 0x1.0000000000002p0 || (double)denorm_tie != 0x1p-1073) {
        return fail("long double to double rounding");
    }
    if ((float)big != INFINITY || (float)(long double)d[3] != 0.0f) {
        return fail("long double to float range");
    }
    nan_d = (double)nanl_;
    if (nan_d == nan_d || (float)nanl_ == (float)nanl_) {
        return fail("long double NaN");
    }
    snprintf(buf, sizeof buf, "%.3Lf %Lg", (long double)d[0], (long double)f[0]);
    if (strcmp(buf, "1.500 1.5") != 0) {
        printf("printf: %s\n", buf);
        return fail("long double printf");
    }
    if ((double)strtold("2.5e2", NULL) != 250.0 || (double)strtold("-0.1", NULL) != -0.1) {
        printf("strtold: %a %a\n", (double)strtold("2.5e2", NULL), (double)strtold("-0.1", NULL));
        return fail("strtold");
    }
    return 0;
}

static volatile sig_atomic_t alarms;

static void on_alarm(int sig) {
    (void)sig;
    alarms++;
}

static int check_timers(void) {
    struct itimerval it = {{0, 50000}, {0, 50000}}, left;
    struct sigaction sa;
    int fds[2], st, i, n;
    char c;
    pid_t pid;

    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_alarm;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGALRM, &sa, NULL) != 0) {
        return fail("sigaction SIGALRM");
    }
    /* Every 50 ms: three within a couple of seconds whatever the load. */
    if (setitimer(ITIMER_REAL, &it, NULL) != 0) {
        return fail("setitimer");
    }
    for (i = 0; i < 200 && alarms < 3; i++) {
        usleep(10000);
    }
    if (alarms < 3) {
        return fail("SIGALRM every 50 ms");
    }
    if (getitimer(ITIMER_REAL, &left) != 0 || left.it_interval.tv_sec != 0 || left.it_interval.tv_usec != 50000
        || left.it_value.tv_sec != 0 || left.it_value.tv_usec > 50000) {
        return fail("getitimer");
    }
    memset(&it, 0, sizeof it);
    if (setitimer(ITIMER_REAL, &it, NULL) != 0) {
        return fail("setitimer to disarm");
    }
    n = alarms;
    usleep(200000);
    if (alarms != n) {
        return fail("a disarmed timer fired");
    }
    /* alarm: the seconds left of the one before, rounded up. */
    if (alarm(5) != 0 || alarm(1) != 5) {
        return fail("alarm's seconds left");
    }
    if (pipe(fds) != 0) {
        return fail("pipe");
    }
    errno = 0;
    if (read(fds[0], &c, 1) != -1 || errno != EINTR || alarms != n + 1) {
        return fail("SIGALRM ends a blocking read");
    }
    close(fds[0]);
    close(fds[1]);
    /* Uncaught, SIGALRM ends the process. */
    pid = fork();
    if (pid == 0) {
        signal(SIGALRM, SIG_DFL);
        alarm(1);
        for (i = 0; i < 50; i++) {
            usleep(100000);
        }
        _exit(0);
    }
    if (pid < 0 || waitpid(pid, &st, 0) != pid || !WIFSIGNALED(st) || WTERMSIG(st) != SIGALRM) {
        return fail("SIGALRM's default action");
    }
    return 0;
}

static long long ns_of(const struct timespec *ts) {
    return (long long)ts->tv_sec * 1000000000LL + ts->tv_nsec;
}

static int check_clocks(void) {
    struct timespec wall, mono0, mono1, boot, res, back;

    if (clock_gettime(CLOCK_REALTIME, &wall) != 0 || clock_gettime(CLOCK_MONOTONIC, &mono0) != 0) {
        return fail("clock_gettime");
    }
    /* Since boot, not since 1970: the wall clock is years ahead, when it
     * is set (a board without a real-time clock, the Raspberry Pi 3's,
     * starts at 1970 too). */
    if (mono0.tv_nsec < 0 || mono0.tv_nsec >= 1000000000L
            || (wall.tv_sec > 946684800 && mono0.tv_sec >= wall.tv_sec / 2)) {
        return fail("CLOCK_MONOTONIC counts from boot");
    }
    /* The wall clock a day back (ahead on a clock still at 1970, before
     * which it cannot go): the monotonic clock goes on regardless. */
    back = wall;
    back.tv_sec += wall.tv_sec > 2 * 86400 ? -86400 : 86400;
    if (clock_settime(CLOCK_REALTIME, &back) != 0) {
        return fail("clock_settime");
    }
    usleep(20000);
    if (clock_gettime(CLOCK_MONOTONIC, &mono1) != 0 || clock_gettime(CLOCK_BOOTTIME, &boot) != 0) {
        return fail("clock_gettime after clock_settime");
    }
    /* Put the wall clock back, plus the time spent here. */
    wall.tv_sec += mono1.tv_sec - mono0.tv_sec;
    wall.tv_nsec += mono1.tv_nsec - mono0.tv_nsec;
    if (wall.tv_nsec < 0) {
        wall.tv_sec--;
        wall.tv_nsec += 1000000000L;
    } else if (wall.tv_nsec >= 1000000000L) {
        wall.tv_sec++;
        wall.tv_nsec -= 1000000000L;
    }
    if (clock_settime(CLOCK_REALTIME, &wall) != 0) {
        return fail("clock_settime back");
    }
    if (ns_of(&mono1) - ns_of(&mono0) < 20000000LL || ns_of(&mono1) - ns_of(&mono0) > 60000000000LL) {
        return fail("CLOCK_MONOTONIC moved with the wall clock");
    }
    if (ns_of(&boot) < ns_of(&mono1) || ns_of(&boot) - ns_of(&mono1) > 60000000000LL) {
        return fail("CLOCK_BOOTTIME is not CLOCK_MONOTONIC's time");
    }
    if (clock_getres(CLOCK_MONOTONIC, &res) != 0 || res.tv_sec != 0 || res.tv_nsec != 1
        || clock_getres(CLOCK_REALTIME, &res) != 0 || res.tv_sec != 0 || res.tv_nsec != 1000) {
        return fail("clock_getres");
    }
    errno = 0;
    if (clock_gettime((clockid_t)1234, &res) != -1 || errno != EINVAL) {
        return fail("an unknown clock");
    }
    errno = 0;
    if (clock_settime(CLOCK_MONOTONIC, &mono1) != -1 || errno != EINVAL) {
        return fail("CLOCK_MONOTONIC set");
    }
    return 0;
}

#if __has_include(<sys/auxv.h>)
#include <sys/auxv.h>
extern void _start(void);

/* The auxiliary vector every image starts with (newlib has no getauxval). */
static int check_auxv(void) {
    errno = 0;
    if (getauxval(AT_SECURE) != 0 || errno != 0) {
        return fail("getauxval(AT_SECURE)");
    }
    if (getauxval(AT_PAGESZ) != 4096 || getauxval(AT_PHDR) == 0 || getauxval(AT_PHNUM) == 0
        || getauxval(AT_ENTRY) != (unsigned long)&_start) {
        return fail("getauxval: the page size, program headers or entry");
    }
    return 0;
}
#else
static int check_auxv(void) {
    return 0;
}
#endif

#ifdef __MLIBC_POSIX_OPTION
#include <pthread.h>
#include <pthread_np.h>
#include <sched.h>
#include <sys/resource.h>

/* The limits and the main thread's stack, from /proc/self/limits and
 * /proc/self/stack (newlib has neither getrlimit nor pthread_attr_get_np):
 * the stack holds this frame and is as large as RLIMIT_STACK says, the fd
 * table has a limit, the CPU time none. */
static int check_limits(void) {
    struct rlimit stack, files, cpu;
    if (getrlimit(RLIMIT_STACK, &stack) != 0 || getrlimit(RLIMIT_NOFILE, &files) != 0
        || getrlimit(RLIMIT_CPU, &cpu) != 0) {
        return fail("getrlimit");
    }
    if (stack.rlim_cur == RLIM_INFINITY || stack.rlim_cur != stack.rlim_max
        || files.rlim_cur == RLIM_INFINITY || cpu.rlim_cur != RLIM_INFINITY) {
        return fail("getrlimit: the stack, fds or CPU time");
    }
    pthread_attr_t attr;
    void *lo;
    size_t size;
    char here;
    pthread_attr_init(&attr);
    if (pthread_attr_get_np(pthread_self(), &attr) != 0 || pthread_attr_getstack(&attr, &lo, &size) != 0) {
        return fail("pthread_attr_get_np");
    }
    pthread_attr_destroy(&attr);
    if (&here < (char *)lo || &here >= (char *)lo + size || size != stack.rlim_cur) {
        printf("[ FAIL ] libc main stack %p+%zu, a local at %p, RLIMIT_STACK %llu\n", lo, size,
               (void *)&here, (unsigned long long)stack.rlim_cur);
        return 1;
    }
    return 0;
}

/* What mlibc had no answer for and WebKit asks on every thread (issue
 * #654): the one scheduling policy there is (SCHED_OTHER at priority 0;
 * another is refused), the ids of getresuid and getresgid, and setrlimit
 * taking a limit at or under the hard one and refusing a higher one. */
static int check_sysdeps(void) {
    struct sched_param prio = {.sched_priority = 0}, got = {.sched_priority = 7};
    int policy = -1;
    if (sched_getscheduler(0) != SCHED_OTHER || sched_setscheduler(0, SCHED_OTHER, &prio) != 0
        || sched_getparam(0, &got) != 0 || got.sched_priority != 0 || sched_setparam(0, &prio) != 0
        || sched_get_priority_min(SCHED_OTHER) != 0 || sched_get_priority_max(SCHED_OTHER) != 0) {
        return fail("the scheduler calls with SCHED_OTHER");
    }
    if (pthread_setschedparam(pthread_self(), SCHED_OTHER, &prio) != 0
        || pthread_getschedparam(pthread_self(), &policy, &got) != 0 || policy != SCHED_OTHER) {
        return fail("pthread_setschedparam, pthread_getschedparam");
    }
    errno = 0;
    if (sched_setscheduler(0, SCHED_FIFO, &prio) != -1 || errno != EINVAL
        || pthread_setschedparam(pthread_self(), SCHED_RR, &prio) != EINVAL) {
        return fail("a policy other than SCHED_OTHER is not refused with EINVAL");
    }
    uid_t r = 99, e = 99, s = 99;
    gid_t rg = 99, eg = 99, sg = 99;
    if (getresuid(&r, &e, &s) != 0 || r != getuid() || e != geteuid() || s != getuid()
        || getresgid(&rg, &eg, &sg) != 0 || rg != getgid() || eg != getegid() || sg != getgid()) {
        return fail("getresuid, getresgid");
    }
    struct rlimit files, more;
    if (getrlimit(RLIMIT_NOFILE, &files) != 0 || setrlimit(RLIMIT_NOFILE, &files) != 0) {
        return fail("setrlimit of the limit there is");
    }
    more = files;
    more.rlim_cur = more.rlim_max = files.rlim_max + 1;
    errno = 0;
    if (setrlimit(RLIMIT_NOFILE, &more) != -1 || errno != EPERM) {
        return fail("setrlimit above the hard limit is not EPERM");
    }
    /* The CPUs, the kernel's count (/proc/cpuinfo's first line): what a
     * linker or a build tool sizes its thread pool by. */
    long cpus = sysconf(_SC_NPROCESSORS_ONLN), counted = 0;
    FILE *f = fopen("/proc/cpuinfo", "r");
    if (f == NULL || fscanf(f, "processor_count: %ld", &counted) != 1) {
        return fail("no processor_count in /proc/cpuinfo");
    }
    fclose(f);
    if (cpus < 1 || cpus != counted || sysconf(_SC_NPROCESSORS_CONF) != cpus) {
        printf("[ FAIL ] libc sysconf: %ld CPUs online, /proc/cpuinfo has %ld\n", cpus, counted);
        return 1;
    }
    return 0;
}
#else
static int check_limits(void) {
    return 0;
}

static int check_sysdeps(void) {
    return 0;
}
#endif

/* sysconf's page counts, from the kernel's /proc/meminfo (issue #653: a
 * program asks the libc, not a file in Linux's format): the machine has
 * more than the 4 MiB mlibc's fallback said, and no more available than
 * it has. */
static int check_memory(void) {
    long total = sysconf(_SC_PHYS_PAGES), available = sysconf(_SC_AVPHYS_PAGES);
    if (total <= 16384 || available <= 0 || available > total) {
        printf("[ FAIL ] libc sysconf: %ld pages, %ld available\n", total, available);
        return 1;
    }
    return 0;
}

/* 64 MiB, more than the 16 MiB brk heap there used to be: written whole,
 * read back, freed. */
static int check_big_malloc(void) {
    size_t n = 64u << 20;
    unsigned char *p = malloc(n);
    if (p == NULL) {
        return fail("malloc 64 MiB");
    }
    for (size_t i = 0; i < n; i += 4096) {
        p[i] = (unsigned char)(i >> 12);
    }
    for (size_t i = 0; i < n; i += 4096) {
        if (p[i] != (unsigned char)(i >> 12)) {
            free(p);
            return fail("malloc 64 MiB contents");
        }
    }
    free(p);
    return 0;
}

/* readdir says what an entry is, not what a link points to: a link to a
 * directory is DT_LNK with the link's own inode (a walk that trusted
 * DT_DIR would follow it out of the tree), and so is one to nothing. */
static int check_readdir(void) {
    const char *dir = "/tmp/libc-smoke-dir";
    char path[64];
    struct stat st;
    int links = 0, files = 0, bad = 0;
    mkdir(dir, 0755);
    snprintf(path, sizeof path, "%s/file", dir);
    close(open(path, O_WRONLY | O_CREAT, 0644));
    snprintf(path, sizeof path, "%s/to-dir", dir);
    unlink(path);
    if (symlink("/tmp", path) != 0) {
        return fail("symlink");
    }
    snprintf(path, sizeof path, "%s/to-nothing", dir);
    unlink(path);
    if (symlink("/nonexistent/target", path) != 0) {
        return fail("symlink to nothing");
    }
    DIR *d = opendir(dir);
    if (d == NULL) {
        return fail("opendir");
    }
    for (struct dirent *e; (e = readdir(d)) != NULL;) {
        if (strncmp(e->d_name, "to-", 3) == 0) {
            snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
            if (e->d_type != DT_LNK || fstatat(AT_FDCWD, path, &st, AT_SYMLINK_NOFOLLOW) != 0 || st.st_ino != e->d_ino) {
                printf("[ FAIL ] libc readdir: %s has d_type %d\n", e->d_name, e->d_type);
                bad = 1;
            }
            links++;
        } else if (strcmp(e->d_name, "file") == 0) {
            files += e->d_type == DT_REG;
        }
    }
    closedir(d);
    snprintf(path, sizeof path, "%s/to-dir", dir);
    unlink(path);
    snprintf(path, sizeof path, "%s/to-nothing", dir);
    unlink(path);
    snprintf(path, sizeof path, "%s/file", dir);
    unlink(path);
    rmdir(dir);
    if (bad) {
        return 1;
    }
    if (links != 2 || files != 1) {
        printf("[ FAIL ] libc readdir: %d links, %d files\n", links, files);
        return 1;
    }
    return 0;
}

/* The set-id calls change no user and no group (issue #863): they take
 * the id the process has, and any other is EPERM, the caller's ids as they
 * were. A program that gives up its rights with them must not be told it
 * did (a process's user changes through myos_setuser, docs/security.md). */
static int refused(int r) {
    int e = errno;
    errno = 0;
    return r == -1 && e == EPERM;
}

static int check_setid(void) {
    uid_t uid = getuid();
    uid_t other = uid == 0 ? 1 : 0;
    gid_t gid = getgid();
    gid_t groups[2] = { gid, gid };
    if (geteuid() != uid || getegid() != gid) {
        return fail("the effective ids are not the real ones");
    }
    if (setuid(uid) != 0 || seteuid(uid) != 0 || setgid(gid) != 0 || setegid(gid) != 0) {
        return fail("set-id to the ids the process has");
    }
    if (setgroups(0, NULL) != 0 || setgroups(2, groups) != 0) {
        return fail("setgroups to the group the process has");
    }
    errno = 0;
    if (!refused(setuid(other)) || !refused(seteuid(other))) {
        return fail("setuid to another user");
    }
    if (!refused(setgid(gid + 1)) || !refused(setegid(gid + 1))) {
        return fail("setgid to another group");
    }
    groups[1] = gid + 1;
    if (!refused(setgroups(2, groups))) {
        return fail("setgroups with another group");
    }
#ifdef __MLIBC_POSIX_OPTION
    /* mlibc's initgroups reads /etc/group, which myos has not: it fails
     * before it asks for anything. */
    if (initgroups("root", gid + 1) == 0) {
        return fail("initgroups with another group");
    }
    errno = 0;
#else
    if (initgroups("root", gid) != 0) {
        return fail("initgroups with the group the process has");
    }
    if (!refused(initgroups("root", gid + 1))) {
        return fail("initgroups with another group");
    }
#endif
    if (getuid() != uid || geteuid() != uid || getgid() != gid || getegid() != gid) {
        return fail("the ids changed");
    }
    return 0;
}

/* `setid-ns UID`, run by the user UID in a namespace that shows no
 * /proc/self/ctx, or a file there that names another user: the uid is the
 * kernel's word and not that file's, so getuid still says UID, setuid
 * takes it and refuses any other, the one the file names too (0, for a
 * user that is not root). */
static int check_setid_ns(uid_t own) {
    uid_t other = own == 0 ? 1 : 0;
    if (getuid() != own || geteuid() != own) {
        printf("[ FAIL ] libc getuid %d, geteuid %d in a namespace of the user %d\n", (int)getuid(), (int)geteuid(),
               (int)own);
        return 1;
    }
    if (setuid(own) != 0 || seteuid(own) != 0) {
        return fail("setuid to the process's own uid in a namespace");
    }
    if (!refused(setuid(other)) || !refused(seteuid(other))) {
        return fail("setuid to another uid in a namespace that hides or replaces /proc/self/ctx");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "setid") == 0) {
        if (check_setid()) {
            return 1;
        }
        printf("[ OK ] libc setid\n");
        return 0;
    }
    if (argc > 2 && strcmp(argv[1], "setid-ns") == 0) {
        if (check_setid_ns((uid_t)strtoul(argv[2], NULL, 10))) {
            return 1;
        }
        printf("[ OK ] libc setid-ns\n");
        return 0;
    }
    if (check_setid() || check_getrandom() || check_vfork() || check_daemon() || check_netdb()
        || check_termios() || check_double() || check_long_double() || check_timers() || check_clocks()
        || check_auxv() || check_limits() || check_sysdeps() || check_memory() || check_big_malloc()
        || check_readdir()) {
        return 1;
    }
    printf("[ OK ] libc\n");
    return 0;
}
