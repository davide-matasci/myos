#!/bin/sh
# Fetch the pinned dropbear release into target/dropbear-src.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=versions.env
. "$HERE/versions.env"

echo "==> fetch dropbear ($MYOS_DROPBEAR_VERSION / $MYOS_DROPBEAR_REV)"
"$ROOT/scripts/fetch-rev.sh" "$ROOT/target/dropbear-src" "$MYOS_DROPBEAR_REV" "$MYOS_DROPBEAR_URL"
