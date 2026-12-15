#!/bin/sh
# Link and package LLVM's compiler for myos, for the arches
# MYOS_LLVM_ARCHES lists (all three by default), into target/llvm-<arch>:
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
# Nothing is compiled here: the objects and libraries of the program are
# the llvm-libs port's (packages/llvm-libs/build.sh, hours of compiling,
# cached apart), linked against mlibc and libc++ as they are now, in the
# order that port's build linked them (its link/inputs). So a change to
# the C library costs this script, minutes, and that port nothing as long
# as what it read of the library's headers is still there.
#
# On myos itself (scripts/self-host-toolchain.sh): for the arch it runs
# on, by the llvm app's clang and lld; llvm-libs is compiled there first.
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

link_arch() (
  arch="$1" libs="$T/llvm-libs-$1" out="$T/llvm-$1" tc="$T/llvm-link-$1"
  rm -rf "$out" "$tc"
  mkdir -p "$tc" "$out/bin" "$out/lib/clang" "$out/lib/mlibc/lib"
  myos_write_cross_cxx "$arch" "$tc/c++"
  # The words of the link are relative to the port's tree, and none holds
  # a space or a pattern.
  (
    cd "$libs"
    set -f
    # shellcheck disable=SC2046
    "$tc/c++" $(cat link/inputs) -o "$out/bin/llvm"
  )
  "${arch}-unknown-myos-strip" -s "$out/bin/llvm"
  cp -r "$libs/lib/clang/22" "$out/lib/clang/22"
  # The development tree: mlibc's and libc++'s, as their ports built them.
  cp -r "$T/mlibc-$arch/include" "$out/lib/mlibc/include"
  mkdir -p "$out/lib/mlibc/include/c++"
  cp -r "$T/libcxx-$arch/include/c++/v1" "$out/lib/mlibc/include/c++/v1"
  cp "$T/mlibc-$arch/lib/"*.o "$T/mlibc-$arch/lib/"*.a "$out/lib/mlibc/lib/"
  cp "$T/libcxx-$arch/lib/libc++.a" "$T/libcxx-$arch/lib/libunwind.a" "$out/lib/mlibc/lib/"
  rm -rf "$tc"
)

# The arches MYOS_LLVM_ARCHES lists, a stamp each: CI links one per job
# (PORT_ARCH_JOBS).
hash="$(myos_self_host || myos_llvm_version_hash)"
for arch in $MYOS_LLVM_ARCHES; do
  if (MYOS_LLVM_ARCHES="$arch" && myos_llvm_is_current); then
    echo "llvm ($arch) up to date"
    continue
  fi
  # (Current again when what changed is another arch's libraries.)
  if myos_requires_revalidate "llvm:$arch" relink; then
    continue
  fi
  echo "==> llvm ($arch-unknown-myos)"
  rm -f "$(myos_requires_stamp "llvm:$arch")"
  link_arch "$arch"
  myos_requires_record "llvm:$arch"
  myos_self_host || echo "$hash" >"$T/.myos-llvm-$arch-version"
  echo "llvm ($arch) -> $T/llvm-$arch"
done
