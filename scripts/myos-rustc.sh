#!/bin/sh
set -euo pipefail
# Use the pinned nightly via rustup or the native compiler on myos.
if [ -n "${MYOS_SELF_HOST-}" ]; then
  REAL="$(command -v rustc)"
else
  REAL="$(rustc +nightly-2026-07-26 --print sysroot)/bin/rustc"
fi
SYSROOT="${MYOS_SYSROOT:-$(cd "$(dirname "$0")/.." && pwd)/target/myos-sysroot}"
exec "$REAL" --sysroot="$SYSROOT" "$@"
