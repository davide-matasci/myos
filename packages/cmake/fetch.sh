#!/bin/sh
# Fetch the pinned release of CMake into target/cmake-src.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/cmake/versions.env
. "$HERE/versions.env"

SRC="$ROOT/target/cmake-src"
STAMP="$ROOT/target/.cmake-src-version"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$CMAKE_VERSION" ] && [ -f "$SRC/CMakeLists.txt" ]; then
  echo "cmake sources up to date ($CMAKE_VERSION)"
  exit 0
fi

rm -rf "$SRC"
mkdir -p "$ROOT/target"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "fetch cmake $CMAKE_VERSION"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$CMAKE_URL" -o "$tmp/cmake.tar.gz"
echo "${CMAKE_SHA256}  $tmp/cmake.tar.gz" | sha256sum -c -
python3 "$ROOT/scripts/untar.py" "$tmp/cmake.tar.gz" "$SRC" 1
echo "$CMAKE_VERSION" >"$STAMP"
echo "cmake fetch ok ($CMAKE_VERSION)"
