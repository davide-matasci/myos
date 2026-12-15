#!/bin/sh
# Cross-build mlibc for x86_64, aarch64 and riscv64 with clang: libc.a, the
# crt objects and the headers go to target/mlibc-<arch> (lib/, include/),
# the sysroot a program is compiled and linked against (docs/mlibc.md), and
# the dynamic linker with the shared libc to shared/ (ld.so, libc.so and
# the empty libm.so and its like: what a program that opts into shared
# objects links and the image carries in /lib). Apart from lib/, where a
# plain -lc must go on finding the archive.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_mlibc_is_current || myos_port_reuse mlibc; then
  echo "mlibc up to date"
  exit 0
fi

for tool in meson ninja; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool not found: apt install meson ninja-build (README.md); on myos the meson app" >&2
    exit 1
  fi
done
myos_ensure_llvm_bin
AR_BIN="$(command -v llvm-ar 2>/dev/null || echo ar)"
STRIP_BIN="$(command -v llvm-strip 2>/dev/null || echo strip)"

# On myos (scripts/self-host.sh) the source is the myos-src package's,
# fetched and patched where the package was built.
if ! myos_self_host; then
  "$HERE/fetch.sh"
  "$HERE/patch.sh"
fi
SRC="$ROOT/target/mlibc-src"
CRT="$ROOT/target/mlibc-compiler-rt"

# mlibc is C++23: clang 19 or later (the CI image's; a host whose clang is
# older may have a versioned one beside it).
CLANG=""
for c in clang clang-21 clang-20 clang-19; do
  if command -v "$c" >/dev/null 2>&1 && [ "$("$c" -dumpversion | cut -d. -f1)" -ge 19 ]; then
    CLANG="$c"
    break
  fi
done
if [ -z "$CLANG" ]; then
  echo "error: mlibc needs clang 19 or later (C++23); none found" >&2
  exit 1
fi
CLANGXX="clang++${CLANG#clang}"

build_one() (
  arch="$1"
  elf="${arch}-unknown-none"
  build="$ROOT/target/mlibc-build-${arch}"
  prefix="$ROOT/target/mlibc-${arch}"
  cpu="$arch"
  arch_flags=""
  case "$arch" in
    x86_64) cpu="x86_64" ;;
    aarch64) cpu="armv8-a" ;;
    riscv64) cpu="rv64gc"; arch_flags="$(printf "'%s', " $MYOS_RISCV64_ISA)'-mno-relax'," ;;
  esac

  # The links (the shared objects: ld.so, libc.so) as clang drives them
  # for a Linux target, straight to ld.lld with that arch's emulation and
  # nothing of a libc of its own (-nostdlib): for the bare target clang
  # hands a link to the host's gcc, which links for the host.
  link_args="'--target=${arch}-unknown-linux-gnu', '-fuse-ld=lld', '-nostdlib'"

  # The cross file's C compiler, as a command (split at its spaces where
  # build_builtins runs it).
  CROSS_CC="$CLANG --target=$elf"
  [ -n "$arch_flags" ] && CROSS_CC="$CROSS_CC $(printf '%s' "$arch_flags" | tr -d "',")"
  CROSS_CC="$CROSS_CC -ffreestanding -fPIC"

  echo "==> mlibc ($elf)"
  rm -rf "$build" "$prefix"
  mkdir -p "$build"
  # The cross file: clang for the bare target, as the newlib wrappers run it
  # (toolchain/newlib/tool-wrappers.sh), ld.lld for meson's link checks.
  # -nostdinc++: clang's bare-metal riscv64 driver adds its own libc++
  # headers, which Homebrew's llvm has, configured for macOS.
  cat > "$build/cross.txt" <<EOC
[binaries]
c = ['$CLANG', '--target=$elf', $arch_flags '-ffreestanding', '-fPIC']
cpp = ['$CLANGXX', '--target=$elf', $arch_flags '-ffreestanding', '-fPIC', '-nostdinc++']
ar = '$AR_BIN'
strip = '$STRIP_BIN'

[built-in options]
c_args = ['-O2']
cpp_args = ['-O2']
c_link_args = [$link_args]
cpp_link_args = [$link_args]

[properties]
needs_exe_wrapper = true
myos_builtins = ['$build/libbuiltins-so.a']

[host_machine]
system = 'myos'
cpu_family = '$arch'
cpu = '$cpu'
endian = 'little'
EOC
  # The headers first: the builtins are compiled against them, and
  # libc.so links the builtins (the cross file's myos_builtins). What both
  # setups take is this function's argument list.
  set -- --cross-file "$build/cross.txt" --prefix "$prefix" --libdir lib --includedir include \
    --buildtype release -Dlibgcc_dependency=false -Duse_freestnd_hdrs=enabled -Dbuild_tests=false
  meson setup "$build/headers" "$SRC" "$@" -Dheaders_only=true \
    >"$build/headers.log" 2>&1 || { tail -40 "$build/headers.log" >&2; exit 1; }
  ninja -C "$build/headers" install >>"$build/headers.log" 2>&1 || { tail -40 "$build/headers.log" >&2; exit 1; }
  build_builtins "$arch" "$prefix"
  meson setup "$build/libc" "$SRC" "$@" -Ddefault_library=both \
    >"$build/setup.log" 2>&1 || { tail -40 "$build/setup.log" >&2; exit 1; }
  ninja -C "$build/libc" >"$build/ninja.log" 2>&1 || { tail -60 "$build/ninja.log" >&2; exit 1; }
  ninja -C "$build/libc" install >"$build/install.log" 2>&1 || { tail -40 "$build/install.log" >&2; exit 1; }
  # The shared objects out of lib/ (a release build: no debug sections to
  # strip, and the host's strip knows only the host's arch).
  mkdir -p "$prefix/shared"
  mv "$prefix"/lib/*.so "$prefix/shared/"
  echo "mlibc -> $prefix"
)

# lib/libbuiltins.a: the compiler-rt builtins (fetch.sh) a link against
# this libc.a needs, every one the compiler may call beside them: the IEEE
# binary128 `long double` of aarch64 and riscv64 (printf, strtod, libm),
# the complex multiplications of libm, and the 128-bit integer divisions
# and conversions to and from floating point (`__int128` arithmetic:
# CPython's libmpdec, JavaScriptCore's Temporal) on every arch. Linked
# after libc.a (-lbuiltins).
build_builtins() (
  arch="$1" prefix="$2"
  obj="$ROOT/target/mlibc-build-$arch/builtins"
  files="muldc3.c mulsc3.c udivmodti4.c udivti3.c umodti3.c divti3.c modti3.c divmodti4.c
    fixdfti.c fixsfti.c fixunsdfti.c fixunssfti.c floattidf.c floattisf.c floatuntidf.c
    floatuntisf.c clzti2.c"
  case "$arch" in
    aarch64|riscv64)
      files="$files addtf3.c subtf3.c multf3.c divtf3.c comparetf2.c
        extenddftf2.c extendsftf2.c trunctfdf2.c trunctfsf2.c
        fixtfdi.c fixtfsi.c fixunstfdi.c fixunstfsi.c
        floatditf.c floatsitf.c floatunditf.c floatunsitf.c multc3.c fe_stubs.c" ;;
  esac
  rm -rf "$obj"
  mkdir -p "$obj" "$prefix/lib"
  # The binary128 helpers round to nearest and raise no exception flags
  # (the FPU's own mode and flags are for float and double).
  cat >"$obj/fe_stubs.c" <<'C'
int __fe_getround(void) { return 0; }
int __fe_raise_inexact(void) { return 0; }
C
  for f in $files; do
    src="$CRT/$f"
    [ "$f" = fe_stubs.c ] && src="$obj/$f"
    # shellcheck disable=SC2086
    $CROSS_CC -O2 -nostdinc -isystem "$prefix/include" \
      -isystem "$("$CLANG" -print-resource-dir)/include" -I"$CRT" \
      -c "$src" -o "$obj/${f%.c}.o"
  done
  "$AR_BIN" rcs "$prefix/lib/libbuiltins.a" "$obj"/*.o
  # What libc.so links (the cross file's myos_builtins): the same, and on
  # x86_64 the complex multiplication of the x87 `long double`, which
  # libm's cmull-users call and a shared object may not leave undefined.
  # Not in the installed archive: the ports over mlibc key on its symbols
  # (docs/ports.md "Cache keys").
  cp "$prefix/lib/libbuiltins.a" "$ROOT/target/mlibc-build-$arch/libbuiltins-so.a"
  if [ "$arch" = x86_64 ]; then
    # shellcheck disable=SC2086
    $CROSS_CC -O2 -nostdinc -isystem "$prefix/include" \
      -isystem "$("$CLANG" -print-resource-dir)/include" -I"$CRT" \
      -c "$CRT/mulxc3.c" -o "$obj/so-mulxc3.o"
    "$AR_BIN" rs "$ROOT/target/mlibc-build-$arch/libbuiltins-so.a" "$obj/so-mulxc3.o" 2>/dev/null
  fi
)

for arch in $MYOS_ARCHES; do
  build_one "$arch"
done

myos_self_host || myos_mlibc_version_hash > "$MYOS_MLIBC_VERSION"
