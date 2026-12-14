/*
 * Shared file mappings (kernel/src/fs/pagecache.rs, user/aspace.rs,
 * docs/linux-compat.md): a MAP_SHARED mapping of a regular file through
 * a writable fd is the file. What is stored through it reads back with
 * read() at once, what write() puts in the file shows in it, a second
 * mapping and a forked child write the same pages, a read() into it lands
 * in the file (the kernel's copy), it survives munmap, close and the exit
 * of a child that never unmapped, and msync writes it back and returns 0.
 * ftruncate growth gives it zero pages that write through; a cut zeros
 * what it cut off. A mapping made PROT_READ turns writable with mprotect;
 * a MAP_PRIVATE mapping stays a copy. Through a read-only fd a MAP_SHARED
 * mapping reads the file (the writes of the others included) and refuses
 * PROT_WRITE. A 16-page pattern goes through and comes back whole.
 * madvise(MADV_DONTNEED) drops pages: an anonymous one reads zero, a
 * MAP_PRIVATE copy of a file reads the file again, the pages around them
 * keep what they had; other advice is taken. A whole gigabyte goes in one
 * call, as an allocator gives memory back (it once kept a CPU in the
 * kernel for seconds, a lookup per page).
 *
 * The main thread's stack is 8 MiB, paged in as it grows (only its top is
 * mapped at exec): 6 MiB of frames keep what is stored in them, a read()
 * into pages of it never touched lands there (the kernel's copy), and a
 * forked child sees the frames and writes its own copies.
 *
 * No address past the user window is a program's to map, unmap, protect
 * or discard: the end of the window, the addresses whose low bits are a
 * page of its own (what a table walk that masks them would reach) and the
 * kernel's are all refused, with the program's pages as they were. The
 * kernel's map helpers refuse them too (arch/<arch>/upaging.rs), and a
 * debug kernel stops there: a call that let one through fails this boot.
 *
 * `mmap_smoke [DIR]` works in DIR (default /tmp): the ext2 test runs it on
 * the scratch disk.
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define PAGE 4096
#define PAGES 3

static int failures;
static char dir[128];

static void check(int ok, const char *what) {
    if (!ok) {
        printf("mmap_smoke: %s (errno %d)\n", what, errno);
        failures++;
    }
}

static const char *in_dir(const char *name) {
    static char path[192];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    return path;
}

static unsigned char pattern(size_t i) {
    return (unsigned char)(i * 7 + 3);
}

/* A file of `pages` pages of the pattern, open read-write. */
static int make_file(const char *name, int pages) {
    int fd = open(name, O_RDWR | O_CREAT | O_TRUNC, 0644);
    unsigned char buf[PAGE];
    check(fd >= 0, "create the file");
    for (int p = 0; p < pages; p++) {
        for (int i = 0; i < PAGE; i++) {
            buf[i] = pattern(p * PAGE + i);
        }
        check(write(fd, buf, PAGE) == PAGE, "fill the file");
    }
    return fd;
}

static int byte_at(int fd, off_t off) {
    unsigned char c;
    return pread(fd, &c, 1, off) == 1 ? c : -1;
}

static void shared(void) {
    const char *f = in_dir("mmap_shared");
    int fd = make_file(f, PAGES);
    unsigned char *p, *q, *priv;
    int second, other, status;
    pid_t pid;
    char buf[8], other_path[192];

    p = mmap(NULL, PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(p != MAP_FAILED, "MAP_SHARED mapping of a file");
    if (p == MAP_FAILED) {
        close(fd);
        return;
    }
    check(p[100] == pattern(100) && p[2 * PAGE + 1] == pattern(2 * PAGE + 1), "the mapping reads the file");

    /* A store reads back through the file at once, and a write to the
     * file shows in the mapping. */
    p[100] = 'X';
    p[PAGE + 5] = 'Y';
    check(byte_at(fd, 100) == 'X' && byte_at(fd, PAGE + 5) == 'Y', "a store shows in read()");
    check(pwrite(fd, "hello", 5, 200) == 5, "pwrite into the mapped file");
    check(memcmp(p + 200, "hello", 5) == 0, "write() shows in the mapping");
    check(pwrite(fd, "span", 4, PAGE - 2) == 4, "pwrite across a page boundary");
    check(memcmp(p + PAGE - 2, "span", 4) == 0, "a write across pages shows in the mapping");

    /* A second mapping of the file is the same pages. */
    second = open(f, O_RDWR);
    q = mmap(NULL, PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, second, 0);
    check(q != MAP_FAILED, "a second MAP_SHARED mapping");
    if (q != MAP_FAILED) {
        check(q[100] == 'X' && memcmp(q + 200, "hello", 5) == 0, "the second mapping sees the stores");
        q[300] = 'Q';
        check(p[300] == 'Q' && byte_at(fd, 300) == 'Q', "a store through the second mapping shows in both");
        check(munmap(q, PAGES * PAGE) == 0, "munmap the second mapping");
    }
    close(second);

    /* A forked child writes the same pages, with and without munmap. */
    pid = fork();
    if (pid == 0) {
        p[2 * PAGE + 1] = 'Z';
        _exit(p[100] == 'X' ? 0 : 1);
    }
    check(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0, "the child sees the parent's store");
    check(p[2 * PAGE + 1] == 'Z' && byte_at(fd, 2 * PAGE + 1) == 'Z', "the child's store shows in the parent and the file");
    pid = fork();
    if (pid == 0) {
        int cfd = open(f, O_RDWR);
        unsigned char *c = mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, cfd, PAGE);
        if (c == MAP_FAILED) {
            _exit(1);
        }
        c[7] = 'E';
        _exit(0);
    }
    check(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0, "a child maps page 1 and exits");
    check(p[PAGE + 7] == 'E' && byte_at(fd, PAGE + 7) == 'E', "a store of a child that exited shows");

    /* The kernel's copy into the mapping (a read() of another file). */
    snprintf(other_path, sizeof other_path, "%s/mmap_other", dir);
    other = open(other_path, O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(other >= 0 && write(other, "kernel", 6) == 6, "another file");
    check(pread(other, p + 400, 6, 0) == 6, "read() into the mapping");
    check(memcmp(p + 400, "kernel", 6) == 0 && pread(fd, buf, 6, 400) == 6 && memcmp(buf, "kernel", 6) == 0,
          "what read() put in the mapping is in the file");
    close(other);
    unlink(other_path);

    /* A private mapping is a copy, made at the first store (it shares the
     * file's page until then): its stores reach neither the file nor the
     * other mappings, from userspace, from the kernel (a read() into it)
     * or from a forked child. */
    priv = mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    check(priv != MAP_FAILED, "a MAP_PRIVATE mapping of the file");
    if (priv != MAP_FAILED) {
        check(priv[100] == 'X', "the private mapping reads the file");
        priv[100] = 'P';
        check(p[100] == 'X' && byte_at(fd, 100) == 'X', "a private store stays private");
        check(priv[100] == 'P' && priv[0] == p[0], "the private copy keeps the page's bytes");
        p[101] = 'S';
        check(priv[101] != 'S' || priv[100] == 'P', "the private copy is the process's own");
        other = open(other_path, O_RDWR | O_CREAT | O_TRUNC, 0644);
        check(other >= 0 && write(other, "kernel", 6) == 6, "another file again");
        check(pread(other, priv + 200, 6, 0) == 6 && memcmp(priv + 200, "kernel", 6) == 0,
              "read() into the private mapping");
        check(memcmp(p + 200, "kernel", 6) != 0 && byte_at(fd, 200) == p[200], "what read() put there stays private");
        close(other);
        unlink(other_path);
        pid = fork();
        if (pid == 0) {
            priv[300] = 'C';
            _exit(priv[100] == 'P' && priv[300] == 'C' ? 0 : 1);
        }
        check(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0, "a forked child has the private copy");
        check(priv[300] != 'C' && priv[300] == p[300] && byte_at(fd, 300) == p[300], "the child's store stayed its own");
        check(munmap(priv, PAGE) == 0, "munmap the private mapping");
    }
    /* A private page written before it was read: a copy at once. */
    priv = mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, PAGE);
    check(priv != MAP_FAILED, "a second MAP_PRIVATE mapping");
    if (priv != MAP_FAILED) {
        priv[7] = 'W';
        check(priv[7] == 'W' && priv[8] == p[PAGE + 8] && byte_at(fd, PAGE + 7) == p[PAGE + 7] && p[PAGE + 7] != 'W',
              "a store before any read copies the page");
        check(munmap(priv, PAGE) == 0, "munmap the second private mapping");
    }

    check(msync(p, PAGES * PAGE, MS_SYNC) == 0, "msync");
    check(msync(p, PAGES * PAGE, MS_ASYNC | MS_INVALIDATE) == 0, "msync MS_ASYNC");
    check(msync(p, PAGES * PAGE, MS_ASYNC | MS_SYNC) < 0 && errno == EINVAL, "msync refuses both");

    /* A cut zeros what it cut off; growth gives zero pages that write through. */
    p[PAGE + 200] = 'T';
    check(ftruncate(fd, PAGE + 100) == 0, "ftruncate to a page and a bit");
    check(p[PAGE + 5] == 'Y' && p[PAGE + 200] == 0, "the cut page is zero past the end");
    check(ftruncate(fd, PAGES * PAGE) == 0, "ftruncate back");
    check(byte_at(fd, PAGE + 200) == 0 && p[PAGE + 200] == 0, "grown with zeros, in the file and the mapping");
    p[PAGE + 200] = 'G';
    check(byte_at(fd, PAGE + 200) == 'G', "a store after the growth shows in read()");

    /* munmap and close: the stores are in the file. */
    check(munmap(p, PAGES * PAGE) == 0, "munmap");
    close(fd);
    fd = open(f, O_RDONLY);
    check(fd >= 0 && byte_at(fd, 100) == 'X' && byte_at(fd, PAGE + 5) == 'Y' && byte_at(fd, 300) == 'Q'
              && byte_at(fd, PAGE + 7) == 'E' && byte_at(fd, PAGE + 200) == 'G',
          "the stores survive munmap and close");
    check(byte_at(fd, 0) == pattern(0) && byte_at(fd, PAGE + 50) == pattern(PAGE + 50), "the rest is as it was");
    check(byte_at(fd, 2 * PAGE + 1) == 0 && byte_at(fd, 2 * PAGE + 2) == 0, "the cut page is zero in the file");
    close(fd);
    unlink(f);
}

static void protections(void) {
    const char *f = in_dir("mmap_prot");
    int fd = make_file(f, 1);
    int ro = open(f, O_RDONLY);
    unsigned char *p, *r;

    p = mmap(NULL, PAGE, PROT_READ, MAP_SHARED, fd, 0);
    check(p != MAP_FAILED, "a PROT_READ MAP_SHARED mapping");
    r = mmap(NULL, PAGE, PROT_READ, MAP_SHARED, ro, 0);
    check(r != MAP_FAILED, "MAP_SHARED through a read-only fd");
    check(mmap(NULL, PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, ro, 0) == MAP_FAILED,
          "PROT_WRITE MAP_SHARED through a read-only fd is refused");
    if (p != MAP_FAILED) {
        check(mprotect(p, PAGE, PROT_READ | PROT_WRITE) == 0, "mprotect to writable");
        p[10] = 'W';
        check(byte_at(fd, 10) == 'W', "a store after mprotect shows in read()");
        if (r != MAP_FAILED) {
            check(r[10] == 'W', "the read-only fd's mapping sees it");
        }
        check(munmap(p, PAGE) == 0, "munmap");
    }
    if (r != MAP_FAILED) {
        check(munmap(r, PAGE) == 0, "munmap the read-only one");
    }
    close(ro);
    close(fd);
    unlink(f);
}

static void discard(void) {
    const char *f = in_dir("mmap_discard");
    int fd = make_file(f, PAGES);
    unsigned char *a = mmap(NULL, PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    unsigned char *p = mmap(NULL, PAGES * PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);

    check(a != MAP_FAILED && p != MAP_FAILED, "the mappings to discard");
    if (a != MAP_FAILED && p != MAP_FAILED) {
        memset(a, 'A', PAGES * PAGE);
        memset(p, 'P', PAGES * PAGE);
        check(madvise(a + PAGE, PAGE, MADV_DONTNEED) == 0, "madvise(MADV_DONTNEED) anonymous");
        check(a[PAGE] == 0 && a[2 * PAGE - 1] == 0, "a discarded anonymous page reads zero");
        check(a[PAGE - 1] == 'A' && a[2 * PAGE] == 'A', "the pages around it keep theirs");
        check(madvise(p + PAGE, PAGE, MADV_DONTNEED) == 0, "madvise(MADV_DONTNEED) file");
        check(p[PAGE + 5] == pattern(PAGE + 5), "a discarded private page reads the file");
        check(p[5] == 'P' && p[2 * PAGE] == 'P', "the copies around it stay");
        check(byte_at(fd, PAGE + 5) == pattern(PAGE + 5), "the file is untouched");
        check(madvise(a, PAGES * PAGE, MADV_WILLNEED) == 0, "other advice is taken");
        check(madvise(a + 1, PAGE, MADV_DONTNEED) == -1 && errno == EINVAL, "a misaligned address is refused");
        munmap(a, PAGES * PAGE);
        munmap(p, PAGES * PAGE);
    }
    close(fd);
    unlink(f);

    size_t big = (size_t)1 << 30;
    unsigned char *g = mmap(NULL, big, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    check(g != MAP_FAILED, "a gigabyte to discard");
    if (g != MAP_FAILED) {
        g[0] = 'G';
        g[big - 1] = 'G';
        check(madvise(g, big, MADV_DONTNEED) == 0, "madvise(MADV_DONTNEED) of a gigabyte");
        check(g[0] == 0 && g[big - 1] == 0, "its pages read zero again");
        munmap(g, big);
    }
}

static void outside(void) {
    static volatile unsigned char own[PAGE] = {'o'};
    uintptr_t mine = (uintptr_t)own & ~(uintptr_t)(PAGE - 1);
    /* The user window ends at 66 GiB on aarch64 and riscv64 and at 512 GiB
     * on x86_64, the mmap window below either. */
    uintptr_t at[] = {
        (uintptr_t)66 << 30,
        (uintptr_t)1 << 39,
        ((uintptr_t)1 << 39) + mine,
        ((uintptr_t)1 << 47) + mine,
        (uintptr_t)0xffff800000000000 + mine,
        (uintptr_t)0xffffffc000000000 + mine,
        (uintptr_t)0xffffffff80000000,
        ~(uintptr_t)0 & ~(uintptr_t)(PAGE - 1),
    };
    int bad = 0;

    for (size_t i = 0; i < sizeof at / sizeof at[0]; i++) {
        void *a = (void *)at[i];
        void *p = mmap(a, PAGE, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);

        bad += p != MAP_FAILED;
        bad += mprotect(a, PAGE, PROT_READ) != -1;
        bad += madvise(a, PAGE, MADV_DONTNEED) != -1;
        bad += msync(a, PAGE, MS_SYNC) != -1;
        bad += munmap(a, PAGE) != -1;
        /* As a hint it is only that: the mapping goes in the window. */
        p = mmap(a, PAGE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        bad += p == MAP_FAILED || (uintptr_t)p >= (uintptr_t)66 << 30;
        if (p != MAP_FAILED) {
            *(unsigned char *)p = 'h';
            munmap(p, PAGE);
        }
    }
    check(bad == 0, "addresses past the user window are refused");
    check(own[0] == 'o' && own[1] == 0, "the program's own page is as it was");
    own[1] = 'w';
    check(own[1] == 'w', "and still writable");
}

static void whole(void) {
    const char *f = in_dir("mmap_whole");
    int pages = 16, fd, bad = 0;
    unsigned char *p, buf[PAGE];

    fd = open(f, O_RDWR | O_CREAT | O_TRUNC, 0644);
    check(fd >= 0 && ftruncate(fd, pages * PAGE) == 0, "an empty file of 16 pages");
    p = mmap(NULL, pages * PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(p != MAP_FAILED, "map it");
    if (p == MAP_FAILED) {
        close(fd);
        return;
    }
    for (size_t i = 0; i < (size_t)pages * PAGE; i++) {
        p[i] = pattern(i);
    }
    check(munmap(p, pages * PAGE) == 0, "munmap");
    for (int page = 0; page < pages; page++) {
        if (pread(fd, buf, PAGE, page * PAGE) != PAGE) {
            bad++;
            continue;
        }
        for (int i = 0; i < PAGE; i++) {
            if (buf[i] != pattern(page * PAGE + i)) {
                bad++;
                break;
            }
        }
    }
    check(bad == 0, "the 16 pages came back whole");
    close(fd);
    unlink(f);
}

/* The page faults handled so far (/proc/meminfo, docs/proc.md). */
/* This process's page faults: the last field of its status line
 * (docs/proc.md). Not /proc/meminfo's Faults, every process's together:
 * netd on a packet or the test runner's shell faulting meanwhile made the
 * fault-around check below fail once (issue #567). */
static long faults(void) {
    char path[32];
    char line[256];
    long n = -1;
    snprintf(path, sizeof path, "/proc/%d/status", (int)getpid());
    FILE *f = fopen(path, "r");
    if (!f) {
        return -1;
    }
    if (fgets(line, sizeof line, f)) {
        char *last = strrchr(line, ' ');
        if (last && sscanf(last, " %ld", &n) != 1) {
            n = -1;
        }
    }
    fclose(f);
    return n;
}

/* Fault-around: a fault on a page of a file maps the following pages the
 * page cache holds too (16 in all). A first mapping reads the file's 16
 * pages, a fault each (the cache has them from then on); a second mapping
 * then reads them all with one fault. The reads are volatile: in order,
 * first page first (a compiler may otherwise load the last ones first,
 * and fault-around maps the pages after a fault, not those before it). */
static void fault_around(void) {
    const char *f = in_dir("mmap_around");
    int fd = make_file(f, 16);
    unsigned char *p, *q;
    long before, after, sum = 0;

    p = mmap(NULL, 16 * PAGE, PROT_READ, MAP_PRIVATE, fd, 0);
    check(p != MAP_FAILED, "a 16-page private mapping");
    if (p != MAP_FAILED) {
        for (int i = 0; i < 16; i++) {
            sum += ((volatile unsigned char *)p)[i * PAGE];
        }
        q = mmap(NULL, 16 * PAGE, PROT_READ, MAP_PRIVATE, fd, 0);
        check(q != MAP_FAILED, "a second mapping of the file");
        before = faults();
        for (int i = 0; i < 16; i++) {
            sum += ((volatile unsigned char *)q)[i * PAGE];
        }
        after = faults();
        if (before < 0 || after < 0) {
            check(0, "/proc/<pid>/status counts the faults");
        } else if (after - before > 2) {
            printf("[ FAIL ] mmap fault-around: %ld faults for 16 cached pages\n", after - before);
            failures++;
        }
        long want = 0;
        for (int i = 0; i < 16; i++) {
            want += 2 * pattern(i * PAGE);
        }
        check(sum == want, "both mappings read the file");
        check(q == MAP_FAILED || munmap(q, 16 * PAGE) == 0, "munmap the second mapping");
        check(munmap(p, 16 * PAGE) == 0, "munmap the first mapping");
    }
    close(fd);
    unlink(f);
}

/* More files mapped at once than the old limit of 64, the fds closed:
 * each mapping is still paged in from its file (an untouched page reads
 * what the file holds now), not a copy made when it was mapped. */
static void many_files(void) {
    enum { FILES = 100 };
    static char *maps[FILES];
    char name[32];
    int ok = 1;
    for (int i = 0; i < FILES && ok; i++) {
        snprintf(name, sizeof name, "many%d", i);
        int fd = open(in_dir(name), O_RDWR | O_CREAT | O_TRUNC, 0644);
        ok = fd >= 0 && pwrite(fd, "a", 1, PAGE - 1) == 1;
        maps[i] = ok ? mmap(NULL, PAGE, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
        ok = ok && maps[i] != MAP_FAILED;
        if (fd >= 0) {
            close(fd);
        }
    }
    check(ok, "100 files mapped at once");
    for (int i = 0; ok && i < FILES; i++) {
        snprintf(name, sizeof name, "many%d", i);
        int fd = open(in_dir(name), O_WRONLY);
        ok = fd >= 0 && pwrite(fd, "b", 1, 0) == 1;
        if (fd >= 0) {
            close(fd);
        }
    }
    int paged = ok;
    for (int i = 0; paged && i < FILES; i++) {
        paged = maps[i][0] == 'b';
    }
    check(paged, "each of them is paged in from its file");
    for (int i = 0; i < FILES; i++) {
        if (maps[i] && maps[i] != MAP_FAILED) {
            munmap(maps[i], PAGE);
        }
        snprintf(name, sizeof name, "many%d", i);
        unlink(in_dir(name));
    }
}

#define STACK_FRAME (64 * 1024)
#define STACK_DEPTH 96

/* Below the last frame: a read() into pages nothing touched, and a child
 * that sees `above` (level `level`) and stores to its own copy. */
static __attribute__((noinline)) int stack_bottom(int level, volatile char *above, int fd) {
    char buf[STACK_FRAME];
    char *fresh = buf + 2 * PAGE - 5;
    int status = -1;
    int ok = pread(fd, fresh, PAGES * PAGE, 0) == PAGES * PAGE && (unsigned char)fresh[5] == pattern(5)
        && (unsigned char)fresh[2 * PAGE + 7] == pattern(2 * PAGE + 7);
    pid_t pid = fork();

    if (pid == 0) {
        int same = above[0] == (char)level;
        above[0] = 'c';
        _exit(same ? 0 : 1);
    }
    return ok && pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

/* One frame of STACK_FRAME bytes per level; `above` is the caller's. */
static __attribute__((noinline)) int stack_deeper(int level, volatile char *above, int fd) {
    volatile char frame[STACK_FRAME];
    int ok;

    frame[0] = (char)level;
    frame[STACK_FRAME - 1] = (char)~level;
    ok = level + 1 < STACK_DEPTH ? stack_deeper(level + 1, frame, fd) : stack_bottom(level, frame, fd);
    return ok && frame[0] == (char)level && frame[STACK_FRAME - 1] == (char)~level
        && (above == NULL || above[0] == (char)(level - 1));
}

static void main_stack(void) {
    const char *f = in_dir("mmap_stack");
    int fd = make_file(f, PAGES);

    check(stack_deeper(0, NULL, fd), "6 MiB of the main thread's stack");
    close(fd);
    unlink(f);
}

int main(int argc, char **argv) {
    snprintf(dir, sizeof dir, "%s", argc > 1 ? argv[1] : "/tmp");
    shared();
    protections();
    discard();
    outside();
    whole();
    fault_around();
    many_files();
    main_stack();
    return failures != 0;
}
