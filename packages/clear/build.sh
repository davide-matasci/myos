#!/bin/sh
# Cross-build ncurses' `clear` program (clears the terminal) for the myos
# arches, linked against the static libncurses.a the ncurses package builds.
# No own source pin: the three progs/*.c files come from the ncurses source
# tree (ports/packages share one checkout under target/ncurses-src).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_clear_is_current || myos_port_reuse clear; then
  echo "clear ELFs up to date"
  exit 0
fi

# clear compiles ncurses source files (progs/*.c) against its internal and
# generated headers, so it needs the ncurses source tree (target/ncurses-src)
# and the configured build tree (target/ncurses-myos-build) present, not just
# the library. The ncurses registry caches only the library and public headers
# (PORT_OUTPUTS), so in a fresh CI container build.sh sees the cached library,
# reports "up to date" and never runs prepare.sh — leaving no source to
# compile. Run prepare.sh explicitly (idempotent; fetches and configures) to
# materialize both trees, then build.sh for libncurses.a (a no-op when cached).
"$(myos_port_dir ncurses)/prepare.sh"
"$(myos_port_dir ncurses)/build.sh"
"$ROOT/toolchain/newlib/build.sh"
export PATH="$ROOT/target/newlib-bin:$PATH"

SRC="$ROOT/target/ncurses-src"
WORK="$ROOT/target/ncurses-myos-build"

# clear.c + its two helpers; the rest (terminfo lookup, tputs) is in libncurses.
CLEAR_SRCS="clear clear_cmd tty_settings"

build_arch() (
  arch="$1"
  triple="${arch}-unknown-myos"
  prefix="$ROOT/target/newlib-${arch}"
  inc="$prefix/${triple}/include"
  lib="$prefix/${triple}/lib"
  nclib="$ROOT/target/ncurses-${arch}/lib"
  cc="${triple}-cc"
  ld="${triple}-ld"
  objdir="$ROOT/target/clear-obj-${arch}"
  out="$ROOT/target/clear-${arch}-unknown-none"
  clanginc="$("$cc" -print-resource-dir)/include"

  # Same include set the ncurses library build uses (HAVE_CONFIG_H + the
  # generated/source ncurses headers), plus progs/ for clear_cmd.h and
  # tty_settings.h. -nostdinc with the clang + newlib sysroots, as elsewhere.
  # compile ARG...: the cc with these flags, then ARG...
  compile() {
    "$cc" -ffreestanding -fPIC -O2 -std=gnu99 \
      -DHAVE_CONFIG_H \
      -I"$SRC/progs" \
      -I"$WORK/ncurses" -I"$SRC/ncurses" \
      -I"$WORK/include" -I"$SRC/include" \
      -nostdinc -isystem "$clanginc" -isystem "$inc" \
      -I"$ROOT/toolchain/newlib/libgloss/myos" \
      -D_DEFAULT_SOURCE -D_GNU_SOURCE \
      "$@"
  }

  # The objects, then the extra ones: the positional parameters.
  set --
  rm -rf "$objdir"
  mkdir -p "$objdir"
  echo "==> clear ($triple)"
  for f in $CLEAR_SRCS; do
    o="$objdir/${f}.o"
    echo "  CC ${f}.c"
    compile -c "$SRC/progs/${f}.c" -o "$o"
    set -- "$@" "$o"
  done

  # newlib's printf/scanf pull the long-double builtins on aarch64 and
  # riscv64; link the same helpers lua and vim do.
  if [ "$arch" = "aarch64" ] || [ "$arch" = "riscv64" ]; then
    "$cc" -ffreestanding -fPIC -O2 -isystem "$inc" \
      -c "$ROOT/ports/sbase/trunctfdf2.c" -o "$objdir/trunctfdf2.o"
    set -- "$@" "$objdir/trunctfdf2.o"
  fi

  echo "  LD clear ($triple)"
  "$ld" -pie --no-dynamic-linker --gc-sections -o "$out" \
    --entry=_start -z max-page-size=4096 \
    "$lib/crt0.o" "$@" -L"$lib" -L"$nclib" \
    --start-group -lncurses -lc -lm -lgloss -lg --end-group
  "${triple}-strip" -s "$out" 2>/dev/null || strip -s "$out" 2>/dev/null || true
  echo "clear -> $out"
  ls -lh "$out"
)

for arch in x86_64 aarch64 riscv64; do
  build_arch "$arch"
done

echo "$(myos_clear_version_hash)" >"$MYOS_CLEAR_VERSION"
echo "clear build ok"
