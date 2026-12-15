#!/bin/sh
# Fetch llvm-project's compiler half (llvm, clang, lld) into
# target/llvm-src, at toolchain/libcxx's pin: one LLVM version in the
# tree, the runtimes' and the compiler's. Only what the build reads
# (scripts/fetch-rev.sh, a sparse checkout of the one commit).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=toolchain/libcxx/versions.env
. "$ROOT/toolchain/libcxx/versions.env"
SRC="$ROOT/target/llvm-src"

if [ "$(cat "$SRC/.myos-rev" 2>/dev/null)" = "$LLVM_REV" ] && [ -d "$SRC/lld" ]; then
  exit 0
fi
echo "==> fetch llvm-project: llvm, clang, lld ($LLVM_TAG)"
# libunwind/include: lld's Mach-O port reads its compact unwind encoding
# (the port is compiled with the others). Not the three test suites, 1.2 GB
# of the 1.6 the rest would be, which a build without tests never reads.
"$ROOT/scripts/fetch-rev.sh" "$SRC" "$LLVM_REV" https://github.com/llvm/llvm-project.git -- \
  llvm clang lld cmake third-party libunwind/include '!llvm/test' '!clang/test' '!lld/test'
