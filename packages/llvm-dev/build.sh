#!/bin/sh
# Stage the development tree of packages/llvm for its own package, per
# arch, in target/llvm-dev-<arch>: llvm-config, and tree/ with LLVM's
# static libraries (lib/), its headers (include/) and the tables
# llvm-config answers from (share/llvm-config). Nothing is built: the
# files are the llvm port's (hard links where the file system has them).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_llvm_dev_is_current || myos_port_reuse llvm-dev; then
  echo "llvm-dev up to date"
  exit 0
fi

"$ROOT/packages/llvm/build.sh"

for arch in x86_64 aarch64 riscv64; do
  src="$ROOT/target/llvm-$arch/dev"
  out="$ROOT/target/llvm-dev-$arch"
  rm -rf "$out"
  mkdir -p "$out/tree"
  for d in lib include share; do
    cp -al "$src/$d" "$out/tree/$d" 2>/dev/null || cp -a "$src/$d" "$out/tree/$d"
  done
  cp "$src/bin/llvm-config" "$out/llvm-config"
  chmod +x "$out/llvm-config"
done

myos_llvm_dev_version_hash >"$MYOS_LLVM_DEV_VERSION"
echo "llvm-dev -> target/llvm-dev-<arch>"
