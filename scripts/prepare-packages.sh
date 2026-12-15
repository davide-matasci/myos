#!/bin/sh
# Local mirrors have to prove freshness before writing the current ABI to
# each app manifest. A test boot needs only one arch of the large ports.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
myos_ports_lib

order="$(myos_port_build_order package)"
for name in $order; do
  myos_port_load "$name"
  piece="$name"
  if [ "$PORT_ARCH_JOBS" = 1 ] && [ -n "${1:-}" ]; then
    piece="$name:$1"
  fi
  if myos_piece_is_current "$piece"; then
    continue
  fi
  script="$(myos_port_build_script)"
  echo "==> packages: refreshing $piece" >&2
  (
    if [ "$piece" != "$name" ]; then
      var="$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')"
      export "MYOS_${var}_ARCHES=$1"
    fi
    sh "$script"
  )
  if ! myos_piece_is_current "$piece"; then
    echo "error: $piece is still stale after $script, refusing to pack it" >&2
    exit 1
  fi
done
