#!/bin/sh
# The C smokes against mlibc (port.env): scripts/build-c-smokes.sh's second
# set, target/<name>-mlibc-<arch>-unknown-none.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# (Sourced here for this port's build to be the one that is watched: the
# script below is the c-smokes port's own too. myos_port_hook.)
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
exec "$ROOT/scripts/build-c-smokes.sh" mlibc
