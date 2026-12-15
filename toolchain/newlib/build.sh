#!/bin/sh
# Cross-build newlib libc + myos libgloss for x86_64 and AArch64.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_newlib_is_current || myos_port_reuse newlib; then
  echo "newlib + libgloss up to date"
  exit 0
fi

# On myos (scripts/self-host.sh) the source is the tree's, the myos-src
# package's: fetched and patched where the package was built.
if myos_self_host; then
  [ -f "$ROOT/target/newlib-src/libgloss/myos/hooks.c" ] \
    || { echo "error: no patched newlib at target/newlib-src (the myos-src package's tree has it)" >&2; exit 1; }
else
  "$ROOT/toolchain/newlib/fetch.sh"
  "$ROOT/toolchain/newlib/patch.sh"
fi
"$ROOT/toolchain/newlib/tool-wrappers.sh"

export PATH="$ROOT/target/newlib-bin:$PATH"

# HAVE_FCNTL: libc fcntl() must call _fcntl (libgloss), not return ENOSYS
# (oksh savefd / F_DUPFD). HAVE_RENAME: libc rename() must call _rename
# (SYS_RENAME), not link+unlink — myos has no hard links, and the fallback
# broke git init's commit_lock_file. Also set via configure.host; CFLAGS is
# reliable.
# --enable-newlib-io-c99-formats: printf and scanf take C99's z, j, t and
# hh length modifiers (sbase wc and cksum print with %zu).
# SIGNAL_PROVIDED: newlib's userspace signal()/raise() emulation is replaced
# by kernel delivery (libgloss signal.c); raise() becomes kill(getpid(), sig).
# Threads (libgloss pthread.c, docs/threads.md): __DYNAMIC_REENT__ makes
# errno and stdio reach their state through __getreent(), which
# GETREENT_PROVIDED leaves to libgloss (each thread's own struct _reent);
# --enable-newlib-retargetable-locking makes malloc, stdio, atexit, the
# environment and tz lock through libgloss's __retarget_lock_* functions.
TARGET_CFLAGS="-ffreestanding -fPIC -O2 -DHAVE_FCNTL -DHAVE_RENAME -DSIGNAL_PROVIDED -D__DYNAMIC_REENT__ -DGETREENT_PROVIDED"
# Constructors and destructors (crt0 runs __libc_init_array and registers
# __libc_fini_array): clang emits .init_array and .fini_array, which ld.lld
# and tcc's linker bound with __init_array_start and friends. newlib's own
# check for that reads an object with ${triple}-readelf, which there is
# none of, so it is answered here; the target configure, which make runs,
# inherits it.
export newlib_cv_initfinit_array=yes
# On myos configure's search for a sed and a grep that take long lines
# ends with none: it compares their output with diff, which myos has not.
# The ones there are take them.
if myos_self_host; then
  ac_cv_path_SED="$(command -v sed)"
  ac_cv_path_GREP="$(command -v grep)"
  export ac_cv_path_SED ac_cv_path_GREP
  export ac_cv_path_EGREP="$ac_cv_path_GREP -E" ac_cv_path_FGREP="$ac_cv_path_GREP -F"
fi

build_one() (
  arch="$1"
  triple="${arch}-unknown-myos"
  build="$ROOT/target/newlib-build-${arch}"
  prefix="$ROOT/target/newlib-${arch}"

  echo "==> newlib libc ($triple) [HAVE_FCNTL HAVE_RENAME]"
  rm -rf "$build"
  mkdir -p "$build"
  cd "$build"

  # When build and host differ (a macOS build machine: the host is forced
  # to Linux above), configure ignores the *_FOR_TARGET tools given below
  # and asks the target compiler for them; Apple clang answers with Xcode's
  # Mach-O ar and ranlib, which break on ELF archives. Its cached answers
  # are set to the wrappers instead (this function's argument list).
  set --
  for tool in ar as ld nm objdump ranlib strip; do
    set -- "$@" "ac_cv_path_$(echo "$tool" | tr a-z A-Z)_FOR_TARGET=$ROOT/target/newlib-bin/${triple}-${tool}"
  done

  # What the build runs on is never guessed (config.guess): on myos it
  # knows no such system, and the libraries are the target's either way.
  if myos_self_host; then
    set -- "$@" "--build=${arch}-pc-linux-gnu" "--host=${arch}-pc-linux-gnu"
  else
    set -- "$@" --host=x86_64-pc-linux-gnu
  fi

  "$ROOT/target/newlib-src/configure" \
    --target="$triple" \
    --prefix="$prefix" \
    --disable-multilib \
    --enable-newlib-io-c99-formats \
    --enable-newlib-retargetable-locking \
    CC="${CC:-clang}" \
    CXX="${CXX:-clang++}" \
    CC_FOR_TARGET="${triple}-cc" \
    CXX_FOR_TARGET="${triple}-c++" \
    AS_FOR_TARGET="${triple}-as" \
    LD_FOR_TARGET="${triple}-ld" \
    AR_FOR_TARGET="${triple}-ar" \
    RANLIB_FOR_TARGET="${triple}-ranlib" \
    NM_FOR_TARGET="${triple}-nm" \
    CFLAGS_FOR_TARGET="$TARGET_CFLAGS" \
    CXXFLAGS_FOR_TARGET="$TARGET_CFLAGS" \
    "$@"

  # Portable core count: nproc is GNU coreutils and absent on macOS.
  jobs="$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)"
  make -j"$jobs" all-target-newlib
  make install-target-newlib
  # libgloss defines the locks (pthread.c); libc's single-threaded defaults
  # would otherwise be linked first and clash with them.
  "${triple}-ar" d "$prefix/${triple}/lib/libc.a" libc_a-lock.o
  "$ROOT/toolchain/newlib/build-libgloss.sh" "$arch" "$prefix"
  echo "newlib + libgloss -> $prefix"
)

# On myos, for the arch it runs on.
if myos_self_host; then
  build_one "$(uname -m)"
  exit 0
fi
build_one x86_64
build_one aarch64
build_one riscv64

echo "$(myos_newlib_version_hash)" >"$MYOS_NEWLIB_VERSION"
