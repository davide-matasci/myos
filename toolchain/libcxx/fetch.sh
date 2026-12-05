#!/bin/sh
# Fetch llvm-project at its pinned release into target/libcxx-src, only
# what the runtimes build reads (scripts/fetch-rev.sh, a sparse checkout
# of the one commit): runtimes/ (the CMake entry), libcxx, libcxxabi,
# libunwind, cmake/ and llvm/cmake (the modules the runtimes include).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=toolchain/libcxx/versions.env
. "$HERE/versions.env"
SRC="$ROOT/target/libcxx-src"

if [ "$(cat "$SRC/.myos-rev" 2>/dev/null)" = "$LLVM_REV" ]; then
  exit 0
fi
echo "==> fetch llvm-project runtimes ($LLVM_TAG)"
# libc: libc++ parses floating point with LLVM libc's code (its `shared/`
# headers, compiled into libc++; nothing of that libc is built).
"$ROOT/scripts/fetch-rev.sh" "$SRC" "$LLVM_REV" https://github.com/llvm/llvm-project.git -- \
  runtimes libcxx libcxxabi libunwind libc cmake llvm/cmake llvm/utils/llvm-lit
