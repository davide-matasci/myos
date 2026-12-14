/* bigimage_smoke: a native program too large to read whole, which exec maps
 * from its file (docs/linux-compat.md, the exec limits).
 *
 * Its 20 MiB .bss puts its image over the kernel's limit for one read
 * whole (MAX_ELF_PAGES), so exec maps it and relocates it in place: the
 * pointers in its tables (relocated words) lead to their strings and
 * variables, its data has its initial values, the .bss is zero and
 * writable, the heap grows, a forked child's writes stay its own, and the
 * program runs itself again by exec. Exits 0 when all hold, else prints
 * what failed.
 *
 * `bigimage_smoke cut COPY`: a copy of itself without its section headers
 * (cut at e_shoff), which leaves its relocations unreadable. Its exec goes
 * through (the copy is mapped after the old image is gone), so the copy
 * ends with status 127, the kernel saying why on the console, rather than
 * execv failing or the copy running unrelocated.
 */
#include <elf.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#define BIG (20 << 20)

static char big[BIG];
static int counter = 42;
static int one = 1, two = 2;
/* Relocated words: pointers, in .data.rel.ro and .data. */
static const char *const names[] = {"alpha", "beta", "gamma"};
static int *ptrs[] = {&one, &two, &counter};

static int fail(const char *what) {
    printf("bigimage_smoke: %s\n", what);
    return 1;
}

/* What every run checks: the relocated tables, the data, the .bss. */
static int check(void) {
    if (strcmp(names[0], "alpha") || strcmp(names[2], "gamma")) {
        return fail("relocated string table");
    }
    if (*ptrs[0] != 1 || *ptrs[1] != 2 || ptrs[2] != &counter) {
        return fail("relocated pointer table");
    }
    if (counter != 42) {
        return fail("initial data");
    }
    for (size_t i = 0; i < BIG; i += 4096) {
        if (big[i]) {
            return fail(".bss not zero");
        }
    }
    big[0] = 1;
    big[BIG - 1] = 2;
    if (big[0] != 1 || big[BIG - 1] != 2) {
        return fail(".bss not writable");
    }
    char *heap = malloc(1 << 20);
    if (!heap) {
        return fail("malloc");
    }
    memset(heap, 0x5a, 1 << 20);
    free(heap);
    return 0;
}

/* Copy `self` into `copy` up to its section headers; run it. */
static int cut(const char *self, const char *copy) {
    static char buf[1 << 16];
    uint64_t shoff = 0;
    int in = open(self, O_RDONLY);
    int out = open(copy, O_WRONLY | O_CREAT | O_TRUNC, 0755);
    if (in < 0 || out < 0 || pread(in, &shoff, 8, 0x28) != 8 || shoff == 0) {
        return fail("cut: read e_shoff");
    }
    for (uint64_t done = 0; done < shoff;) {
        size_t want = shoff - done < sizeof buf ? (size_t)(shoff - done) : sizeof buf;
        ssize_t n = read(in, buf, want);
        if (n <= 0 || write(out, buf, (size_t)n) != n) {
            return fail("cut: copy");
        }
        done += (uint64_t)n;
    }
    close(in);
    close(out);
    pid_t pid = fork();
    if (pid == 0) {
        execl(copy, copy, (char *)NULL);
        _exit(99); /* the exec itself failed */
    }
    int status = 0;
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status) != 127) {
        printf("bigimage_smoke: cut copy: status %d\n", WIFEXITED(status) ? WEXITSTATUS(status) : -1);
        return 1;
    }
    return 0;
}

/* Make one PT_LOAD unsafe to page-map, then require exec to reject it. */
enum { BAD_OFFSET, PAST_END, FAR };
static int malformed(const char *copy, int how) {
    Elf64_Ehdr eh;
    Elf64_Phdr ph;
    int fd = open(copy, O_RDWR);
    if (fd < 0) {
        return fail("malformed: open copy");
    }
    off_t size = lseek(fd, 0, SEEK_END);
    if (size < 0 || pread(fd, &eh, sizeof eh, 0) != sizeof eh) {
        close(fd);
        return fail("malformed: read ELF header");
    }
    int found = 0;
    for (uint16_t i = 0; i < eh.e_phnum; i++) {
        off_t at = (off_t)eh.e_phoff + (off_t)i * eh.e_phentsize;
        if (pread(fd, &ph, sizeof ph, at) != sizeof ph) {
            close(fd);
            return fail("malformed: read program header");
        }
        if (ph.p_type != PT_LOAD || ph.p_filesz == 0) {
            continue;
        }
        if (how == FAR) {
            /* Congruent and within the file, a terabyte from the rest: its
             * pages would be mapped past the end of the mmap window. */
            ph.p_vaddr += UINT64_C(1) << 40;
            ph.p_paddr = ph.p_vaddr;
        } else if (how == PAST_END) {
            /* Keep offset/address page congruence but put the bytes past EOF. */
            uint64_t offset = (uint64_t)size & ~UINT64_C(4095);
            offset += ph.p_vaddr & UINT64_C(4095);
            if (offset < (uint64_t)size) {
                offset += 4096;
            }
            ph.p_offset = offset;
        } else {
            /* p_offset is smaller than p_vaddr's intra-page offset. */
            ph.p_offset = 0;
            ph.p_vaddr = (ph.p_vaddr & ~UINT64_C(4095)) + 1;
        }
        if (pwrite(fd, &ph, sizeof ph, at) != sizeof ph) {
            close(fd);
            return fail("malformed: write program header");
        }
        found = 1;
        break;
    }
    close(fd);
    if (!found) {
        return fail("malformed: no file-backed PT_LOAD");
    }
    pid_t pid = fork();
    if (pid == 0) {
        execl(copy, copy, "malformed-ran", (char *)NULL);
        _exit(0); /* rejection is the expected path */
    }
    int status = 0;
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status)) {
        return fail(how == FAR        ? "PT_LOAD past the mmap window was not rejected"
                    : how == PAST_END ? "past-EOF PT_LOAD was not rejected"
                                      : "incongruent PT_LOAD was not rejected");
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc > 2 && strcmp(argv[1], "cut") == 0) {
        return cut(argv[0], argv[2]);
    }
    if (argc > 2 && strcmp(argv[1], "malformed-offset") == 0) {
        return malformed(argv[2], BAD_OFFSET);
    }
    if (argc > 2 && strcmp(argv[1], "malformed-end") == 0) {
        return malformed(argv[2], PAST_END);
    }
    if (argc > 2 && strcmp(argv[1], "malformed-far") == 0) {
        return malformed(argv[2], FAR);
    }
    if (argc > 1 && strcmp(argv[1], "malformed-ran") == 0) {
        return 99;
    }
    if (check()) {
        return 1;
    }
    if (argc > 1 && strcmp(argv[1], "again") == 0) {
        return 0;
    }
    pid_t pid = fork();
    if (pid < 0) {
        return fail("fork");
    }
    if (pid == 0) {
        counter = 7;
        big[4096] = 3;
        _exit(counter == 7 && big[4096] == 3 ? 0 : 1);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status)) {
        return fail("child");
    }
    if (counter != 42 || big[4096] != 0) {
        return fail("child's writes reached the parent");
    }
    pid = fork();
    if (pid == 0) {
        execl(argv[0], argv[0], "again", (char *)NULL);
        _exit(127);
    }
    if (pid < 0 || waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status)) {
        return fail("exec of itself");
    }
    return 0;
}
