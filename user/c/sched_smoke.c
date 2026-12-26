/* sched-smoke: boot-CI guest test of the scheduler's idle-pull balancing
 * (docs/scheduler.md).
 *
 * A forked child starts on its parent's home CPU. While the parent keeps
 * that CPU busy, an idle CPU takes the child and makes itself its home: a
 * while later the two have different homes (/proc/<pid>/task/<tid>/status,
 * the cpu field). Needs two CPUs that run user tasks: all of them on
 * riscv64, every one but the first elsewhere; with fewer it only prints
 * that. Prints [ OK ] sched.
 *
 * `sched_smoke shootdown`: a task whose wait cannot begin still answers a
 * TLB shootdown (docs/scheduler.md "TLB shootdown"). A child polls six
 * wait sets of a hundred idle event counters each, forever, while a thread
 * of this process keeps a pipe busy. Every pipe operation counts as a
 * wake and a look at 600 counters takes longer than the next one is in
 * coming, so the child's wait returns before it began, pass after pass,
 * in the kernel, in one syscall.
 * Meanwhile this process maps, touches and unmaps a page in a loop: with
 * its thread on another CPU each unmap is a shootdown, which waits for
 * every running CPU, the child's among them. Answered from the child's
 * loop, an unmap takes one pass of it longer than without the child;
 * unanswered, each waited out the shootdown's spin cap, a thousand times
 * an unmap's time and more.
 * With netd as the poller (a second per shootdown, its poll's timeout)
 * the riscv64 packages boot stood still for 39 s (CI #2604). Prints
 * [ OK ] shootdown.
 *
 * `sched_smoke spin`: such a poller's CPU keeps its tick (issue #788). The
 * same child, the same thread; this process reads the child's CPU time
 * two hundred times, 10 ms apart. A running task's time is charged at
 * each tick of its CPU, so it lags by a tick at most (docs/proc.md): the
 * child's moves from one reading to the next. Looping with interrupts
 * off, its CPU took no tick, and its time stood still until something
 * else passed through that CPU's scheduler, half a second at a time; so
 * did whatever else waits for a tick there: the preemption of the loop,
 * the stuck-CPU watch (a poller ten seconds in that loop was a stuck
 * CPU), and on riscv64, where CPU 0 runs user tasks, every device's
 * interrupt. Prints [ OK ] spin.
 *
 * `sched_smoke cow`: the threads of a process that forks read their own
 * memory, never what the child stores (docs/fs.md, "Fork is
 * copy-on-write"; issue #886). Two threads store to every page of a
 * mapping all the time, each to a word of its own, and a third reads one
 * more word of each, which this process leaves zero; the main thread
 * forks, three hundred times, a child that stores to that word of every
 * page. After a fork the first store to a page by either side copies it.
 * The side that copied used to give the old frame up before its other
 * CPUs had dropped their translations of the page: the child, alone on
 * the frame then, stored there without a copy, and the reading thread
 * found the child's value in its own process's page until its CPU's
 * flush came. Prints [ OK ] cow.
 *
 * `sched_smoke cowprot`: a page that an mprotect copied is the same page
 * for every thread, also when the mprotect fails further on. The page is
 * the heap's last, shared with a forked child that waits; one thread
 * reads it all the time. The main thread asks for it and the page past
 * the break, which is not mapped: the call fails after it copied the
 * first. The main thread stores there and the other must read the store,
 * not the frame from before the copy. Prints [ OK ] cowprot. newlib
 * alone: mlibc has no sbrk that grows the heap.
 *
 * `sched_smoke unmap`: a frame that one thread unmaps is no one else's
 * while another CPU may still read it (docs/scheduler.md "TLB shootdown";
 * issue #907). One thread stores to its pages and gives them back, over
 * and over, a second does the same with pages and a value of its own, and
 * the main thread reads the first one's: with loads, then with writes to
 * a pipe, for which the kernel reads them. It finds the first thread's
 * value or a new page's zero. On aarch64 it found the second's, or the
 * allocator's link in a free frame: the second thread's flush let go of
 * the frames the first had not flushed yet, and no flush waited for a
 * CPU in the middle of a kernel copy. The writes, and the reads back into
 * the page, never fail either: they did when the page was gone again right
 * after the kernel paged it in. Prints [ OK ] unmap.
 */
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static int fail(const char *what) {
    printf("[ FAIL ] sched %s\n", what);
    return 1;
}

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

/* Spin for `ms` without a syscall: the CPU stays busy with this task. */
static void busy(long ms) {
    long end = now_ms() + ms;
    volatile unsigned long n = 0;
    while (now_ms() < end) {
        for (int i = 0; i < 10000; i++) {
            n++;
        }
    }
}

/* The home CPU of thread `tid` of process `pid` (-1: none), and its CPU
 * time in ms: the cpu and time fields of its status line
 * (docs/proc.md). */
static int status(pid_t pid, pid_t tid, int *cpu, long *time_ms) {
    char path[64], line[256], name[32], state[16], cpu_s[8], wait[32];
    snprintf(path, sizeof path, "/proc/%d/task/%d/status", (int)pid, (int)tid);
    FILE *f = fopen(path, "r");
    if (!f || !fgets(line, sizeof line, f)) {
        if (f) {
            fclose(f);
        }
        return -1;
    }
    fclose(f);
    int t, p;
    if (sscanf(line, "%d %d %31s %15s %7s %31s %ld", &t, &p, name, state, cpu_s, wait, time_ms) != 7) {
        return -1;
    }
    *cpu = cpu_s[0] == '-' ? -1 : atoi(cpu_s);
    return 0;
}

/* How many CPUs there are, and whether user tasks run on CPU 0 (riscv64:
 * every CPU; elsewhere the first keeps the console and the kernel's own
 * loop). */
static int user_cpus(void) {
    FILE *f = fopen("/proc/cpuinfo", "r");
    char line[128];
    int count = 0, on_bsp = 0;
    if (!f) {
        return 0;
    }
    while (fgets(line, sizeof line, f)) {
        if (sscanf(line, "processor_count: %d", &count) == 1) {
            continue;
        }
        if (!strncmp(line, "arch: riscv64", 13)) {
            on_bsp = 1;
        }
    }
    fclose(f);
    return on_bsp ? count : count - 1;
}

/* The poller's wait sets and the event counters in each (600 looks a
 * pass: most of a millisecond under emulation, where the thread's pipe is
 * written or read fifty times in that; counters, as the system has 64
 * pipes), how long the unmaps are counted without the poller and beside
 * it, and how much slower they may be beside it: a few times where each
 * is answered within a pass, hundreds of times and more where each waits
 * for the spin cap. */
#define SHOOT_SETS 6
#define SHOOT_EVENTS 100
#define SHOOT_ALONE_MS 500
#define SHOOT_MS 2000
#define SHOOT_SLOWER 50

static volatile int traffic_stop;

/* Pipe traffic until told to stop: a byte in, a byte out. */
static void *traffic(void *arg) {
    int *p = arg;
    char c = 0;
    while (!traffic_stop) {
        if (write(p[1], &c, 1) != 1 || read(p[0], &c, 1) != 1) {
            break;
        }
    }
    return NULL;
}

/* Map, touch and unmap a page for `ms`: how often, or -1. */
static long unmaps(long ms) {
    long cycles = 0, end = now_ms() + ms;
    while (now_ms() < end) {
        char *m = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) {
            return -1;
        }
        m[0] = 1;
        if (munmap(m, 4096) != 0) {
            return -1;
        }
        cycles++;
    }
    return cycles;
}

/* A poller that cannot sleep while `traffic` runs: a child that polls
 * SHOOT_SETS wait sets of SHOOT_EVENTS idle event counters each, forever,
 * once a byte is written to `*go`. Forked before this process has a
 * thread, and back once its sets are there: they take a while (an open
 * and a write a member). Its pid, or -1. */
static pid_t poller_start(int *go) {
    int ready[2], start[2];
    char c = 0;
    if (pipe(ready) != 0 || pipe(start) != 0) {
        return -1;
    }
    pid_t poller = fork();
    if (poller < 0) {
        return -1;
    }
    if (poller == 0) {
        static struct pollfd fds[SHOOT_SETS];
        static int events[SHOOT_EVENTS];
        for (int i = 0; i < SHOOT_EVENTS; i++) {
            events[i] = eventfd(0, 0);
            if (events[i] < 0) {
                _exit(2);
            }
        }
        for (int s = 0; s < SHOOT_SETS; s++) {
            int ep = epoll_create1(0);
            if (ep < 0) {
                _exit(4);
            }
            for (int i = 0; i < SHOOT_EVENTS; i++) {
                struct epoll_event ev = {.events = EPOLLIN};
                if (epoll_ctl(ep, EPOLL_CTL_ADD, events[i], &ev) != 0) {
                    _exit(5);
                }
            }
            fds[s].fd = ep;
            fds[s].events = POLLIN;
        }
        if (write(ready[1], &c, 1) != 1 || read(start[0], &c, 1) != 1) {
            _exit(6);
        }
        poll(fds, SHOOT_SETS, -1);
        _exit(3);
    }
    close(ready[1]);
    close(start[0]);
    if (read(ready[0], &c, 1) != 1) {
        waitpid(poller, NULL, 0);
        return -1;
    }
    close(ready[0]);
    *go = start[1];
    return poller;
}

/* End the poller: 0 if it was still in its poll. */
static int poller_stop(pid_t poller) {
    int status = 0;
    kill(poller, SIGKILL);
    waitpid(poller, &status, 0);
    if (!WIFSIGNALED(status)) {
        printf("the poller left by itself (status %#x)\n", status);
        return -1;
    }
    return 0;
}

static int shootdown(void) {
    static int p[2];
    int go;
    char c = 0;
    if (pipe(p) != 0) {
        return fail("shootdown: pipe");
    }
    pid_t poller = poller_start(&go);
    if (poller < 0) {
        return fail("shootdown: the poller's wait sets");
    }
    pthread_t t;
    if (pthread_create(&t, NULL, traffic, p) != 0) {
        poller_stop(poller);
        return fail("shootdown: pthread_create");
    }
    /* The thread gets a CPU of its own; then the unmaps without the
     * poller, the poller into its poll, and the unmaps beside it. */
    struct timespec settle = {0, 200 * 1000 * 1000};
    nanosleep(&settle, NULL);
    long alone = unmaps(SHOOT_ALONE_MS);
    long beside = -1;
    if (write(go, &c, 1) == 1) {
        nanosleep(&settle, NULL);
        beside = unmaps(SHOOT_MS);
    }
    traffic_stop = 1;
    pthread_join(t, NULL);
    if (poller_stop(poller) != 0) {
        return fail("shootdown: the poller did not stay in its poll");
    }
    if (alone <= 0 || beside < 0) {
        return fail("shootdown: mmap, munmap");
    }
    printf("%ld map/unmap cycles in %d ms, %ld in %d ms beside a poller that cannot sleep\n", alone, SHOOT_ALONE_MS,
           beside, SHOOT_MS);
    if (beside * SHOOT_ALONE_MS * SHOOT_SLOWER < alone * SHOOT_MS) {
        return fail("shootdown: the unmaps waited for the poller's CPU");
    }
    printf("[ OK ] shootdown\n");
    return 0;
}

/* How often the poller's CPU time is read, how far apart (a tick), and in
 * how many of the readings it must have moved: nearly all of them where
 * its CPU ticks (193 to 200 under emulation; a host that stops the CPU's
 * thread for a while costs some), one in ten where it does not (10 to
 * 24). */
#define SPIN_READS 200
#define SPIN_APART_MS 10
#define SPIN_MIN 100

static int spin(void) {
    static int p[2];
    int go;
    char c = 0;
    if (pipe(p) != 0) {
        return fail("spin: pipe");
    }
    pid_t poller = poller_start(&go);
    if (poller < 0) {
        return fail("spin: the poller's wait sets");
    }
    pthread_t t;
    if (pthread_create(&t, NULL, traffic, p) != 0) {
        poller_stop(poller);
        return fail("spin: pthread_create");
    }
    /* This thread stays on its CPU from here on, busy between the
     * readings: asleep, it woke on the CPU it had last, the poller's as
     * likely as not, and each wake was a pass through that CPU's scheduler
     * (a task queued for the poller's CPU is run from its loop). */
    int moved = 0, cpu, bad = write(go, &c, 1) != 1;
    long before = 0, now = 0, first = 0, flat = 0, longest = 0, since = 0;
    busy(200);
    bad = bad || status(poller, poller, &cpu, &before) < 0;
    first = before;
    since = now_ms();
    for (int i = 0; !bad && i < SPIN_READS; i++) {
        busy(SPIN_APART_MS);
        bad = status(poller, poller, &cpu, &now) < 0;
        if (now > before) {
            moved++;
            since = now_ms();
        }
        flat = now_ms() - since;
        if (flat > longest) {
            longest = flat;
        }
        before = now;
    }
    traffic_stop = 1;
    pthread_join(t, NULL);
    if (poller_stop(poller) != 0) {
        return fail("spin: the poller did not stay in its poll");
    }
    if (bad) {
        return fail("spin: the poller's status");
    }
    printf("the poller's CPU time moved in %d of %d readings %d ms apart (%ld ms in all), stood still for %ld ms at most\n",
           moved, SPIN_READS, SPIN_APART_MS, now - first, longest);
    if (moved < SPIN_MIN) {
        return fail("spin: the poller's CPU took no tick");
    }
    printf("[ OK ] spin\n");
    return 0;
}

/* `sched_smoke aspace`: a process's memory is its own. Every process of
 * this program has `cell` at one address. Writers store into theirs, by
 * hand in a forked child and through the kernel (a byte read from a pipe
 * and from a file), as fast as they can on every CPU; watchers keep
 * theirs zero and look at it between syscalls and forks. A store that
 * lands in another address space (a copy-on-write page still shared, a
 * copy-out through the wrong page tables) shows as a watcher's cell that
 * is not zero. */
static volatile int cell_before = -1, cell, cell_after = -1;

static void aspace_writer(int secs) {
    int p[2];
    char path[] = "/tmp/aspace-XXXXXX";
    int f = mkstemp(path);
    if (pipe(p) < 0 || f < 0 || write(f, "u", 1) != 1) {
        _exit(2);
    }
    unlink(path);
    time_t end = time(NULL) + secs;
    while (time(NULL) < end) {
        for (int i = 0; i < 200; i++) {
            if (write(p[1], "u", 1) != 1 || read(p[0], (void *)&cell, 1) != 1) {
                _exit(2);
            }
            cell = 0;
            if (pread(f, (void *)&cell, 1, 0) != 1) {
                _exit(2);
            }
            cell = 'u';
        }
    }
    _exit(0);
}

static void aspace_watcher(int secs) {
    time_t end = time(NULL) + secs;
    long forks = 0;
    while (time(NULL) < end) {
        for (int i = 0; i < 50; i++) {
            /* A child that stores into its copy of the page, and one that
             * leaves at once: the parent's stays as it was. */
            pid_t c = fork();
            if (c < 0) {
                _exit(2);
            }
            if (c == 0) {
                cell = 'u';
                cell_before = 'u';
                cell_after = 'u';
                _exit(cell == 'u' ? 0 : 3);
            }
            int st = 0;
            getpid();
            if (cell != 0 || cell_before != -1 || cell_after != -1) {
                printf("[ FAIL ] aspace: a watcher's cell is %d (%d, %d) after %ld forks, its child running\n",
                       cell, cell_before, cell_after, forks);
                _exit(1);
            }
            waitpid(c, &st, 0);
            forks++;
            if (cell != 0 || cell_before != -1 || cell_after != -1 || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
                printf("[ FAIL ] aspace: a watcher's cell is %d (%d, %d) after %ld forks (child status %d)\n",
                       cell, cell_before, cell_after, forks, st);
                _exit(1);
            }
        }
    }
    _exit(0);
}

static int aspace(int secs) {
    enum { N = 8 };
    pid_t kids[N];
    for (int i = 0; i < N; i++) {
        kids[i] = fork();
        if (kids[i] < 0) {
            return fail("fork");
        }
        if (kids[i] == 0) {
            if (i % 2) {
                aspace_writer(secs);
            } else {
                aspace_watcher(secs);
            }
        }
    }
    int bad = 0;
    for (int i = 0; i < N; i++) {
        int st = 0;
        waitpid(kids[i], &st, 0);
        if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            bad = 1;
        }
    }
    if (bad || cell != 0) {
        return fail("aspace: a store reached another process");
    }
    printf("[ OK ] aspace\n");
    return 0;
}

/* ---- cow ---- */

#define COW_PAGES 64
#define COW_FORKS 300
#define COW_WRITERS 2
#define PAGE_INTS (4096 / sizeof(int))

/* COW_PAGES pages of ints: word 0 of each is the child's to store and the
 * watcher's to read, word 1 + i writer i's. */
static volatile int *cow_mem;
static volatile int cow_stop;
/* The page whose word 0 the watcher found set, and the value. */
static volatile int cow_page = -1, cow_value;

static void *cow_writer(void *arg) {
    size_t mine = 1 + (size_t)arg;
    while (!cow_stop) {
        for (size_t page = 0; page < COW_PAGES; page++) {
            cow_mem[page * PAGE_INTS + mine]++;
        }
    }
    return NULL;
}

static void *cow_watcher(void *arg) {
    while (!cow_stop) {
        for (size_t page = 0; page < COW_PAGES; page++) {
            int v = cow_mem[page * PAGE_INTS];
            if (v != 0 && cow_page < 0) {
                cow_value = v;
                cow_page = (int)page;
            }
        }
    }
    return arg;
}

static int cow(void) {
    pthread_t t[COW_WRITERS + 1];
    void *m = mmap(NULL, COW_PAGES * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (m == MAP_FAILED) {
        return fail("cow: mmap");
    }
    memset(m, 0, COW_PAGES * 4096);
    cow_mem = m;
    for (size_t i = 0; i < COW_WRITERS; i++) {
        if (pthread_create(&t[i], NULL, cow_writer, (void *)i) != 0) {
            return fail("cow: pthread_create");
        }
    }
    if (pthread_create(&t[COW_WRITERS], NULL, cow_watcher, NULL) != 0) {
        return fail("cow: pthread_create");
    }
    int forks = 0, bad = 0;
    for (; forks < COW_FORKS && cow_page < 0 && !bad; forks++) {
        pid_t c = fork();
        if (c == 0) {
            /* From the last page down: it meets each of the parent's
             * writers, which go up, at a page that one has just copied. */
            for (size_t page = COW_PAGES; page-- > 0;) {
                cow_mem[page * PAGE_INTS] = 0x636f77; /* "cow" */
            }
            _exit(0);
        }
        int st = 0;
        if (c < 0 || waitpid(c, &st, 0) != c || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            bad = 1;
        }
    }
    cow_stop = 1;
    for (size_t i = 0; i <= COW_WRITERS; i++) {
        pthread_join(t[i], NULL);
    }
    if (bad) {
        return fail("cow: fork or the child");
    }
    if (cow_page >= 0) {
        printf("[ FAIL ] cow: a thread read 0x%x in page %d of its process's memory, which a forked child stored (fork %d)\n",
               cow_value, cow_page, forks);
        return 1;
    }
    printf("[ OK ] cow\n");
    return 0;
}

/* ---- cowprot ---- */

#define COWPROT_ROUNDS 50

static int *cowprot_page;
/* The reader's passes, the round it is asked to read the page in, the
 * last one it did, and what it read then. */
static int cowprot_reads, cowprot_ask, cowprot_done, cowprot_saw, cowprot_stop;

static void *cowprot_reader(void *arg) {
    while (!__atomic_load_n(&cowprot_stop, __ATOMIC_SEQ_CST)) {
        int ask = __atomic_load_n(&cowprot_ask, __ATOMIC_SEQ_CST);
        int v = __atomic_load_n(cowprot_page, __ATOMIC_SEQ_CST);
        if (ask != cowprot_done) {
            cowprot_saw = v;
            __atomic_store_n(&cowprot_done, ask, __ATOMIC_SEQ_CST);
        }
        __atomic_add_fetch(&cowprot_reads, 1, __ATOMIC_SEQ_CST);
    }
    return arg;
}

static int cowprot(void) {
    size_t top = (size_t)sbrk(0);
    size_t pad = -top & 4095;
    if (sbrk(pad + 4096) == (void *)-1) {
        return fail("cowprot: sbrk");
    }
    cowprot_page = (int *)(top + pad);
    *cowprot_page = 0;
    pthread_t t;
    if (pthread_create(&t, NULL, cowprot_reader, NULL) != 0) {
        return fail("cowprot: pthread_create");
    }
    for (int round = 1; round <= COWPROT_ROUNDS; round++) {
        int p[2];
        if (pipe(p) < 0) {
            return fail("cowprot: pipe");
        }
        pid_t c = fork();
        if (c < 0) {
            return fail("cowprot: fork");
        }
        if (c == 0) {
            char b;
            close(p[1]);
            _exit(read(p[0], &b, 1) == 0 ? 0 : 1);
        }
        close(p[0]);
        /* What is stored to below is copied before the reader's next
         * passes: a copy flushes the other CPUs, and would hide a missing
         * flush of the mprotect. */
        errno = 0;
        __atomic_store_n(&cowprot_ask, round - 1, __ATOMIC_SEQ_CST);
        int from = __atomic_load_n(&cowprot_reads, __ATOMIC_SEQ_CST);
        while (__atomic_load_n(&cowprot_reads, __ATOMIC_SEQ_CST) - from < 3) {
        }
        if (mprotect(cowprot_page, 2 * 4096, PROT_READ | PROT_WRITE) == 0) {
            return fail("cowprot: mprotect past the break went through");
        }
        __atomic_store_n(cowprot_page, round, __ATOMIC_SEQ_CST);
        __atomic_store_n(&cowprot_ask, round, __ATOMIC_SEQ_CST);
        while (__atomic_load_n(&cowprot_done, __ATOMIC_SEQ_CST) != round) {
        }
        if (cowprot_saw != round) {
            printf("[ FAIL ] cowprot: a thread read %d where another had stored %d after a failed mprotect\n",
                   cowprot_saw, round);
            return 1;
        }
        close(p[1]);
        int st = 0;
        if (waitpid(c, &st, 0) != c || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            return fail("cowprot: the child");
        }
    }
    __atomic_store_n(&cowprot_stop, 1, __ATOMIC_SEQ_CST);
    pthread_join(t, NULL);
    printf("[ OK ] cowprot\n");
    return 0;
}

/* ---- unmap ---- */

/* The first thread's pages: as many as the kernel still flushes one at a
 * time (`flush_user_pages`), which leaves the first of them unmapped and
 * not flushed for the longest. The second's; and how long the main thread
 * reads in each of the two ways. */
#define UNMAP_PAGES 32
#define UNMAP_OTHER 8
#define UNMAP_MS 2000
#define UNMAP_MINE 0x6d696e65 /* "mine" */
#define UNMAP_THEIRS 0x74686569 /* "thei" */

struct unmap_range {
    volatile int *mem;
    size_t pages;
    int value;
};
static volatile int unmap_stop, unmap_failed;

/* Fill the pages, give them back, until told to stop. */
static void *unmapper(void *arg) {
    struct unmap_range *r = arg;
    while (!__atomic_load_n(&unmap_stop, __ATOMIC_RELAXED)) {
        for (size_t i = 0; i < r->pages * PAGE_INTS; i++) {
            __atomic_store_n(&r->mem[i], r->value, __ATOMIC_RELAXED);
        }
        if (madvise((void *)r->mem, r->pages * 4096, MADV_DONTNEED) != 0) {
            __atomic_store_n(&unmap_failed, 1, __ATOMIC_RELAXED);
            break;
        }
    }
    return NULL;
}

/* Whether one of the `n` words at `w`, read by `how`, is neither the first
 * thread's nor a new page's. */
static int unmap_foreign(const volatile int *w, size_t n, const char *how) {
    for (size_t i = 0; i < n; i++) {
        int v = __atomic_load_n(&w[i], __ATOMIC_RELAXED);
        if (v != 0 && v != UNMAP_MINE) {
            printf("[ FAIL ] unmap: %s read 0x%x in a page another thread had unmapped\n", how, v);
            return 1;
        }
    }
    return 0;
}

static int unmap(void) {
    struct unmap_range mine = {NULL, UNMAP_PAGES, UNMAP_MINE}, theirs = {NULL, UNMAP_OTHER, UNMAP_THEIRS};
    struct unmap_range *ranges[2] = {&mine, &theirs};
    static int copy[PAGE_INTS];
    int p[2];
    pthread_t t[2];
    if (pipe(p) != 0) {
        return fail("unmap: pipe");
    }
    for (int i = 0; i < 2; i++) {
        void *m = mmap(NULL, ranges[i]->pages * 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) {
            return fail("unmap: mmap");
        }
        ranges[i]->mem = m;
    }
    for (int i = 0; i < 2; i++) {
        if (pthread_create(&t[i], NULL, unmapper, ranges[i]) != 0) {
            return fail("unmap: pthread_create");
        }
    }
    int bad = 0;
    long end = now_ms() + UNMAP_MS;
    while (!bad && now_ms() < end) {
        bad = unmap_foreign(mine.mem, UNMAP_PAGES * PAGE_INTS, "a load");
    }
    end = now_ms() + UNMAP_MS;
    for (size_t page = 0; !bad && now_ms() < end; page = (page + 1) % UNMAP_PAGES) {
        /* The page is mapped all along, given back or not: the copies out
         * of it and back into it never fail. */
        void *at = (void *)(mine.mem + page * PAGE_INTS);
        if (write(p[1], at, sizeof copy) != sizeof copy) {
            bad = fail("unmap: write from a page another thread gives back");
        } else if (read(p[0], copy, sizeof copy) != sizeof copy) {
            bad = fail("unmap: read from the pipe");
        } else if (unmap_foreign(copy, PAGE_INTS, "a write")) {
            bad = 1;
        } else if (write(p[1], copy, sizeof copy) != sizeof copy) {
            bad = fail("unmap: write to the pipe");
        } else if (read(p[0], at, sizeof copy) != sizeof copy) {
            bad = fail("unmap: read into a page another thread gives back");
        }
    }
    __atomic_store_n(&unmap_stop, 1, __ATOMIC_RELAXED);
    for (int i = 0; i < 2; i++) {
        pthread_join(t[i], NULL);
    }
    if (unmap_failed) {
        return fail("unmap: madvise");
    }
    if (bad) {
        return 1;
    }
    printf("[ OK ] unmap\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "unmap") == 0) {
        return unmap();
    }
    if (argc > 1 && strcmp(argv[1], "cowprot") == 0) {
        return cowprot();
    }
    if (argc > 1 && strcmp(argv[1], "cow") == 0) {
        return cow();
    }
    if (argc > 1 && strcmp(argv[1], "aspace") == 0) {
        return aspace(argc > 2 ? atoi(argv[2]) : 5);
    }
    if (argc > 1 && strcmp(argv[1], "shootdown") == 0) {
        return shootdown();
    }
    if (argc > 1 && strcmp(argv[1], "spin") == 0) {
        return spin();
    }
    int cpus = user_cpus();
    if (cpus < 2) {
        printf("[ OK ] sched (%d CPU for user tasks: nothing to balance)\n", cpus);
        return 0;
    }
    pid_t me = getpid();
    int home, child_home;
    long t, child_t;
    if (status(me, me, &home, &t) < 0) {
        return fail("read own status");
    }
    pid_t child = fork();
    if (child < 0) {
        return fail("fork");
    }
    if (child == 0) {
        busy(10000);
        _exit(0);
    }
    /* The parent keeps its CPU: the child, queued there, is taken by an
     * idle one; then both run. */
    busy(500);
    int rc = status(child, child, &child_home, &child_t);
    int mine = status(me, me, &home, &t);
    kill(child, SIGKILL);
    waitpid(child, NULL, 0);
    if (rc < 0 || mine < 0) {
        return fail("read the child's status");
    }
    printf("parent on cpu %d (%ld ms), child on cpu %d (%ld ms)\n", home, t, child_home, child_t);
    if (child_home == home) {
        return fail("the child shares the busy parent's CPU");
    }
    if (child_t < 100) {
        return fail("the child barely ran");
    }
    printf("[ OK ] sched\n");
    return 0;
}
