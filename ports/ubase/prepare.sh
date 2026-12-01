#!/bin/sh
# Prepare a myos build tree from fetched upstream ubase (patches, config.h).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
"$ROOT/ports/ubase/fetch.sh"

UBASE="$ROOT/target/ubase-src"
WORK="$ROOT/target/ubase-myos-build"
MYOS="$ROOT/ports/ubase"

rm -rf "$WORK"
mkdir -p "$WORK"

# The tree without the history and the manuals.
cp -a "$UBASE/." "$WORK/"
rm -rf "$WORK/.git" "$WORK/.myos-rev"
find "$WORK" \( -name '*.1' -o -name '*.8' \) -exec rm -f {} +

cp "$MYOS/config.h" "$WORK/config.h"

patch_copy() {
  patch -d "$WORK" -p0 --forward --batch < "$MYOS/$1.myos.patch"
}

patch_copy getty
patch_copy login

echo "ubase myos tree -> $WORK"
