#!/bin/sh
# Prepare the shared virtio-drivers path dependency before Cargo resolves
# any of the four independent virtio module workspaces.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../../.." && pwd)"
# shellcheck source=modules/virtio/crate/versions.env
. "$HERE/versions.env"

DEST="$ROOT/target/virtio-drivers-myos"
STAMP="$ROOT/target/.virtio-drivers-myos-version"

sha256() {
  if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi
}

want="$(cat "$HERE/versions.env" "$HERE"/*.myos.patch | sha256 | cut -d' ' -f1)"
if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$want" ] && [ -f "$DEST/Cargo.toml" ]; then
  exit 0
fi

mkdir -p "$ROOT/target"
tmp="$(mktemp -d "$ROOT/target/virtio-drivers-myos.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
name="virtio-drivers-$VIRTIO_VERSION"
crate="$tmp/$name.crate"
curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o "$crate" \
  "https://static.crates.io/crates/virtio-drivers/$name.crate"
got="$(sha256 "$crate" | cut -d' ' -f1)"
if [ "$got" != "$VIRTIO_SHA256" ]; then
  echo "error: $name sha256 $got != pin $VIRTIO_SHA256" >&2
  exit 1
fi
python3 "$ROOT/scripts/untar.py" "$crate" "$tmp"
for p in "$HERE"/*.myos.patch; do
  patch -d "$tmp/$name" -p1 --batch -s <"$p"
done
rm -rf "$DEST"
mv "$tmp/$name" "$DEST"
printf '%s\n' "$want" >"$STAMP"
