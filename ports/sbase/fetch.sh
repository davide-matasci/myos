#!/bin/sh
# Fetch a pinned sbase release for the myos port.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=ports/sbase/versions.env
. "$HERE/versions.env"
SBASE_SRC="$ROOT/target/sbase-src"
SBASE_REV="${SBASE_REV:-c546c3a5724c81cee9a11d816a38ccdf17472129}"

echo "==> fetch sbase ($SBASE_REV)"
"$ROOT/scripts/fetch-rev.sh" "$SBASE_SRC" "$SBASE_REV" https://git.suckless.org/sbase
