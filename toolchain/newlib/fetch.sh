#!/bin/sh
# Fetch a pinned newlib release for the myos port.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
NEWLIB_SRC="$ROOT/target/newlib-src"
NEWLIB_TAG="${NEWLIB_TAG:-newlib-4.4.0}"
# The commit the tag names: what a clone must be, wherever it came from.
NEWLIB_REV="${NEWLIB_REV:-26f7004bf73c421c3fd5e5a6ccf470d05337b435}"
# sourceware.org, and its mirror on GitHub: sourceware answers some
# networks (GitHub's runners, at times) with 403.
NEWLIB_URLS="https://sourceware.org/git/newlib-cygwin.git https://github.com/bminor/newlib.git"

if [ -d "$NEWLIB_SRC/newlib" ] && [ -f "$NEWLIB_SRC/config.sub" ]; then
  echo "newlib already present at $NEWLIB_SRC"
  exit 0
fi

echo "==> fetch newlib ($NEWLIB_TAG)"
# shellcheck disable=SC2086 # the URLs are a list
"$ROOT/scripts/fetch-rev.sh" "$NEWLIB_SRC" "$NEWLIB_REV" $NEWLIB_URLS
