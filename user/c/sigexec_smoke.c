/* sigexec-smoke: a signal's disposition across fork and exec, as POSIX has
 * it and a shell relies on it for its jobs.
 *
 * A background job of a shell without job control ignores SIGINT and
 * SIGQUIT: the shell's forked child sets SIG_IGN before the exec, and the
 * kernel keeps an ignored signal ignored across the exec (a caught one
 * reverts to its default, since the handler is gone with the old image;
 * docs/signals.md). `sleep 3 & kill -INT $!` then leaves the sleep alive.
 * Each case forks a child that execs `sleep`, waits until the exec has
 * happened (/proc/<pid>/status names the program), sends it a signal and
 * looks whether it survived:
 *
 *   ign   the child sets SIG_IGN on SIGINT before the exec: the sleep
 *         survives the SIGINT (a SIGTERM then ends it);
 *   dfl   the child leaves the parent's handler on SIGINT in place: the
 *         exec resets it to the default, and the SIGINT ends the sleep;
 *   inh   the parent itself ignores SIGINT when it forks, the child changes
 *         nothing: the sleep inherits the ignore through fork and exec;
 *   child a forked child's sigaction works right after the fork, and
 *         changes the child's dispositions and not its parent's, over
 *         thousands of forks.
 *
 * `sigexec_smoke script-args SCRIPT` is another matter, what an exec takes
 * and an exec that is refused. Its limit is on the bytes of the arguments
 * and the environment together, their NULs included, and on nothing else:
 * thousands of short arguments and a long one that fill it to the byte
 * are taken by a program, which this one execs itself as to look at what
 * came through (`sigexec_smoke exec-args ...`: every argument, and the
 * same number of bytes; their pointers reach below the part of the stack
 * an exec maps beforehand). SCRIPT (a `#!` script that exits 0) run with
 * the same arguments has too many once its interpreter is in front of
 * them. The kernel says no while the caller still has its image, so the
 * child that called execv is there to see it return and exits with a
 * status nothing else gives (EXEC_RETURNED). An exec that went through
 * would exit 0, and one that failed after the caller's image was gone 127
 * or by a signal.
 *
 * Prints [ OK ] sigexec, or [ FAIL ] sigexec: <case>: <what happened>.
 */
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* How long the exec may take at most, and how long the sleep gets to die
 * of a signal before it counts as having survived it. */
#define EXEC_WAIT_MS 5000
#define SETTLE_MS 300

static int failed;

static void on_int(int sig) {
    (void)sig;
}

static long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

/* The name field of /proc/<pid>/status (pid name state ...), "" when the
 * line cannot be read. */
static void proc_name(pid_t pid, char *name, size_t len) {
    char path[64], line[256];
    FILE *f;
    name[0] = 0;
    snprintf(path, sizeof path, "/proc/%d/status", (int)pid);
    f = fopen(path, "r");
    if (!f) {
        return;
    }
    if (fgets(line, sizeof line, f)) {
        char *p = strchr(line, ' ');
        if (p) {
            char *e = strchr(++p, ' ');
            size_t n = e ? (size_t)(e - p) : strlen(p);
            if (n >= len) {
                n = len - 1;
            }
            memcpy(name, p, n);
            name[n] = 0;
        }
    }
    fclose(f);
}

/* True once `pid` runs `sleep` (the exec happened), false when it did not
 * within EXEC_WAIT_MS or ended first. */
static int wait_exec(pid_t pid) {
    long t0 = now_ms();
    char name[64];
    while (now_ms() - t0 < EXEC_WAIT_MS) {
        int st;
        if (waitpid(pid, &st, WNOHANG) == pid) {
            return 0;
        }
        proc_name(pid, name, sizeof name);
        if (strcmp(name, "sleep") == 0) {
            return 1;
        }
        usleep(2000);
    }
    return 0;
}

static void fail(const char *what, const char *why, int st) {
    if (WIFSIGNALED(st)) {
        printf("[ FAIL ] sigexec: %s: %s (killed by signal %d)\n", what, why, WTERMSIG(st));
    } else if (WIFEXITED(st)) {
        printf("[ FAIL ] sigexec: %s: %s (exit status %d)\n", what, why, WEXITSTATUS(st));
    } else {
        printf("[ FAIL ] sigexec: %s: %s\n", what, why);
    }
    failed = 1;
}

/* Fork a child that execs `sleep 30`, with SIGINT set to `child_disp` first
 * (-1: left as inherited), send it SIGINT once it runs sleep, and check
 * that it survives (`survives`) or dies of it. */
static void run_case(const char *what, int child_disp, int survives) {
    pid_t pid;
    int st = 0;
    long t0;
    fflush(stdout);
    pid = fork();
    if (pid < 0) {
        fail(what, "fork failed", 0);
        return;
    }
    if (pid == 0) {
        if (child_disp != -1) {
            struct sigaction sa;
            memset(&sa, 0, sizeof sa);
            sa.sa_handler = child_disp == 0 ? SIG_DFL : SIG_IGN;
            sigemptyset(&sa.sa_mask);
            if (sigaction(SIGINT, &sa, NULL) != 0) {
                _exit(3);
            }
        }
        execlp("sleep", "sleep", "30", (char *)NULL);
        _exit(4);
    }
    if (!wait_exec(pid)) {
        /* Still ours when it exited (status 4: no sleep to exec). */
        if (waitpid(pid, &st, WNOHANG) != pid) {
            kill(pid, SIGKILL);
            waitpid(pid, &st, 0);
            fail(what, "the child did not exec sleep in time", 0);
        } else {
            fail(what, "the child ended before the exec", st);
        }
        return;
    }
    if (kill(pid, SIGINT) != 0) {
        fail(what, "kill(SIGINT) failed", 0);
        kill(pid, SIGKILL);
        waitpid(pid, &st, 0);
        return;
    }
    t0 = now_ms();
    while (now_ms() - t0 < SETTLE_MS) {
        if (waitpid(pid, &st, WNOHANG) == pid) {
            if (survives) {
                fail(what, "the sleep died of the SIGINT it ignores", st);
            } else if (!WIFSIGNALED(st) || WTERMSIG(st) != SIGINT) {
                fail(what, "the sleep ended, but not of SIGINT", st);
            }
            return;
        }
        usleep(5000);
    }
    /* Alive after SETTLE_MS: survived. A SIGTERM then ends it. */
    if (!survives) {
        fail(what, "the sleep survived a SIGINT at its default", 0);
    }
    kill(pid, SIGTERM);
    if (waitpid(pid, &st, 0) != pid || !WIFSIGNALED(st) || WTERMSIG(st) != SIGTERM) {
        fail(what, "the sleep did not end on SIGTERM", st);
    }
}

/* A forked child's sigaction is the child's alone: FORKS children that
 * set SIGUSR1 to SIG_IGN and exit, while the parent keeps its handler; the
 * parent reads its disposition back after each (`child`). A shell's
 * background jobs set SIGINT and SIGQUIT to SIG_IGN right after the fork,
 * and the test runner's shell was found with the two ignored while it
 * caught the rest (issue #672). */
#define FORKS 3000
static void on_usr1(int sig) {
    (void)sig;
}
static void child_sigaction_stays_in_child(void) {
    struct sigaction sa, old;
    int i;
    memset(&sa, 0, sizeof sa);
    sigemptyset(&sa.sa_mask);
    sa.sa_handler = on_usr1;
    if (sigaction(SIGUSR1, &sa, NULL) != 0) {
        fail("child", "sigaction(SIGUSR1)", 0);
        return;
    }
    for (i = 0; i < FORKS; i++) {
        pid_t pid = fork();
        int st;
        if (pid < 0) {
            fail("child", "fork failed", 0);
            return;
        }
        if (pid == 0) {
            struct sigaction ign;
            memset(&ign, 0, sizeof ign);
            sigemptyset(&ign.sa_mask);
            ign.sa_handler = SIG_IGN;
            if (sigaction(SIGUSR1, &ign, NULL) != 0 || sigaction(SIGUSR2, &ign, NULL) != 0) {
                _exit(7);
            }
            _exit(0);
        }
        if (waitpid(pid, &st, 0) != pid) {
            fail("child", "waitpid", 0);
            return;
        }
        if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            fail("child", "a fresh child's sigaction failed", st);
            return;
        }
        if (sigaction(SIGUSR1, NULL, &old) != 0 || old.sa_handler != on_usr1) {
            printf("[ FAIL ] sigexec: child: the parent's SIGUSR1 handler is gone after fork %d (now %s)\n", i,
                   old.sa_handler == SIG_IGN ? "ignored" : old.sa_handler == SIG_DFL ? "default" : "another handler");
            failed = 1;
            return;
        }
        if (sigaction(SIGUSR2, NULL, &old) != 0 || old.sa_handler != SIG_DFL) {
            printf("[ FAIL ] sigexec: child: the parent's SIGUSR2 is %s after fork %d\n",
                   old.sa_handler == SIG_IGN ? "ignored" : "caught", i);
            failed = 1;
            return;
        }
    }
}

/* What exec takes at most: the bytes of the arguments and the environment
 * together, NULs included (the kernel's MAX_EXEC_STRINGS, ARG_MAX). */
#define EXEC_MAX_BYTES (128 * 1024)
/* The short arguments of a full exec: with a pointer each, more than the
 * 256 KiB at the top of the stack that an exec maps beforehand. */
#define EXEC_SHORT_ARGS 20000
/* The argument that has this program look at the ones after it. */
#define EXEC_ARGS_MODE "exec-args"
/* The status of a child whose execv returned. */
#define EXEC_RETURNED 42

extern char **environ;

/* The bytes of the environment as an exec counts them. */
static size_t env_bytes(void) {
    size_t n = 0;
    char **e;
    for (e = environ; e != NULL && *e != NULL; e++) {
        n += strlen(*e) + 1;
    }
    return n;
}

/* Fork a child that execs `path` with as many bytes of arguments as exec
 * takes with this environment (after `mode`, when not NULL: EXEC_SHORT_ARGS
 * of one letter and a long one for the rest), and give its wait status:
 * EXEC_RETURNED when execv came back to it. */
static int exec_full(const char *path, const char *mode, int *st) {
    static char *args[EXEC_SHORT_ARGS + 4];
    static char one[] = "a";
    static char rest[EXEC_MAX_BYTES];
    size_t used = env_bytes() + strlen(path) + 1;
    pid_t pid;
    int n = 0;
    int i;
    args[n++] = (char *)path;
    if (mode != NULL) {
        args[n++] = (char *)mode;
        used += strlen(mode) + 1;
    }
    for (i = 0; i < EXEC_SHORT_ARGS; i++) {
        args[n++] = one;
        used += sizeof one;
    }
    if (used >= EXEC_MAX_BYTES) {
        return -1;
    }
    memset(rest, 'b', EXEC_MAX_BYTES - used - 1);
    rest[EXEC_MAX_BYTES - used - 1] = '\0';
    args[n++] = rest;
    args[n] = NULL;
    fflush(stdout);
    pid = fork();
    if (pid < 0) {
        return -1;
    }
    if (pid == 0) {
        execv(path, args);
        _exit(EXEC_RETURNED);
    }
    return waitpid(pid, st, 0) == pid ? 0 : -1;
}

/* What exec_full's child becomes with EXEC_ARGS_MODE: 0 when every
 * argument came through, as many bytes as an exec takes. */
static int exec_args(int argc, char **argv) {
    size_t bytes = env_bytes();
    int i;
    if (argc != EXEC_SHORT_ARGS + 3 || argv[argc] != NULL) {
        printf("[ FAIL ] sigexec: exec-args: %d arguments of %d\n", argc, EXEC_SHORT_ARGS + 3);
        return 1;
    }
    for (i = 0; i < argc; i++) {
        bytes += strlen(argv[i]) + 1;
        if (i >= 2 && i < argc - 1 && strcmp(argv[i], "a") != 0) {
            printf("[ FAIL ] sigexec: exec-args: argument %d is not the one passed\n", i);
            return 1;
        }
    }
    if (bytes != EXEC_MAX_BYTES || strspn(argv[argc - 1], "b") != strlen(argv[argc - 1])) {
        printf("[ FAIL ] sigexec: exec-args: %lu bytes of %d\n", (unsigned long)bytes, EXEC_MAX_BYTES);
        return 1;
    }
    return 0;
}

static int script_args(const char *self, const char *script) {
    int st = 0;
    if (exec_full(self, EXEC_ARGS_MODE, &st) != 0) {
        fail("script-args", "fork or wait failed", 0);
    } else if (!WIFEXITED(st) || WEXITSTATUS(st) != 0) {
        fail("script-args", "a program was not run with the arguments exec takes", st);
    } else if (exec_full(script, NULL, &st) != 0) {
        fail("script-args", "fork or wait failed", 0);
    } else if (!WIFEXITED(st) || WEXITSTATUS(st) != EXEC_RETURNED) {
        fail("script-args", "the exec of the script did not return to its caller", st);
    }
    if (failed) {
        return 1;
    }
    printf("[ OK ] sigexec script-args\n");
    return 0;
}

int main(int argc, char **argv) {
    struct sigaction sa, old;
    if (argc == 3 && strcmp(argv[1], "script-args") == 0) {
        return script_args(argv[0], argv[2]);
    }
    if (argc > 1 && strcmp(argv[1], EXEC_ARGS_MODE) == 0) {
        return exec_args(argc, argv);
    }
    memset(&sa, 0, sizeof sa);
    sigemptyset(&sa.sa_mask);
    /* What the program itself inherited (a shell's foreground child gets
     * the default): shown for the record, not judged. */
    if (sigaction(SIGINT, NULL, &old) == 0) {
        printf("sigexec: inherited SIGINT %s\n",
               old.sa_handler == SIG_IGN ? "ignored" : old.sa_handler == SIG_DFL ? "at its default" : "caught");
    }
    /* Like a shell: a handler on SIGINT while the jobs are forked. */
    sa.sa_handler = on_int;
    if (sigaction(SIGINT, &sa, NULL) != 0) {
        printf("[ FAIL ] sigexec: sigaction: %s\n", strerror(errno));
        return 1;
    }
    run_case("ign", 1, 1);
    run_case("dfl", -1, 0);
    /* The parent ignores SIGINT: fork and exec keep it ignored. */
    sa.sa_handler = SIG_IGN;
    if (sigaction(SIGINT, &sa, NULL) != 0) {
        printf("[ FAIL ] sigexec: sigaction(SIG_IGN): %s\n", strerror(errno));
        return 1;
    }
    run_case("inh", -1, 1);
    child_sigaction_stays_in_child();
    if (failed) {
        return 1;
    }
    printf("[ OK ] sigexec\n");
    return 0;
}
