#!/bin/sh
# Fetch a pinned ripgrep release for the myos port (not vendored in-tree).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=ports/ripgrep/versions.env
. "$ROOT/ports/ripgrep/versions.env"
RG_SRC="$ROOT/target/ripgrep-src"
RG_TAG="${RIPGREP_TAG:-15.2.0}"
RG_REV="${RIPGREP_REV:-e89fff89ac9af12e8d4ce9d5fd07beb408ca730f}"

echo "==> fetch ripgrep ($RG_TAG / $RG_REV)"
"$ROOT/scripts/fetch-rev.sh" "$RG_SRC" "$RG_REV" https://github.com/BurntSushi/ripgrep.git
