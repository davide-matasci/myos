#!/bin/sh
# Cross-compile LLVM, clang and lld for myos against mlibc and libc++
# (static), for the arches MYOS_LLVM_LIBS_ARCHES lists (all three by
# default), into target/llvm-libs-<arch>: the hours of the compiler's
# build, which packages/llvm links and packages in minutes.
#
#   dev                 LLVM's own libraries (lib/libLLVM*.a) and headers
#                       for myos, and bin/llvm-config, which describes them
#                       on the build machine (files/llvm-config): what
#                       packages/rustc links its compiler against, and the
#                       llvm-dev package
#   lib/clang/22        clang's own headers (its resource directory)
#   link                what the compiler's program is linked from beside
#                       dev/lib: the objects of LLVM's multicall driver and
#                       of its tools (obj/), clang's and lld's libraries
#                       (lib/), and `inputs`, the words of the link in
#                       their order, relative to target/llvm-libs-<arch>
#
# The compiler knows myos (llvm-myos.myos.patch): the `<arch>-unknown-myos`
# triple, a target that is the arch's generic ELF one with __myos__
# defined, and a driver toolchain that finds lib/mlibc and links a static
# PIE with ld.lld the way myos_libcxx_link does. Every backend a myos
# machine has is built in (X86, AArch64, RISC-V), so one compiler builds
# for the three.
#
# LLVM's table generators run on the build machine: its CMake builds them
# with the build machine's compiler (the NATIVE tree) beside the cross
# build. The build tree is kept until the build succeeds, so a failed run
# goes on where it stopped.
#
# What is compiled here is compiled against mlibc's and libc++'s headers,
# and a change to those ports is seldom one to what was read of them: the
# build keeps a requirement record (PORT_REQUIRES, docs/ports.md), and a
# run that finds the libraries built for other keys of the two asks it
# before it compiles anything.
#
# On myos itself (scripts/self-host-toolchain.sh, through
# packages/llvm/build.sh): for the arch it runs on, by the llvm app's
# clang and lld, with the cmake app and samurai; the table generators it
# builds are myos programs and run where they are built, so there is no
# NATIVE tree.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=packages/llvm-libs/port.env
. "$HERE/port.env" # PORT_LIBC: the libc myos_write_cross_cc links

if myos_llvm_libs_is_current; then
  echo "llvm-libs up to date"
  exit 0
fi

"$ROOT/toolchain/mlibc/build.sh"
"$ROOT/toolchain/libcxx/build.sh"

# The arches to compile: not the ones whose libraries, built for other
# keys of mlibc and libc++, still have what their build required of them.
todo=""
for arch in $MYOS_LLVM_LIBS_ARCHES; do
  if (MYOS_LLVM_LIBS_ARCHES="$arch" && myos_llvm_libs_is_current); then
    echo "llvm-libs ($arch) up to date"
  elif ! myos_requires_revalidate "llvm-libs:$arch"; then
    todo="$todo $arch"
  fi
done
if [ -z "$todo" ]; then
  exit 0
fi

"$HERE/fetch.sh"
myos_ensure_llvm_bin
# The binutils: newlib's tool wrappers, <triple>-ar and -strip, over
# LLVM's (as packages/glib).
"$ROOT/toolchain/newlib/tool-wrappers.sh"
export PATH="$ROOT/target/newlib-bin:$PATH"
for tool in cmake ninja python3 patch; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool not found (README.md)" >&2
    exit 1
  fi
done

T="$ROOT/target"
SRC="$T/llvm-src"

# The myos patches, on the pristine checkout; once per set of patches, so
# that a second run does not touch the sources (and rebuild everything).
patches="$(cat "$HERE"/*.myos.patch | sha256sum | cut -d' ' -f1)"
if [ -f "$SRC/.myos-patched" ] && [ "$(cat "$SRC/.myos-patched")" != "$patches" ]; then
  # Patched with another set: the pristine tree again.
  rm -rf "$SRC"
  "$HERE/fetch.sh"
fi
if [ ! -f "$SRC/.myos-patched" ]; then
  for p in "$HERE"/*.myos.patch; do
    patch -d "$SRC" -p1 -s <"$p"
  done
  printf '%s' "$patches" >"$SRC/.myos-patched"
fi

# A file of the build tree, kept in the outputs: a hard link where the
# file system has them (the tree goes once the build has succeeded). A
# link names a library more than once; two of one name it does not.
keep() {
  if [ -e "$2" ]; then
    if ! cmp -s "$1" "$2"; then
      echo "error: llvm-libs: two files of the program's link would be kept as $2" >&2
      exit 1
    fi
    return 0
  fi
  ln "$1" "$2" 2>/dev/null || cp "$1" "$2"
}

build_arch() (
  # The build tree is one level down: clang's headers are written to its
  # resource directory as the compiler will look for it, two levels above
  # its bin/ (CLANG_RESOURCE_DIR), which is then $work/lib/clang/22.
  arch="$1" out="$T/llvm-libs-$1" work="$T/llvm-build-$1" build="$T/llvm-build-$1/build" off=""
  mkdir -p "$build/tc"
  myos_requires_begin "llvm-libs:$arch" "$work"
  myos_write_cross_cc "$arch" "$build/tc/cc"
  myos_write_cross_cxx "$arch" "$build/tc/c++"
  # The links' response files (@file), spelled out for the cross driver,
  # which takes flags only on its command line. The words of the
  # program's link are kept (tc/driver-link): packages/llvm runs it again.
  cat >"$build/tc/link" <<'EOL'
#!/bin/sh
n=$#
set -f
for a in "$@"; do
  case "$a" in
    @*) set -- "$@" $(cat "${a#@}") ;;
    *) set -- "$@" "$a" ;;
  esac
done
shift "$n"
case " $* " in
  *" -o bin/llvm "*) printf '%s\n' "$@" >"${0%/*}/driver-link" ;;
esac
exec "$@"
EOL
  chmod +x "$build/tc/link"
  # "Linux" for CMake: a Unix with ELF. The compiler says what the system
  # is (__myos__, below), not __linux__.
  cat >"$build/tc/toolchain.cmake" <<EOT
set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR $arch)
set(CMAKE_C_COMPILER $build/tc/cc)
set(CMAKE_CXX_COMPILER $build/tc/c++)
set(CMAKE_AR $(command -v "${arch}-unknown-myos-ar"))
set(CMAKE_RANLIB $(command -v "${arch}-unknown-myos-ranlib"))
set(CMAKE_FIND_ROOT_PATH $T/mlibc-$arch)
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
set(CMAKE_FIND_LIBRARY_SUFFIXES .a)
set(CMAKE_C_LINKER_LAUNCHER $build/tc/link)
set(CMAKE_CXX_LINKER_LAUNCHER $build/tc/link)
EOT
  # On myos what is built runs: not a cross build, whatever the system's
  # name above says to CMake.
  if myos_self_host; then
    echo "set(CMAKE_CROSSCOMPILING FALSE)" >>"$build/tc/toolchain.cmake"
  fi
  # The driver's tools nothing on myos uses: the Mach-O, COFF and
  # WebAssembly ones, the profile and debug-info servers.
  for t in SANCOV LLVM_RC LLVM_PROFDATA LLVM_MT LLVM_ML LLVM_LIPO LLVM_LIBTOOL_DARWIN LLVM_IFS \
    LLVM_GSYMUTIL LLVM_DWP LLVM_DEBUGINFOD DSYMUTIL; do
    off="$off -DLLVM_TOOL_${t}_BUILD=OFF"
  done
  # __myos__, which this cross compiler (the build machine's clang, for a
  # bare target) does not define and the compiler being built does; and
  # <endian.h> first, for BYTE_ORDER, which LLVM looks for in a BSD's
  # <machine/endian.h> on a system it does not know.
  flags="-D__myos__ -include endian.h"
  # Built for size: the program is one static binary of every tool.
  # No sigaltstack on myos: LLVM's crash handlers run on the thread's stack.
  # clang's resource directory is /lib/clang/22 for /bin/custom/clang.
  # shellcheck disable=SC2086
  cmake -G Ninja -S "$SRC/llvm" -B "$build" \
    -DCMAKE_TOOLCHAIN_FILE="$build/tc/toolchain.cmake" -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" \
    -DLLVM_ENABLE_PROJECTS="clang;lld" -DLLVM_TARGETS_TO_BUILD="X86;AArch64;RISCV" \
    -DLLVM_HOST_TRIPLE="$arch-unknown-myos" -DLLVM_DEFAULT_TARGET_TRIPLE="$arch-unknown-myos" \
    -DLLVM_TOOL_LLVM_DRIVER_BUILD=ON $off -DCLANG_TOOL_CLANG_SCAN_DEPS_BUILD=OFF \
    -DCLANG_RESOURCE_DIR="../../lib/clang/22" \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_PLUGINS=OFF -DLLVM_ENABLE_BACKTRACES=OFF \
    -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF -DBUILD_SHARED_LIBS=OFF \
    -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_DOCS=OFF \
    -DLLVM_INCLUDE_UTILS=OFF -DLLVM_ENABLE_BINDINGS=OFF -DLLVM_ENABLE_OCAMLDOC=OFF \
    -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANG_ENABLE_ARCMT=OFF -DCLANG_PLUGIN_SUPPORT=OFF \
    -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF -DCLANG_BUILD_EXAMPLES=OFF \
    -DLLVM_ENABLE_PIC=ON -DLLVM_ENABLE_THREADS=ON -DHAVE_SIGALTSTACK=OFF \
    >"$build/cmake.log" 2>&1 || { tail -40 "$build/cmake.log" >&2; exit 1; }
  # The program (linked here as the build links it, for the words of its
  # link and to know that it links: packages/llvm's is the one that is
  # kept), and every library of LLVM itself, of which the program links
  # the ones its tools use: dev/ below.
  rm -f "$build/tc/driver-link" "$build/bin/llvm"
  # shellcheck disable=SC2046
  ninja -C "$build" -j"$(myos_nproc)" llvm-driver clang-resource-headers llvm-headers \
    $(ninja -C "$build" -t targets all | sed -n 's|^\(lib/libLLVM[^:]*\.a\):.*|\1|p') >"$build/ninja.log" 2>&1 \
    || { grep -n "error" "$build/ninja.log" | head -30 >&2 || true; tail -20 "$build/ninja.log" >&2; exit 1; }

  rm -rf "$out"
  mkdir -p "$out/lib/clang" "$out/link/lib"
  cp -r "$work/lib/clang/22" "$out/lib/clang/22"
  # LLVM's libraries and headers, and the tables its own llvm-config (a
  # myos program in a cross build) is compiled from, for files/llvm-config.
  mkdir -p "$out/dev/lib" "$out/dev/bin" "$out/dev/share/llvm-config"
  cp "$build"/lib/libLLVM*.a "$out/dev/lib/"
  cmake --install "$build" --component llvm-headers --prefix "$out/dev" >/dev/null
  cp "$build/tools/llvm-config/LibraryDependencies.inc" "$build/tools/llvm-config/BuildVariables.inc" \
    "$out/dev/share/llvm-config/"
  sed -n 's/^#define LLVM_VERSION_STRING "\(.*\)"/\1/p' "$build/include/llvm/Config/llvm-config.h" \
    >"$out/dev/share/llvm-config/version"
  cp "$HERE/files/llvm-config" "$out/dev/bin/llvm-config"
  chmod +x "$out/dev/bin/llvm-config"
  # What the program is linked from, and how: the link's objects and
  # libraries in their order, by where they are kept (LLVM's own
  # libraries are dev's), and its linker flags.
  if [ ! -s "$build/tc/driver-link" ]; then
    echo "error: llvm-libs: the build did not link bin/llvm (tc/link)" >&2
    exit 1
  fi
  while IFS= read -r word; do
    case "$word" in
      /*.[ao])
        echo "error: llvm-libs: the program links $word, from outside its build" >&2
        exit 1 ;;
      lib/libLLVM*.a) echo "dev/$word" ;;
      *.a)
        keep "$build/$word" "$out/link/lib/${word##*/}"
        echo "link/lib/${word##*/}" ;;
      *.o)
        mkdir -p "$out/link/obj/${word%/*}"
        keep "$build/$word" "$out/link/obj/$word"
        echo "link/obj/$word" ;;
      -Wl,*|-l*) echo "$word" ;;
    esac
  done <"$build/tc/driver-link" >"$out/link/inputs.tmp"
  for word in $(grep '^dev/' "$out/link/inputs.tmp"); do
    if [ ! -f "$out/$word" ]; then
      echo "error: llvm-libs: the program links $word, which dev/ lacks" >&2
      exit 1
    fi
  done
  mv "$out/link/inputs.tmp" "$out/link/inputs"
  myos_requires_record "llvm-libs:$arch" "$work"
  rm -rf "$work"
)

# A stamp each: CI builds one arch per job (PORT_ARCH_JOBS).
hash="$(myos_self_host || myos_llvm_libs_version_hash)"
for arch in $todo; do
  echo "==> llvm-libs ($arch-unknown-myos)"
  build_arch "$arch"
  myos_self_host || echo "$hash" >"$T/.myos-llvm-libs-$arch-version"
  echo "llvm-libs ($arch) -> $T/llvm-libs-$arch"
done
