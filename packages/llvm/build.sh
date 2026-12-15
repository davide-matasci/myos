#!/bin/sh
# Link LLVM's compiler for myos against mlibc and libc++ (static), for the
# arches MYOS_LLVM_ARCHES lists (all three by default), into
# target/llvm-<arch>:
#
#   bin/llvm            clang, lld and the binutils in one program (LLVM's
#                       multicall driver: the tool is the name it runs as)
#   lib/clang/22        clang's own headers (its resource directory)
#   lib/mlibc           what a myos program is built against: include/
#                       (mlibc's headers, libc++'s in c++/v1) and lib/
#                       (crt0.o, libc.a and its companions, the compiler
#                       builtins, libc++.a, libunwind.a), from the mlibc
#                       and libcxx ports
#
# Nothing is compiled here: the objects and archives are packages/llvm-libs'
# (target/llvm-libs-<arch>/link, hours of compiling), and the link is the
# one CMake ran there, word for word (link/args), with the libc and the
# C++ runtimes as they are now. So a change to the libc's C is this
# script again, minutes, and the same program a build from nothing would
# make (docs/ports.md "Cache keys").
#
# On myos itself (scripts/self-host-toolchain.sh): for the arch it runs
# on, the libraries built there first, by the same script as here.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=packages/llvm/port.env
. "$HERE/port.env" # PORT_LIBC: the libc myos_write_cross_cxx links

if myos_llvm_is_current; then
  echo "llvm up to date"
  exit 0
fi

"$ROOT/toolchain/mlibc/build.sh"
"$ROOT/toolchain/libcxx/build.sh"
MYOS_LLVM_LIBS_ARCHES="$MYOS_LLVM_ARCHES" "$ROOT/packages/llvm-libs/build.sh"
myos_ensure_llvm_bin
# The binutils: newlib's tool wrappers, <triple>-strip, over LLVM's (as
# packages/glib).
"$ROOT/toolchain/newlib/tool-wrappers.sh"
export PATH="$ROOT/target/newlib-bin:$PATH"

T="$ROOT/target"

build_arch() (
  arch="$1" libs="$T/llvm-libs-$1" out="$T/llvm-$1" work="$T/llvm-link-$1"
  rm -rf "$work" "$out"
  mkdir -p "$work" "$out/bin" "$out/lib/clang" "$out/lib/mlibc/lib"
  # The link, as the libraries' build ran it: its words after the
  # compiler, which is the cross driver of today's libc and C++ runtimes.
  myos_write_cross_cxx "$arch" "$work/c++"
  set --
  while IFS= read -r a; do
    set -- "$@" "$a"
  done <"$libs/link/args"
  (cd "$libs/link" && "$work/c++" "$@" -o "$work/llvm") \
    || { echo "error: the link of llvm ($arch) failed" >&2; exit 1; }
  cp "$work/llvm" "$out/bin/llvm"
  "${arch}-unknown-myos-strip" -s "$out/bin/llvm"
  cp -r "$libs/lib/clang/22" "$out/lib/clang/22"
  # The development tree: mlibc's and libc++'s, as their ports built them.
  cp -r "$T/mlibc-$arch/include" "$out/lib/mlibc/include"
  mkdir -p "$out/lib/mlibc/include/c++"
  cp -r "$T/libcxx-$arch/include/c++/v1" "$out/lib/mlibc/include/c++/v1"
  cp "$T/mlibc-$arch/lib/"*.o "$T/mlibc-$arch/lib/"*.a "$out/lib/mlibc/lib/"
  cp "$T/libcxx-$arch/lib/libc++.a" "$T/libcxx-$arch/lib/libunwind.a" "$out/lib/mlibc/lib/"
  rm -rf "$work"
)

for arch in $MYOS_LLVM_ARCHES; do
  echo "==> llvm ($arch-unknown-myos)"
  build_arch "$arch"
  echo "llvm ($arch) -> $T/llvm-$arch"
done
myos_self_host || myos_llvm_version_hash >"$MYOS_LLVM_VERSION"
