#!/bin/sh
# Fetch a pinned portable OpenBSD ksh (oksh) release for the myos port.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=ports/oksh/versions.env
. "$HERE/versions.env"
OKSH_SRC="$ROOT/target/oksh-src"
OKSH_REV="${OKSH_REV:-15f69e430e27eebee4dd9eb5c1fd570804ab15bd}"
OKSH_TAG="${OKSH_TAG:-oksh-7.9}"

echo "==> fetch oksh ($OKSH_TAG / $OKSH_REV)"
"$ROOT/scripts/fetch-rev.sh" "$OKSH_SRC" "$OKSH_REV" https://github.com/ibara/oksh.git
