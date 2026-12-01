#!/bin/sh
# Fetch the pinned files of OpenBSD's patch into target/patch-src, with
# the myos patch applied.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/patch/versions.env
. "$HERE/versions.env"

SRC="$ROOT/target/patch-src"
STAMP="$ROOT/target/.patch-src-version"
WANT="$PATCH_REV $(sha256sum "$HERE/patch.myos.patch" | cut -d' ' -f1)"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$WANT" ] && [ -f "$SRC/patch.c" ]; then
  echo "patch sources up to date ($PATCH_VERSION)"
  exit 0
fi

rm -rf "$SRC"
mkdir -p "$SRC"
echo "fetch patch $PATCH_VERSION"
echo "$PATCH_FILES" | while read -r sum f; do
  [ -n "$f" ] || continue
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$PATCH_URL/$f" -o "$SRC/$f"
  echo "$sum  $SRC/$f" | sha256sum -c - >/dev/null
done
patch -d "$SRC" -p1 -s <"$HERE/patch.myos.patch"
echo "$WANT" >"$STAMP"
echo "patch fetch ok ($PATCH_VERSION)"
