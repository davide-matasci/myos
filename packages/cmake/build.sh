#!/bin/sh
# Cross-build CMake for myos against mlibc and libc++ (static), for the
# three arches, into target/cmake-<arch>:
#
#   bin/cmake           the program (/bin/custom/cmake in the app; not
#                       ctest nor cpack, which nothing on myos runs)
#   share/cmake-4.1     its modules and templates, where the program looks
#                       for them: beside its prefix (CMAKE_BIN_DIR is
#                       bin/custom, so the prefix of /bin/custom/cmake is /)
#
# Everything CMake links is its own bundled copy (libuv, libarchive, curl
# without TLS, expat, jsoncpp, zlib, ...): Utilities/ of its tree. The one
# that knows systems is libuv, which is built for myos as for the other
# POSIX systems it has no back end of their own for, on poll
# (cmake-myos.myos.patch; CMake_MYOS asks for it). The patch also gives
# CMake its platform file for myos, Modules/Platform/myos.cmake, the
# system `uname` names: static programs, the Unix paths.
#
# "Linux" for the CMake that configures this build: a Unix with ELF, as
# packages/llvm. The compiler says what the system is (__myos__).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/cmake/versions.env
. "$HERE/versions.env"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=packages/cmake/port.env
. "$HERE/port.env" # PORT_LIBC: the libc myos_write_cross_cc links

if myos_cmake_is_current || myos_port_reuse cmake; then
  echo "cmake up to date"
  exit 0
fi

T="$ROOT/target"
SRC="$T/cmake-src"
# The myos patch, on the pristine tree: a tree patched with another set is
# fetched again.
patches="$(cat "$HERE"/*.myos.patch | sha256sum | cut -d' ' -f1)"
if [ -f "$SRC/.myos-patched" ] && [ "$(cat "$SRC/.myos-patched")" != "$patches" ]; then
  rm -rf "$SRC" "$T/.cmake-src-version"
fi
"$HERE/fetch.sh"
if [ ! -f "$SRC/.myos-patched" ]; then
  for p in "$HERE"/*.myos.patch; do
    patch -d "$SRC" -p1 -s <"$p"
  done
  printf '%s' "$patches" >"$SRC/.myos-patched"
fi
"$ROOT/toolchain/mlibc/build.sh"
"$ROOT/toolchain/libcxx/build.sh"
myos_ensure_llvm_bin
# The binutils: newlib's tool wrappers, <triple>-ar and -strip, over
# LLVM's (as packages/llvm).
export PATH="$T/newlib-bin:$PATH"
for tool in cmake ninja; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool not found (README.md)" >&2
    exit 1
  fi
done

build_arch() (
  arch="$1" out="$T/cmake-$1" build="$T/cmake-build-$1"
  rm -rf "$build" "$out"
  mkdir -p "$build/tc"
  myos_write_cross_cc "$arch" "$build/tc/cc"
  myos_write_cross_cxx "$arch" "$build/tc/c++"
  # The links' response files (@file), spelled out for the cross driver,
  # which takes flags only on its command line.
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
exec "$@"
EOL
  chmod +x "$build/tc/link"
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
  # __myos__, which this cross compiler (the build machine's clang, for a
  # bare target) does not define and clang on myos does.
  flags="-D__myos__"
  cmake -G Ninja -S "$SRC" -B "$build" \
    -DCMAKE_TOOLCHAIN_FILE="$build/tc/toolchain.cmake" -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_C_FLAGS="$flags" -DCMAKE_CXX_FLAGS="$flags" -DCMake_MYOS=ON \
    -DCMAKE_BIN_DIR=bin/custom -DCMAKE_DATA_DIR="share/cmake-$CMAKE_SERIES" \
    -DCMAKE_USE_SYSTEM_LIBRARIES=OFF -DCMAKE_USE_OPENSSL=OFF -DCMake_ENABLE_DEBUGGER=OFF \
    -DBUILD_TESTING=OFF -DBUILD_CursesDialog=OFF -DBUILD_QtDialog=OFF -DBUILD_SHARED_LIBS=OFF \
    >"$build/cmake.log" 2>&1 || { tail -40 "$build/cmake.log" >&2; exit 1; }
  ninja -C "$build" -j"$(nproc)" cmake >"$build/ninja.log" 2>&1 \
    || { grep -n "error" "$build/ninja.log" | head -30 >&2 || true; tail -20 "$build/ninja.log" >&2; exit 1; }

  mkdir -p "$out/bin" "$out/share/cmake-$CMAKE_SERIES"
  cp "$build/bin/cmake" "$out/bin/cmake"
  "${arch}-unknown-myos-strip" -s "$out/bin/cmake"
  cp -r "$SRC/Modules" "$SRC/Templates" "$out/share/cmake-$CMAKE_SERIES/"
  rm -rf "$build"
  ls -lh "$out/bin/cmake"
)

for arch in x86_64 aarch64 riscv64; do
  echo "==> cmake ($arch-unknown-myos)"
  build_arch "$arch"
done

echo "$(myos_cmake_version_hash)" >"$MYOS_CMAKE_VERSION"
echo "cmake build ok ($CMAKE_VERSION)"
