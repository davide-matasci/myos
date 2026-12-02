#!/bin/sh
# Fetch a pinned ubase revision for the myos port.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=ports/ubase/versions.env
. "$HERE/versions.env"
UBASE_SRC="$ROOT/target/ubase-src"
UBASE_REV="${UBASE_REV:-f152e7fc3bd1675060818ac224f96541a2d9d6e7}"

echo "==> fetch ubase ($UBASE_REV)"
"$ROOT/scripts/fetch-rev.sh" "$UBASE_SRC" "$UBASE_REV" https://github.com/michaelforney/ubase.git
