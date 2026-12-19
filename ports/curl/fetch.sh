#!/bin/sh
# Fetch the curl sources into target/curl-src, and the Mozilla CA bundle.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=versions.env
. "$HERE/versions.env"

SRC="$ROOT/target/curl-src"
TGZ="$ROOT/target/curl-${CURL_VERSION}.tar.gz"
MARKER="$SRC/.myos-curl-version"
TAG="curl-$(printf '%s\n' "$CURL_VERSION" | tr . _)"

# Never leave a partial download where the next build will reuse it.
download() (
  dest="$1"
  tmp=$(mktemp "$dest.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl -fsSL --connect-timeout 30 --retry 4 --retry-all-errors --retry-delay 2 -o "$tmp" "$2"
  mv "$tmp" "$dest"
)

mkdir -p "$ROOT/target"
# myos-src ships the sources alone. A build on myos takes the CA bundle
# from the running system, so preparing that package need not fetch it.
ca="$ROOT/target/cacert.pem"
if [ "${1:-}" != --source-only ] && [ ! -f "$ca" ]; then
  echo "fetch CA bundle"
  download "$ca" "$CACERT_URL"
fi
[ "${1:-}" != --ca-only ] || exit 0
if [ -f "$MARKER" ] && [ "$(cat "$MARKER")" = "$CURL_VERSION" ] && [ -f "$SRC/include/curl/curl.h" ]; then
  echo "curl source up to date ($CURL_VERSION)"
  exit 0
fi

if [ ! -f "$TGZ" ]; then
  echo "fetching curl $CURL_VERSION"
  download "$TGZ" "https://github.com/curl/curl/releases/download/${TAG}/curl-${CURL_VERSION}.tar.gz"
fi

rm -rf "$SRC"
python3 "$ROOT/scripts/untar.py" "$TGZ" "$SRC" 1
echo "$CURL_VERSION" >"$MARKER"
echo "curl source ready at $SRC"
