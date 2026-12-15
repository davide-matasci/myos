#!/bin/sh
# Build LLVM's C++ runtimes against mlibc for the three arches, with
# LLVM's runtimes CMake: target/libcxx-<arch> holds include/c++/v1 (the
# headers, with this build's __config_site), lib/libc++.a (libc++abi
# merged in), libc++abi.a and libunwind.a. Static, with exceptions and
# RTTI (libunwind's DWARF unwinder finds the frames through mlibc's
# dl_iterate_phdr), threads on mlibc's pthreads. The C++ smoke against
# them is the mlibc smokes' (user/c-mlibc/cxx_smoke.cpp,
# /bin/etc/mlibc/cxx_smoke): a library port ships no program
# (docs/ports.md "Cache keys").
#
# mlibc is neither glibc nor musl, and the target is myos's bare triple
# (<arch>-unknown-none, as every mlibc program's), which libc++ knows no
# platform for. mlibc has the POSIX locale functions (newlocale,
# uselocale, the *_l family), which libc++ then calls as they are; it
# takes its own ctype table (_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE, in
# __config_site for every program) and pthreads for its threads
# (LIBCXX_HAS_PTHREAD_API). No time zone database (no tzdata in the
# image). Two changes to the source (libcxx-myos.myos.patch): libc++abi's
# __cxa_thread_atexit, the destructors of thread_local objects, is there
# for the systems it lists, and myos is one (mlibc has the
# __cxa_thread_atexit_impl it calls); and LLVM's config.guess, which the
# runtimes' CMake asks for the system it runs on, knows myos.
#
# On myos itself (scripts/self-host-toolchain.sh): for the arch it runs
# on, with the llvm app's clang and the cmake and samurai apps.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=toolchain/libcxx/versions.env
. "$HERE/versions.env"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_libcxx_is_current || myos_port_reuse libcxx; then
  echo "libc++ up to date"
  exit 0
fi

"$HERE/fetch.sh"
"$ROOT/toolchain/mlibc/build.sh"
myos_ensure_llvm_bin

SRC="$ROOT/target/libcxx-src"
# The myos patch, on the pristine checkout, once: a tree patched with
# another set is fetched again.
patches="$(cat "$HERE"/*.myos.patch | sha256sum | cut -d' ' -f1)"
if [ -f "$SRC/.myos-patched" ] && [ "$(cat "$SRC/.myos-patched")" != "$patches" ]; then
  rm -rf "$SRC"
  "$HERE/fetch.sh"
fi
if [ ! -f "$SRC/.myos-patched" ]; then
  for p in "$HERE"/*.myos.patch; do
    patch -d "$SRC" -p1 -s <"$p"
  done
  printf '%s' "$patches" >"$SRC/.myos-patched"
fi
# Absolute paths: CMake takes a bare tool name as relative to the build.
# llvm-ar from clang's own directory when it is not on PATH (Ubuntu's
# versioned LLVM, CI's image), for objects of every arch.
llvm_tool() (
  command -v "$1" 2>/dev/null && return
  d="$(dirname "$(readlink -f "$(command -v clang)")")" || d=/nowhere
  if [ -x "$d/$1" ]; then echo "$d/$1"; else command -v "$2"; fi
)
AR_BIN="$(llvm_tool llvm-ar ar)"
RANLIB_BIN="$(llvm_tool llvm-ranlib ranlib)"
CLANGXX="$(command -v clang++)"
# libc++ takes the two releases of clang before its own (its headers say
# so in every compile of an older one's).
if [ "$("$CLANGXX" -dumpversion | cut -d. -f1)" -lt 20 ]; then
  echo "error: libc++ ${LLVM_TAG#llvmorg-} needs clang 20 or later (README.md)" >&2
  exit 1
fi

build_arch() (
  arch="$1"
  build="$ROOT/target/libcxx-build-${arch}"
  prefix="$ROOT/target/libcxx-${arch}"
  # __myos__, which this compiler (the build machine's clang, for a bare
  # target) does not define and clang on myos does: libcxx-myos.myos.patch
  # asks for it.
  flags="$(myos_mlibc_hosted_cflags "$arch") -D_GNU_SOURCE -D__myos__"

  echo "==> libc++ ($arch, mlibc)"
  rm -rf "$build" "$prefix"
  mkdir -p "$build"
  # Try-compiles as static libraries: nothing links before the runtimes
  # exist. The runtimes' own C++ headers come first in each compile, the
  # flags give mlibc's and clang's after them. CMake's platform is Linux,
  # for its UNIX logic (libc++abi's __cxa_thread_atexit is built only
  # there); the compiler's target stays myos's, so no __linux__ code.
  cmake -G Ninja -S "$SRC/runtimes" -B "$build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$prefix" \
    -DCMAKE_SYSTEM_NAME=Linux \
    -DCMAKE_SYSTEM_PROCESSOR="$arch" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DCMAKE_C_COMPILER="$(command -v clang)" \
    -DCMAKE_CXX_COMPILER="$CLANGXX" \
    -DCMAKE_ASM_COMPILER="$(command -v clang)" \
    -DCMAKE_C_COMPILER_TARGET="${arch}-unknown-none" \
    -DCMAKE_CXX_COMPILER_TARGET="${arch}-unknown-none" \
    -DCMAKE_ASM_COMPILER_TARGET="${arch}-unknown-none" \
    -DCMAKE_AR="$AR_BIN" \
    -DCMAKE_RANLIB="$RANLIB_BIN" \
    -DCMAKE_C_FLAGS="$flags" \
    -DCMAKE_CXX_FLAGS="$flags" \
    -DCMAKE_ASM_FLAGS="$flags" \
    -DLLVM_ENABLE_RUNTIMES="libunwind;libcxxabi;libcxx" \
    -DLIBUNWIND_ENABLE_SHARED=OFF \
    -DLIBUNWIND_ENABLE_STATIC=ON \
    -DLIBUNWIND_USE_COMPILER_RT=ON \
    -DLIBUNWIND_INCLUDE_TESTS=OFF \
    -DLIBUNWIND_INCLUDE_DOCS=OFF \
    -DLIBCXXABI_ENABLE_SHARED=OFF \
    -DLIBCXXABI_ENABLE_STATIC=ON \
    -DLIBCXXABI_USE_LLVM_UNWINDER=ON \
    -DLIBCXXABI_ENABLE_STATIC_UNWINDER=ON \
    -DLIBCXXABI_USE_COMPILER_RT=ON \
    -DLIBCXXABI_HAS_PTHREAD_API=ON \
    -DLIBCXXABI_INCLUDE_TESTS=OFF \
    -DLIBCXX_ENABLE_SHARED=OFF \
    -DLIBCXX_ENABLE_STATIC=ON \
    -DLIBCXX_CXX_ABI=libcxxabi \
    -DLIBCXX_ENABLE_STATIC_ABI_LIBRARY=ON \
    -DLIBCXX_USE_COMPILER_RT=ON \
    -DLIBCXX_EXTRA_SITE_DEFINES=_LIBCPP_PROVIDES_DEFAULT_RUNE_TABLE \
    -DLIBCXX_HAS_PTHREAD_API=ON \
    -DLIBCXX_ENABLE_TIME_ZONE_DATABASE=OFF \
    -DLIBCXX_INCLUDE_BENCHMARKS=OFF \
    -DLIBCXX_INCLUDE_TESTS=OFF \
    -DLIBCXX_INCLUDE_DOCS=OFF \
    >"$build/cmake.log" 2>&1 || { tail -40 "$build/cmake.log" >&2; exit 1; }
  ninja -C "$build" install-unwind install-cxxabi install-cxx \
    >"$build/ninja.log" 2>&1 || { grep -m1 -B2 -A20 "error:" "$build/ninja.log" >&2 || tail -40 "$build/ninja.log" >&2; exit 1; }
  echo "libc++ -> $prefix"
)

for arch in $MYOS_LIBCXX_ARCHES; do
  build_arch "$arch"
done

myos_self_host || echo "$(myos_libcxx_version_hash)" >"$MYOS_LIBCXX_VERSION"
echo "libc++ build ok ($LLVM_TAG)"
