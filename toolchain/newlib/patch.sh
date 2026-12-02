#!/bin/sh
# Install the in-tree myos libgloss port into a fetched newlib source tree.
# NOTE: no `sed -i` here — GNU and BSD sed disagree about -i syntax and
# multiline a/i commands, which broke macOS builds ("extra characters at the
# end of d command"). All in-place edits go through patch_edit (python3).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
NEWLIB_SRC="${NEWLIB_SRC:-$ROOT/target/newlib-src}"
PORT="$ROOT/toolchain/newlib/libgloss/myos"

if [ ! -d "$NEWLIB_SRC/newlib" ]; then
  echo "newlib source missing at $NEWLIB_SRC (run toolchain/newlib/fetch.sh)" >&2
  exit 1
fi

echo "==> install myos libgloss port -> $NEWLIB_SRC/libgloss/myos"
rm -rf "$NEWLIB_SRC/libgloss/myos"
mkdir -p "$NEWLIB_SRC/libgloss/myos"
cp -a "$PORT"/. "$NEWLIB_SRC/libgloss/myos/"

patch_string_h_basename() (
  # tcc (non-GCC) does not define __GNUC__, so newlib's cdefs.h never defines
  # __ASMNAME. string.h's basename alias then expands to
  # `__asm__(__ASMNAME("__gnu_basename"))` with __ASMNAME unresolved, and tcc's
  # asm-label parser fails with "string constant expected" (seen compiling
  # os-test basic/pwd/setpwent). Guard the alias on __ASMNAME being defined.
  f="$NEWLIB_SRC/newlib/libc/include/string.h"
  if grep -q 'basename (const char \*) __asm__(__ASMNAME' "$f" \
     && ! grep -q 'basename-asmname-guard' "$f"; then
    python3 - "$f" <<'EOF'
import sys
f = sys.argv[1]
s = open(f).read()
old = '''#if __GNU_VISIBLE && !defined(basename)
# define basename basename
char\t*__nonnull ((1)) basename (const char *) __asm__(__ASMNAME("__gnu_basename"));
#endif'''
new = '''#if __GNU_VISIBLE && !defined(basename)
# define basename basename
/* basename-asmname-guard: only GCC defines __ASMNAME (via cdefs.h); plain
   compilers get the plain declaration. */
#ifdef __ASMNAME
char\t*__nonnull ((1)) basename (const char *) __asm__(__ASMNAME("__gnu_basename"));
#else
char\t*__nonnull ((1)) basename (const char *);
#endif
#endif'''
assert old in s, "string.h basename block not found"
open(f, 'w').write(s.replace(old, new, 1))
EOF
    echo "patched string.h: guard basename asm alias on __ASMNAME"
  fi
)

patch_edit_all() {
  # Replace EVERY occurrence (>=1 required). Args: file old new
  python3 - "$@" <<'PYEDIT'
import sys
path, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
assert old in s, f"{path}: pattern not found: {old[:60]!r}"
open(path, "w").write(s.replace(old, new))
PYEDIT
}

patch_edit() {
  # Portable in-place edit. Args: file old new count
  # python3 is a build prerequisite on every host (Linux CI + macOS).
  python3 - "$@" <<'PYEDIT'
import sys
path, old, new, count = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
s = open(path).read()
got = s.count(old)
assert got >= count, f"{path}: expected >= {count} occurrence(s) of {old[:60]!r}, found {got}"
if got > count:
    # Replace only the first `count` occurrences (e.g. configure.host has
    # several '  *)' catch-alls; only the first insertion point is wanted).
    parts = s.split(old)
    s = old.join(parts[:count]) + new + old.join(parts[count:])
    open(path, "w").write(s)
else:
    open(path, "w").write(s.replace(old, new))
PYEDIT
}

patch_config_sub() (
  f="$NEWLIB_SRC/config.sub"
  if grep -q 'midnightbsd\* | amdhsa\* | unleashed\* | emscripten\* | wasi\* \\' "$f" \
     && ! grep -q 'myos\*' "$f"; then
    patch_edit "$f" \
      'unleashed* | emscripten* | wasi* \' \
      'unleashed* | emscripten* | wasi* \
	     | myos* \' 1
    echo "patched config.sub for myos"
  fi
)

patch_configure_host() (
  f="$NEWLIB_SRC/newlib/configure.host"
  if grep -q '\*-\*-myos\*)' "$f"; then
    # mkdtemp is ENOSYS without it (libc/stdio/mktemp.c): `mktemp -d`.
    if grep -q -- '-DHAVE_FCNTL -DHAVE_RENAME"' "$f"; then
      patch_edit_all "$f" '-DHAVE_FCNTL -DHAVE_RENAME"' '-DHAVE_FCNTL -DHAVE_RENAME -DHAVE_MKDIR"'
      echo "patched newlib/configure.host myos: added HAVE_MKDIR"
      return
    fi
    if grep -q 'HAVE_FCNTL' "$f" && ! grep -q 'HAVE_RENAME' "$f"; then
      patch_edit "$f" '-DHAVE_FCNTL' '-DHAVE_FCNTL -DHAVE_RENAME -DHAVE_MKDIR' 1
      echo "patched newlib/configure.host myos: added HAVE_RENAME"
      return
    fi
    if ! grep -q 'HAVE_FCNTL' "$f"; then
      # Insert flags after syscall_dir=syscalls inside the myos arm.
      patch_edit "$f" 'syscall_dir=syscalls' \
        'syscall_dir=syscalls\
	newlib_cflags="${newlib_cflags} -DHAVE_FCNTL -DHAVE_RENAME -DHAVE_MKDIR"' 1
      echo "patched newlib/configure.host myos for HAVE_FCNTL HAVE_RENAME"
    fi
    return
  fi
  # configure.host has several case blocks; the old GNU sed inserted the
  # myos arm before EVERY '  *)' catch-all and CI depended on the arm in the
  # final (newlib_cflags / syscall_dir) block. Keep inserting before all of
  # them so every block handles myos like it did on Linux CI.
  patch_edit_all "$f" \
    '  *)' \
    '  *-*-myos*)\
	syscall_dir=syscalls\
	newlib_cflags="${newlib_cflags} -DHAVE_FCNTL -DHAVE_RENAME -DHAVE_MKDIR"\
	;;\
  *)'
  echo "patched newlib/configure.host for myos"
)

# <endian.h> shim: newlib ships <sys/endian.h> (htobe*/le*/bswap* macros +
# __bswap builtins via <machine/endian.h>) but no top-level <endian.h>, so
# os-test's endian/*.c fall back to the HOST /usr/include/endian.h and die on
# glibc's bits/wordsize.h. glibc/musl both expose <endian.h> as the primary
# header — provide the same (a real wrapper, no re-implementation).
install_endian_h() (
  f="$NEWLIB_SRC/newlib/libc/include/endian.h"
  if [ ! -f "$f" ]; then
    cat > "$f" <<'EOH'
/* myos: <endian.h> is the primary public header (glibc/musl convention).
 * newlib's implementations live in <sys/endian.h>. */
#ifndef _MYOS_ENDIAN_H_
#define _MYOS_ENDIAN_H_
#include <sys/endian.h>
#endif
EOH
    echo "installed endian.h shim (-> sys/endian.h)"
  fi
)

# regex.h uses off_t (regoff_t) without pulling in <sys/types.h>; standalone
# inclusion fails with "unknown type name off_t".
patch_regex_h() (
  f="$NEWLIB_SRC/newlib/libc/include/regex.h"
  if grep -q 'typedef off_t regoff_t' "$f" && ! grep -q 'regex-sys-types' "$f"; then
    patch_edit "$f" 'typedef off_t regoff_t;' \
'#include <sys/types.h> /* regex-sys-types: regoff_t needs off_t */
typedef off_t regoff_t;' 1
    echo "patched regex.h: include <sys/types.h>"
  fi
)

# POSIX sigsetjmp/siglongjmp: newlib gates the sigjmp_buf typedef + macros on
# (__CYGWIN__ || __rtems__) && __POSIX_VISIBLE. Enable them for myos targets
# too (kernel implements SYS_SIGPROCMASK; macros are the POSIX implementation).
patch_setjmp_h() (
  f="$NEWLIB_SRC/newlib/libc/include/machine/setjmp.h"
  if grep -q '#if (defined(__CYGWIN__) || defined(__rtems__)) && __POSIX_VISIBLE' "$f" \
     && ! grep -q 'setjmp-myos-posix' "$f"; then
    patch_edit "$f" \
      '#if (defined(__CYGWIN__) || defined(__rtems__)) && __POSIX_VISIBLE' \
      '#if __POSIX_VISIBLE /* setjmp-myos-posix: enable on every target; newlib gates this on CYGWIN/RTEMS but POSIX requires it everywhere */' 1
    echo "patched machine/setjmp.h: enable sigsetjmp/siglongjmp for myos"
  fi
  # features.h must be in scope for __POSIX_VISIBLE when <setjmp.h> is the
  # first include; sys/cdefs.h pulls it in but only via _ansi.h ordering.
  # Ensure visibility by including <sys/features.h> before the guarded block.
  if ! grep -q 'setjmp-features' "$f"; then
    patch_edit "$f" '/* POSIX sigsetjmp/siglongjmp macros */' \
'#include <sys/features.h> /* setjmp-features: __POSIX_VISIBLE must be defined */

/* POSIX sigsetjmp/siglongjmp macros */' 1
    echo "patched machine/setjmp.h: include <sys/features.h>"
  fi
  # jmp_buf must be as large as sigjmp_buf: code (os-test basic/setjmp/
  # siglongjmp, plenty of real programs) passes a plain jmp_buf to
  # sigsetjmp, as glibc/musl allow (there the two are the same type). With
  # newlib's shorter jmp_buf the savemask/sigmask words landed past the end
  # of the array, on whatever local the compiler put there (a `volatile bool`
  # on aarch64/riscv64), so siglongjmp(env, 0) restored the mask anyway.
  if ! grep -q 'setjmp-myos-sigjmp' "$f"; then
    patch_edit "$f" \
'#ifdef _JBLEN
#ifdef _JBTYPE
typedef	_JBTYPE jmp_buf[_JBLEN];
#else
typedef	int jmp_buf[_JBLEN];
#endif
#endif' \
'#ifdef _JBLEN
#include <sys/_sigset.h> /* setjmp-myos-sigjmp: jmp_buf sized like sigjmp_buf */
#ifdef _JBTYPE
typedef	_JBTYPE jmp_buf[_JBLEN+1+((sizeof (_JBTYPE) + sizeof (__sigset_t) - 1)
				  /sizeof (_JBTYPE))];
#else
typedef	int jmp_buf[_JBLEN+1+(sizeof (__sigset_t)/sizeof (int))];
#endif
#endif' 1
    echo "patched machine/setjmp.h: jmp_buf sized like sigjmp_buf"
  fi
)

# search.h (newlib) lacks lsearch/lfind/insque/remque + struct qelem that
# POSIX puts in <search.h>; os-test search/*.c need them. Declare them and
# implement in libgloss myos search.c.
patch_signal_h() (
  f="$NEWLIB_SRC/newlib/libc/include/sys/signal.h"
  # myos delivers caught signals in the kernel (kernel/src/signal.rs,
  # libgloss signal.c), so give its struct sigaction the POSIX shape:
  # sa_sigaction next to sa_handler, and the SA_* flags the kernel honours
  # (Linux values; SA_SIGINFO is newlib's). newlib only does this for RTEMS.
  if ! grep -q 'signal-myos-sa' "$f"; then
    patch_edit "$f" \
'#define SA_NOCLDSTOP 1  /* only value supported now for sa_flags */

typedef void (*_sig_func_ptr)(int);

struct sigaction 
{
	_sig_func_ptr sa_handler;
	sigset_t sa_mask;
	int sa_flags;
};' \
'#define SA_NOCLDSTOP 1  /* signal-myos-sa: flags below are kernel-delivered */
#define SA_RESTART   0x10000000 /* Restart syscalls interrupted by the handler */
#define SA_NODEFER   0x40000000 /* Do not block the signal in its own handler */
#define SA_RESETHAND 0x80000000 /* Reset to SIG_DFL on delivery */

typedef void (*_sig_func_ptr)(int);

#if defined(_POSIX_REALTIME_SIGNALS) || __POSIX_VISIBLE >= 199309
#define SA_SIGINFO   0x2  /* Handler takes (int, siginfo_t *, void *) */
#endif

struct sigaction 
{
	union {
	  _sig_func_ptr _handler;
#if defined(_POSIX_REALTIME_SIGNALS) || __POSIX_VISIBLE >= 199309
	  void (*_sigaction)(int, siginfo_t *, void *);
#endif
	} _signal_handlers;
	sigset_t sa_mask;
	int sa_flags;
};

#define sa_handler    _signal_handlers._handler
#if defined(_POSIX_REALTIME_SIGNALS) || __POSIX_VISIBLE >= 199309
#define sa_sigaction  _signal_handlers._sigaction
#endif' 1
    echo "patched sys/signal.h: sa_sigaction + SA_RESTART/SA_NODEFER/SA_RESETHAND/SA_SIGINFO"
  fi
  # SA_NOCLDWAIT: children of a process setting it on SIGCHLD leave no
  # zombie (the kernel reaps them). Not Linux's 2, newlib's SA_SIGINFO.
  if ! grep -q 'SA_NOCLDWAIT' "$f"; then
    patch_edit "$f" \
'#define SA_RESETHAND 0x80000000 /* Reset to SIG_DFL on delivery */' \
'#define SA_RESETHAND 0x80000000 /* Reset to SIG_DFL on delivery */
#define SA_NOCLDWAIT 0x20       /* SIGCHLD: no zombies, the kernel reaps */' 1
    echo "patched sys/signal.h: SA_NOCLDWAIT"
  fi
  # A fault's signal (kernel/src/signal.rs `on_fault`) says where in
  # si_addr, and why in si_code: POSIX's codes, at Linux's values (as
  # mlibc's myos header has them).
  if ! grep -q 'signal-myos-fault' "$f"; then
    patch_edit "$f" \
'  union sigval si_value;    /* Signal value */
} siginfo_t;' \
'  union sigval si_value;    /* Signal value */
  void         *si_addr;    /* signal-myos-fault: the faulting address */
} siginfo_t;

#define SI_KERNEL   0x80 /* Raised by the kernel (x86 #GP) */
#define ILL_ILLOPC  1    /* Illegal opcode */
#define ILL_ILLOPN  2    /* Illegal operand */
#define ILL_ILLADR  3    /* Illegal addressing mode */
#define ILL_ILLTRP  4    /* Illegal trap */
#define ILL_PRVOPC  5    /* Privileged opcode */
#define ILL_PRVREG  6    /* Privileged register */
#define ILL_COPROC  7    /* Coprocessor error */
#define ILL_BADSTK  8    /* Internal stack error */
#define FPE_INTDIV  1    /* Integer divide by zero */
#define FPE_INTOVF  2    /* Integer overflow */
#define FPE_FLTDIV  3    /* Floating-point divide by zero */
#define FPE_FLTOVF  4    /* Floating-point overflow */
#define FPE_FLTUND  5    /* Floating-point underflow */
#define FPE_FLTRES  6    /* Floating-point inexact result */
#define FPE_FLTINV  7    /* Invalid floating-point operation */
#define FPE_FLTSUB  8    /* Subscript out of range */
#define SEGV_MAPERR 1    /* Address not mapped */
#define SEGV_ACCERR 2    /* Invalid permissions for the mapping */
#define BUS_ADRALN  1    /* Invalid address alignment */
#define BUS_ADRERR  2    /* Nonexistent physical address */
#define BUS_OBJERR  3    /* Object-specific hardware error */
#define TRAP_BRKPT  1    /* Process breakpoint */
#define TRAP_TRACE  2    /* Process trace trap */' 1
    echo "patched sys/signal.h: si_addr + the fault si_codes"
  fi
  # Who sent a signal (kernel/src/signal.rs: the frame's fourth siginfo
  # word): its process and user, 0 for the kernel's own.
  if ! grep -q 'signal-myos-sender' "$f"; then
    patch_edit "$f" \
'  void         *si_addr;    /* signal-myos-fault: the faulting address */' \
'  void         *si_addr;    /* signal-myos-fault: the faulting address */
  pid_t         si_pid;     /* signal-myos-sender: the sending process */
  uid_t         si_uid;     /* Its user */' 1
    echo "patched sys/signal.h: si_pid + si_uid"
  fi
)

patch_search_h() (
  f="$NEWLIB_SRC/newlib/libc/include/search.h"
  if ! grep -q 'search-lsearch-qelem' "$f"; then
    patch_edit "$f" '__END_DECLS' \
'/* search-lsearch-qelem: POSIX lsearch/lfind/insque/remque (libgloss myos). */
struct qelem {
	struct qelem *q_forw;
	struct qelem *q_back;
	char *q_data;
};

void	insque(void *, void *);
void	remque(void *);
void	*lfind(const void *, const void *, size_t *, size_t,
	    int (*)(const void *, const void *));
void	*lsearch(const void *, void *, size_t *, size_t,
	    int (*)(const void *, const void *));

__END_DECLS' 1
    echo "patched search.h: qelem + lsearch/insque declarations"
  fi
)

patch_stat_h() (
  # newlib defines futimens/utimensat's UTIME_NOW and UTIME_OMIT for Cygwin
  # and RTEMS only; myos implements both calls (libgloss posix_stubs.c).
  f="$NEWLIB_SRC/newlib/libc/include/sys/stat.h"
  if ! grep -q 'stat-utime-myos' "$f"; then
    patch_edit "$f" \
'#if defined(__CYGWIN__) || defined(__rtems__)
/* Special tv_nsec values for futimens(2) and utimensat(2). */' \
'#if defined(__CYGWIN__) || defined(__rtems__) || 1 /* stat-utime-myos */
/* Special tv_nsec values for futimens(2) and utimensat(2). */' 1
    echo "patched sys/stat.h: UTIME_NOW and UTIME_OMIT"
  fi
)

patch_config_sub
patch_configure_host
patch_stat_h
patch_string_h_basename
install_endian_h
patch_search_h
patch_regex_h
patch_setjmp_h
patch_signal_h

echo "myos newlib patches applied"


# x86_64 newlib longjmp(env, 0) must make setjmp return 1 (POSIX). Upstream
# setjmp.S just moves rsi→rax, so longjmp(buf, 0) looks like a first setjmp
# return — os-test basic/setjmp/longjmp and the savemask=0 half of siglongjmp
# fail. aarch64 (cinc) and riscv (seqz+add) already handle this.
patch_x86_longjmp_val0() (
  f="$NEWLIB_SRC/newlib/libc/machine/x86_64/setjmp.S"
  if [ -f "$f" ] && ! grep -q 'longjmp-myos-val0' "$f"; then
    python3 - "$f" <<'PYLJ'
import sys
f = sys.argv[1]
s = open(f).read()
old = """SYM (longjmp):
  movq    rsi, rax        /* Return value */

  movq     8 (rdi), rbp"""
new = """SYM (longjmp):
  movq    rsi, rax        /* Return value */
  /* longjmp-myos-val0: POSIX — longjmp(env, 0) makes setjmp return 1 */
  testq   rax, rax
  jnz     .Lmyos_lj_ok
  movq    $1, rax
.Lmyos_lj_ok:

  movq     8 (rdi), rbp"""
assert old in s, f"{f}: longjmp prolog not found"
open(f, "w").write(s.replace(old, new, 1))
PYLJ
    echo "patched x86_64 setjmp.S: longjmp(env,0) -> setjmp returns 1"
  fi
)

# tmpfile (newlib) unlinks immediately; the myos kernel drops tmpfs content
# with the last name, so later writes on the fd fail (stdio/fflush: EIO).
# POSIX only requires the file be discarded at program termination: defer the
# unlink to atexit (myos-tmpfile-defer).
patch_tmpfile () (
  f="$NEWLIB_SRC/newlib/libc/stdio/tmpfile.c"
  if ! grep -q 'myos-tmpfile-defer' "$f"; then
    python3 - "$f" <<'PYTMPFILE'
import sys
f = sys.argv[1]
s = open(f).read()
anchor = "FILE *\n_tmpfile_r (struct _reent *ptr)"
prelude = """/* myos-tmpfile-defer: keep the name until program exit; the kernel
 * drops tmpfs content when the last link disappears, which breaks later
 * writes on the tmpfile fd. POSIX requires discard at termination only. */
#include <stdlib.h>
static char myos_tmpfile_keep[L_tmpnam];
static void myos_tmpfile_unlink (void) { remove (myos_tmpfile_keep); }

FILE *
_tmpfile_r (struct _reent *ptr)"""
assert anchor in s, f"{f}: _tmpfile_r anchor not found"
s = s.replace(anchor, prelude, 1)
old = "  (void) _remove_r (ptr, f);"
new = """  {
    size_t k = 0;
    while (f[k] != '\0' && k < sizeof (myos_tmpfile_keep) - 1) {
      myos_tmpfile_keep[k] = f[k];
      k++;
    }
    myos_tmpfile_keep[k] = '\0';
    atexit (myos_tmpfile_unlink);
  }"""
assert old in s, f"{f}: _remove_r line not found"
s = s.replace(old, new, 1)
open(f, "w").write(s)
PYTMPFILE
    echo "patched tmpfile.c: defer unlink to exit (myos-tmpfile-defer)"
  fi
)

patch_valist() {
  # tcc does not define __GNUC__, so newlib's stdio.h / wchar.h fall back to
  # '#define __VALIST char*'. But our tcc provides a GCC-compatible va_list
  # (struct __va_list_tag[1] from tccdefs.h), so the fallback type is wrong:
  # every vfprintf/vfwprintf-style call warns "assignment from incompatible
  # pointer type". Always use __gnuc_va_list, which both tcc's stdarg.h and
  # GNU/clang stdarg.h define consistently.
  for f in "$NEWLIB_SRC/newlib/libc/include/stdio.h" \
           "$NEWLIB_SRC/newlib/libc/include/wchar.h"; do
    grep -q '#define __VALIST char\*' "$f" || continue
    python3 - "$f" <<'PYVALIST'
import sys
f = sys.argv[1]
s = open(f).read()
old = """#ifndef __VALIST
#ifdef __GNUC__
#define __VALIST __gnuc_va_list
#else
#define __VALIST char*
#endif
#endif"""
new = """#ifndef __VALIST
#define __VALIST __gnuc_va_list
#endif"""
assert old in s, f"{f}: __VALIST block not found"
open(f, "w").write(s.replace(old, new, 1))
PYVALIST
    echo "patched $(basename "$f"): __VALIST always __gnuc_va_list (tcc has no __GNUC__)"
  done
}

# newlib's fcntl takes an int third argument ("only called from fdopen"),
# which cuts the struct flock pointer of F_GETLK/F_SETLK/F_SETLKW in half on
# a 64-bit target. Make it variadic, as <fcntl.h> declares it, and hand the
# full word to libgloss's _fcntl (posix_stubs.c), which narrows it again for
# the int commands (myos-fcntl-long).
patch_fcntl_arg() (
  f="$NEWLIB_SRC/newlib/libc/syscalls/sysfcntl.c"
  if ! grep -q 'myos-fcntl-long' "$f"; then
    python3 - "$f" <<'PYFCNTL'
import sys
f = sys.argv[1]
s = open(f).read()
old = """int
fcntl (int fd,
     int flag,
     int arg)
{
#ifdef HAVE_FCNTL
  return _fcntl_r (_REENT, fd, flag, arg);"""
new = """#include <stdarg.h>
extern int _fcntl (int, int, long);

int
fcntl (int fd,
     int flag,
     ...)
{
#ifdef HAVE_FCNTL
  /* myos-fcntl-long: the argument may be a pointer. */
  va_list ap;
  long arg;
  va_start (ap, flag);
  arg = va_arg (ap, long);
  va_end (ap);
  return _fcntl (fd, flag, arg);"""
assert old in s, f"{f}: fcntl definition not found"
open(f, "w").write(s.replace(old, new, 1))
PYFCNTL
    echo "patched sysfcntl.c: fcntl passes a full-width argument (myos-fcntl-long)"
  fi
)

patch_strtold_binary128() (
  # strtold (and strtold_l, wcstold) parse through _strtorx_l, which packs
  # the x87 80-bit format whatever long double is. aarch64's and riscv64's
  # long double is IEEE binary128, where those bytes read as garbage (NaN
  # for "2.5e2"). With a 113-bit mantissa, parse at that precision and pack
  # binary128 instead (myos-strtold-binary128).
  f="$NEWLIB_SRC/newlib/libc/stdlib/strtorx.c"
  if ! grep -q 'myos-strtold-binary128' "$f"; then
    python3 - "$f" <<'PYSTRTOLD'
import sys
f = sys.argv[1]
s = open(f).read()
old = """	k = _strtodg_l(p, s, sp, fpi, &exp, bits, loc);
	ULtox((__UShort*)L, bits, exp, k);
	return k;
	}"""
new = """	k = _strtodg_l(p, s, sp, fpi, &exp, bits, loc);
	ULtox((__UShort*)L, bits, exp, k);
	return k;
	}
#endif /* __LDBL_MANT_DIG__ != 113 */"""
assert old in s, f"{f}: _strtorx_l body not found"
s = s.replace(old, new, 1)
old = """ void
#ifdef KR_headers
ULtox(L, bits, exp, k)"""
new = """#if __LDBL_MANT_DIG__ == 113
/* myos-strtold-binary128: long double is IEEE binary128 (aarch64,
   riscv64): the 113-bit significand from _strtodg_l (bits[], least
   significant word first, its value bits * 2^exp) packed with a 15-bit
   exponent, the integer bit implied. */
 static void
ULtoQ(__ULong *L, __ULong *bits, Long exp, int k)
{
	/* L's words, least significant first (little-endian targets) */
	switch(k & STRTOG_Retmask) {
	  case STRTOG_NoNumber:
	  case STRTOG_Zero:
		L[0] = L[1] = L[2] = L[3] = 0;
		break;

	  case STRTOG_Denormal:
		L[0] = bits[0];
		L[1] = bits[1];
		L[2] = bits[2];
		L[3] = bits[3];
		break;

	  case STRTOG_Normal:
	  case STRTOG_NaNbits:
		L[0] = bits[0];
		L[1] = bits[1];
		L[2] = bits[2];
		L[3] = (bits[3] & ~0x10000) | (__ULong)(exp + 0x3fff + 112) << 16;
		break;

	  case STRTOG_Infinite:
		L[0] = L[1] = L[2] = 0;
		L[3] = 0x7fff0000;
		break;

	  case STRTOG_NaN:
		L[0] = L[1] = L[2] = 0;
		L[3] = 0x7fff8000;
	  }
	if (k & STRTOG_Neg)
		L[3] |= 0x80000000;
}

 int
_strtorx_l(struct _reent *p, const char *s, char **sp, int rounding, void *L,
	   locale_t loc)
{
	static FPI fpi0 = { 113, 1-16383-113+1, 32766 - 16383 - 113 + 1, 1, SI };
	FPI *fpi, fpi1;
	__ULong bits[4];
	Long exp;
	int k;

	fpi = &fpi0;
	if (rounding != FPI_Round_near) {
		fpi1 = fpi0;
		fpi1.rounding = rounding;
		fpi = &fpi1;
		}
	k = _strtodg_l(p, s, sp, fpi, &exp, bits, loc);
	ULtoQ((__ULong*)L, bits, exp, k);
	return k;
	}
#else
 void
#ifdef KR_headers
ULtox(L, bits, exp, k)"""
assert old in s, f"{f}: ULtox not found"
s = s.replace(old, new, 1)
open(f, "w").write(s)
PYSTRTOLD
    echo "patched strtorx.c: strtold packs binary128 (myos-strtold-binary128)"
  fi
)

# riscv64's feraiseexcept returned 1 after raising the flags it was asked
# for (`return (excepts != 0)`); POSIX says 0 when they were raised, which
# the D extension always does (os-test's basic/fenv/feraiseexcept).
patch_riscv_feraiseexcept() (
  f="$NEWLIB_SRC/newlib/libm/machine/riscv/feraiseexcept.c"
  if [ -f "$f" ] && ! grep -q 'feraiseexcept-myos' "$f"; then
    patch_edit "$f" '  return (excepts != 0);' '  return 0; /* feraiseexcept-myos: raised, as POSIX wants */' 1
    echo "patched riscv feraiseexcept.c: 0 when raised (feraiseexcept-myos)"
  fi
)

patch_valist
patch_fcntl_arg
patch_tmpfile
patch_x86_longjmp_val0
patch_strtold_binary128
patch_riscv_feraiseexcept
