#!/bin/sh
# The meson package's tree, target/meson: the release's meson.py and its
# mesonbuild package, with the license. Nothing is compiled: the python
# app runs the source (the `meson` script beside this one).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/meson/versions.env
. "$HERE/versions.env"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

if myos_meson_is_current || myos_port_reuse meson; then
  echo "meson up to date"
  exit 0
fi

OUT="$ROOT/target/meson"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
echo "fetch meson $MESON_VERSION"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$MESON_URL" -o "$tmp/meson.tar.gz"
echo "${MESON_SHA256}  $tmp/meson.tar.gz" | sha256sum -c -
rm -rf "$OUT"
mkdir -p "$OUT"
tar -xzf "$tmp/meson.tar.gz" -C "$OUT" --strip-components=1 \
  "meson-$MESON_VERSION/meson.py" "meson-$MESON_VERSION/mesonbuild" "meson-$MESON_VERSION/COPYING"

echo "$(myos_meson_version_hash)" >"$MYOS_MESON_VERSION"
echo "meson -> $OUT ($MESON_VERSION)"
