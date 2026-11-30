#!/bin/sh
# rustc wrapper for cross-compiling userland (e.g. uutils) to *-unknown-myos.
# Host build scripts, proc-macros, and host-side helper crates must keep the
# normal linux-gnu sysroot; only explicit cross compiles use the myos overlay.
set -euo pipefail
# The pinned nightly's rustc; on myos (scripts/self-host.sh) the rustc
# app's, which is that one.
if [ -n "${MYOS_SELF_HOST-}" ]; then
  REAL="$(command -v rustc)"
else
  REAL="$(rustc +nightly-2026-07-26 --print sysroot)/bin/rustc"
fi

host_build=0
prev=""
for arg in "$@"; do
  if [ "$prev" = "--crate-name" ] && [ "$arg" = build_script_build ]; then
    host_build=1
    break
  fi
  if [ "$prev" = "--crate-type" ] && [ "$arg" = proc-macro ]; then
    host_build=1
    break
  fi
  case "$arg" in
    --crate-name=build_script_build) host_build=1 ;;
    --crate-type=proc-macro) host_build=1 ;;
  esac
  prev="$arg"
done

if [ "$host_build" -eq 1 ]; then
  exec "$REAL" "$@"
fi

use_myos_sysroot=0
prev=""
for arg in "$@"; do
  if [ "$prev" = "--target" ]; then
    use_myos_sysroot=1
    break
  fi
  case "$arg" in
    --target=*)
      use_myos_sysroot=1
      break
      ;;
  esac
  prev="$arg"
done

if [ "$use_myos_sysroot" -eq 0 ]; then
  exec "$REAL" "$@"
fi

# The arguments without --sysroot: each one leaves the list and the ones
# kept go back to its end.
skip_next=0
for arg in "$@"; do
  shift
  if [ "$skip_next" -eq 1 ]; then
    skip_next=0
    continue
  fi
  case "$arg" in
    --sysroot) skip_next=1 ;;
    --sysroot=*) ;;
    *) set -- "$@" "$arg" ;;
  esac
done

SYSROOT="${MYOS_SYSROOT:-$(cd "$(dirname "$0")/.." && pwd)/target/myos-sysroot}"
exec "$REAL" --sysroot="$SYSROOT" "$@"
