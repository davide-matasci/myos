#!/bin/sh
# Fetch the pinned release of samurai into target/samurai-src.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/samurai/versions.env
. "$HERE/versions.env"

SRC="$ROOT/target/samurai-src"
STAMP="$ROOT/target/.samurai-src-version"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$SAMURAI_VERSION" ] && [ -f "$SRC/samu.c" ]; then
  echo "samurai sources up to date ($SAMURAI_VERSION)"
  exit 0
fi

rm -rf "$SRC"
mkdir -p "$SRC"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "fetch samurai $SAMURAI_VERSION"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$SAMURAI_URL" -o "$tmp/samurai.tar.gz"
echo "${SAMURAI_SHA256}  $tmp/samurai.tar.gz" | sha256sum -c -
tar -xzf "$tmp/samurai.tar.gz" -C "$SRC" --strip-components=1
echo "$SAMURAI_VERSION" >"$STAMP"
echo "samurai fetch ok ($SAMURAI_VERSION)"
