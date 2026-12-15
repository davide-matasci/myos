#!/bin/sh
# Cross-build samurai against mlibc: target/samurai-<arch>-unknown-none.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/samurai/versions.env
. "$HERE/versions.env"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_samurai_is_current || myos_port_reuse samurai; then
  echo "samurai ELFs up to date"
  exit 0
fi

"$HERE/fetch.sh"
"$ROOT/toolchain/mlibc/build.sh"
myos_ensure_llvm_bin

SRC="$ROOT/target/samurai-src"
# OBJ of its Makefile.
SRCS="build.c deps.c env.c graph.c htab.c log.c parse.c samu.c scan.c tool.c tree.c util.c"

build_arch() (
  arch="$1"
  objdir="$ROOT/target/samurai-obj-${arch}"
  out="$ROOT/target/samurai-${arch}-unknown-none"
  set --

  rm -rf "$objdir"
  mkdir -p "$objdir"
  for f in $SRCS; do
    o="$objdir/${f%.c}.o"
    set -- "$@" "$o"
    # shellcheck disable=SC2046
    clang $(myos_mlibc_hosted_cflags "$arch") -O2 -std=c99 -D_POSIX_C_SOURCE=200809L \
      -c "$SRC/$f" -o "$o"
  done
  # Stripped by the linker: the host's strip knows only the host's arch.
  myos_mlibc_link "$arch" "$out" -s "$@"
  ls -lh "$out"
)

for arch in x86_64 aarch64 riscv64; do
  build_arch "$arch"
done

echo "$(myos_samurai_version_hash)" >"$MYOS_SAMURAI_VERSION"
echo "samurai build ok ($SAMURAI_VERSION)"
