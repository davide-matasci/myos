#!/bin/sh
# Check that no library port goes below the libc.
#
# A library port (PORT_LIBRARY=1) is keyed on the interface of what it
# compiles against (docs/ports.md "Cache keys"), and that interface leaves
# out what a port keeps private (PORT_PRIVATE_OUTPUTS, PORT_PRIVATE_SYMBOLS):
# for the libc, its own way to the kernel, the headers under <myos/> and
# the `__myos_*` functions. So a call the libc gains there rebuilds no
# library. That holds only while no library port names them: one that did
# would be compiled against something its key leaves out, and CI would go
# on serving its old build after they changed.
#
# Upstream sources cannot name them (they are myos's own). What can is in
# this repository: a library port's own files (its patches, its compat
# headers, its build script) and the public headers myos adds to a libc.
# Both are searched here; a match fails the check. A port that has to go
# below the libc is a program's business: drop PORT_LIBRARY (it is then
# keyed on the whole libc), or move the call into the libc.
#
# Usage: scripts/check-library-ports.sh   (the plan job, ci-ports-plan.sh)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/ports.sh
. "$ROOT/scripts/ports.sh"
cd "$ROOT"

# The public headers myos adds to a libc, by the port that installs them,
# and the script that edits upstream's: they reach every port over it, so
# they stay above the private names too.
public_headers() {
  case "$1" in
    mlibc) echo "toolchain/mlibc/sysdeps/myos/include toolchain/mlibc/patch.sh" ;;
  esac
}

# The pattern (an ERE) of the names port NAME keeps private: a symbol with
# one of its prefixes, or an include of a header under one of its private
# directories (what follows `include/` in the path). Nothing when it keeps
# nothing private.
private_pattern() (
  myos_port_load "$1"
  pattern=""
  for prefix in $PORT_PRIVATE_SYMBOLS; do
    pattern="${pattern:+$pattern|}${prefix}[A-Za-z0-9]"
  done
  for out in $PORT_PRIVATE_OUTPUTS; do
    case "$out" in
      */include/*) pattern="${pattern:+$pattern|}[<\"]${out##*/include/}/" ;;
      *)
        echo "error: $1: PORT_PRIVATE_OUTPUTS names $out, not a directory of headers (include/...)" >&2
        exit 2 ;;
    esac
  done
  printf '%s' "$pattern"
)

status=0
for owner in $(myos_port_names all); do
  pattern="$(private_pattern "$owner")"
  [ -n "$pattern" ] || continue
  # Every library port but the owner, and the owner's public headers.
  set --
  for name in $(myos_port_names all); do
    myos_port_load "$name"
    if [ "$PORT_LIBRARY" = 1 ] && [ "$name" != "$owner" ]; then
      set -- "$@" "${PORT_DIR#"$ROOT"/}"
    fi
  done
  for dir in $(public_headers "$owner"); do
    set -- "$@" "$dir"
  done
  if found="$(grep -rnE -e "$pattern" "$@")"; then
    printf '%s\n' "$found" >&2
    echo "error: the lines above name what $owner keeps private (its port.env): a library port's key leaves that out (docs/ports.md \"Cache keys\")" >&2
    status=1
  fi
done
exit "$status"
