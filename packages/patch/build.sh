#!/bin/sh
# Cross-build OpenBSD's patch against mlibc: target/patch-<arch>-unknown-none.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/patch/versions.env
. "$HERE/versions.env"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_patch_is_current || myos_port_reuse patch; then
  echo "patch ELFs up to date"
  exit 0
fi

"$HERE/fetch.sh"
"$ROOT/toolchain/mlibc/build.sh"
myos_ensure_llvm_bin

SRC="$ROOT/target/patch-src"
# SRCS of its Makefile.
SRCS="patch.c pch.c inp.c util.c backupfile.c mkpath.c ed.c"

build_arch() (
  arch="$1"
  objdir="$ROOT/target/patch-obj-${arch}"
  out="$ROOT/target/patch-${arch}-unknown-none"
  set --

  rm -rf "$objdir"
  mkdir -p "$objdir"
  for f in $SRCS; do
    o="$objdir/${f%.c}.o"
    set -- "$@" "$o"
    # shellcheck disable=SC2046
    clang $(myos_mlibc_hosted_cflags "$arch") -O2 -include "$HERE/compat.h" \
      -c "$SRC/$f" -o "$o"
  done
  # shellcheck disable=SC2046
  clang $(myos_mlibc_hosted_cflags "$arch") -O2 -I"$HERE" -c "$HERE/compat.c" -o "$objdir/compat.o"
  # Stripped by the linker: the host's strip knows only the host's arch.
  myos_mlibc_link "$arch" "$out" -s "$@" "$objdir/compat.o"
  ls -lh "$out"
)

for arch in x86_64 aarch64 riscv64; do
  build_arch "$arch"
done

echo "$(myos_patch_version_hash)" >"$MYOS_PATCH_VERSION"
echo "patch build ok ($PATCH_VERSION)"
