#!/bin/sh
# Cross-build LLVM, clang and lld for myos against mlibc's and libc++'s
# headers, for the arches MYOS_LLVM_LIBS_ARCHES lists (all three by
# default), into target/llvm-libs-<arch>: everything of LLVM's compiler
# but the program, which packages/llvm links from it in minutes. The
# hours of compiling are here, and the libc is not in any of it (a
# library port, docs/ports.md "Cache keys"): a change to the libc's C
# links the program again and compiles nothing.
#
#   link                the link of the program, taken from CMake's own:
#                       args, the words of its command line after the
#                       compiler, one a line (`-o` and the program left
#                       out), and the objects and archives they name, at
#                       the paths they name them by; LLVM's own archives
#                       are named where they are, ../dev/lib
#   lib/clang/22        clang's own headers (its resource directory)
#   dev                 LLVM's own libraries (lib/libLLVM*.a) and headers
#                       for myos, and bin/llvm-config, which describes them
#                       on the build machine (files/llvm-config): what
#                       packages/rustc links its compiler against, and the
#                       llvm-dev package.
#
# The program CMake links here (clang, lld and the binutils in one:
# LLVM's multicall driver) is not kept: it is the proof that the link
# works, and what the link's words are read from (the linker launcher
# below writes them down).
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
# On myos itself (scripts/self-host-toolchain.sh): for the arch it runs
# on, by the compiler this builds again (the llvm app's clang and lld),
# with the cmake app and samurai; the table generators it builds are
# myos programs and run where they are built, so there is no NATIVE tree.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=packages/llvm-libs/port.env
. "$HERE/port.env" # PORT_LIBC: the libc myos_write_cross_cc links

if myos_llvm_libs_is_current; then
  echo "llvm libraries up to date"
  exit 0
fi

"$HERE/fetch.sh"
"$ROOT/toolchain/mlibc/build.sh"
"$ROOT/toolchain/libcxx/build.sh"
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

build_arch() (
  # The build tree is one level down: clang's headers are written to its
  # resource directory as the compiler will look for it, two levels above
  # its bin/ (CLANG_RESOURCE_DIR), which is then $work/lib/clang/22.
  arch="$1" out="$T/llvm-libs-$1" work="$T/llvm-build-$1" build="$T/llvm-build-$1/build" off=""
  mkdir -p "$build/tc"
  myos_write_cross_cc "$arch" "$build/tc/cc"
  myos_write_cross_cxx "$arch" "$build/tc/c++"
  # The links' response files (@file), spelled out for the cross driver,
  # which takes flags only on its command line. The words of the
  # program's link (`-o bin/llvm`) are written down beside it, one a line,
  # for the kit below.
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
prev=
for a in "$@"; do
  if [ "$prev" = -o ] && [ "$a" = bin/llvm ]; then
    printf '%s\n' "$@" >"$(dirname "$0")/llvm.link"
  fi
  prev="$a"
done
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
  # With the program, every library of LLVM itself (the program links the
  # ones its tools use): dev/ below. A tree whose program was linked
  # before its link was written down (a run of this script that stopped
  # after it) links it again.
  [ -s "$build/tc/llvm.link" ] || rm -f "$build/bin/llvm"
  # shellcheck disable=SC2046
  ninja -C "$build" -j"$(myos_nproc)" llvm-driver clang-resource-headers llvm-headers \
    $(ninja -C "$build" -t targets all | sed -n 's|^\(lib/libLLVM[^:]*\.a\):.*|\1|p') >"$build/ninja.log" 2>&1 \
    || { grep -n "error" "$build/ninja.log" | head -30 >&2 || true; tail -20 "$build/ninja.log" >&2; exit 1; }

  rm -rf "$out"
  mkdir -p "$out/link" "$out/lib/clang"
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
  link_kit "$build" "$out"
  rm -rf "$work"
)

# link_kit BUILD OUT: the program's link as CMake ran it in BUILD
# (tc/llvm.link, the launcher's record), for packages/llvm to run again
# in OUT/link with the libc of its day: OUT/link/args, its words after the
# compiler without `-o bin/llvm`, and every file they name, copied to the
# same path under OUT/link. LLVM's own archives are already in OUT/dev/lib:
# named there. The build tree's path is in none of it (the words name the
# files from the tree's top, where ninja runs the link), so the kit is the
# same bytes wherever it was built.
link_kit() (
  build="$1" kit="$2/link" first=1 skip=0 value=0
  [ -s "$build/tc/llvm.link" ] || { echo "error: the build did not link bin/llvm (no $build/tc/llvm.link)" >&2; exit 1; }
  : >"$kit/args"
  while IFS= read -r a; do
    if [ "$first" = 1 ]; then
      first=0 # The compiler: the cross driver of the link's own day.
      continue
    fi
    if [ "$skip" = 1 ]; then
      skip=0
      continue
    fi
    if [ "$value" = 1 ]; then
      # A flag's own word (`-include endian.h`): as it is.
      value=0
      printf '%s\n' "$a" >>"$kit/args"
      continue
    fi
    case "$a" in
      -o)
        skip=1
        continue ;;
      # The flags with a word of their own (the cross driver's list).
      -include|-isystem|-I|-D|-U|-x|-MF|-MT|-MQ|-Xlinker) value=1 ;;
      "$build"/*) a="${a#"$build"/}" ;;
    esac
    case "$a" in
      -*) ;;
      /*)
        echo "error: the link of bin/llvm names $a, outside the build tree" >&2
        exit 1 ;;
      lib/libLLVM*.a)
        [ -f "$2/dev/$a" ] || { echo "error: $a is not in $2/dev" >&2; exit 1; }
        a="../dev/$a" ;;
      *)
        [ -f "$build/$a" ] || { echo "error: the link of bin/llvm names $a, which is no file of the build" >&2; exit 1; }
        mkdir -p "$kit/$(dirname "$a")"
        cp "$build/$a" "$kit/$a" ;;
    esac
    # A flag that names the tree (-Wl,-rpath-link,<tree>/lib): the kit.
    case "$a" in
      -*"$build"*) a="$(printf '%s\n' "$a" | awk -v b="$build" '{ while ((i = index($0, b))) $0 = substr($0, 1, i - 1) "." substr($0, i + length(b)); print }')" ;;
    esac
    printf '%s\n' "$a" >>"$kit/args"
  done <"$build/tc/llvm.link"
)

# The arches MYOS_LLVM_LIBS_ARCHES lists, a stamp each: CI builds one per
# job (PORT_ARCH_JOBS).
hash="$(myos_self_host || myos_llvm_libs_version_hash)"
for arch in $MYOS_LLVM_LIBS_ARCHES; do
  if (MYOS_LLVM_LIBS_ARCHES="$arch" && myos_llvm_libs_is_current); then
    echo "llvm libraries ($arch) up to date"
    continue
  fi
  echo "==> llvm libraries ($arch-unknown-myos)"
  build_arch "$arch"
  myos_self_host || echo "$hash" >"$T/.myos-llvm-libs-$arch-version"
  echo "llvm libraries ($arch) -> $T/llvm-libs-$arch"
done
