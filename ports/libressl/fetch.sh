#!/bin/sh
# Fetch the LibreSSL sources into target/libressl-src, with myos's patches
# (*.myos.patch: the default CA file).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=versions.env
. "$HERE/versions.env"

SRC="$ROOT/target/libressl-src"
STAMP="$ROOT/target/.libressl-src-version"
WANT="$LIBRESSL_VERSION $(cat "$HERE"/*.myos.patch | sha256sum | cut -d' ' -f1)"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$WANT" ] && [ -d "$SRC/crypto" ]; then
  echo "libressl sources up to date ($LIBRESSL_VERSION)"
  exit 0
fi

rm -rf "$SRC"
mkdir -p "$ROOT/target"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "fetch libressl $LIBRESSL_VERSION"
# The tarball from the first of LIBRESSL_URLS that answers.
for url in $LIBRESSL_URLS; do
  if curl -fsSL --connect-timeout 20 --retry 2 --retry-all-errors --retry-delay 2 "$url" -o "$tmp/libressl.tgz"; then
    break
  fi
  echo "fetch $url failed; trying the next mirror" >&2
  rm -f "$tmp/libressl.tgz"
done
echo "${LIBRESSL_SHA256}  $tmp/libressl.tgz" | sha256sum -c -
python3 "$ROOT/scripts/untar.py" "$tmp/libressl.tgz" "$tmp/extract"
mv "$tmp/extract/libressl-${LIBRESSL_VERSION}" "$SRC"
# The libraries only: not the openssl(1) and nc(1) programs, the tests and
# the manuals.
rm -rf "$SRC/apps" "$SRC/tests" "$SRC/man"
for p in "$HERE"/*.myos.patch; do
  patch -d "$SRC" -p1 -s <"$p"
done
echo "$WANT" >"$STAMP"
echo "libressl fetch ok"
