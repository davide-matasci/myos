#!/bin/sh
# Exercise the same stamp functions CI and local builds call. The only
# stand-in is the registry: non-SDK dependencies have fixed output hashes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/toolchain/libcxx" "$tmp/packages" "$tmp/scripts"
cp "$ROOT/toolchain/libcxx/versions.env" "$tmp/toolchain/libcxx/"
cp "$ROOT/scripts/myos-c-userspace-lib.sh" "$tmp/scripts/"
for port in dmenu webkitgtk surf llvm; do
  cp -R "$ROOT/packages/$port" "$tmp/packages/"
done
cp "$ROOT/Dockerfile" "$tmp/"
policy="$tmp/toolchain/package-abi.env"
original="$ROOT/toolchain/package-abi.env"
cp "$original" "$policy"
MYOS_ROOT="$tmp"
myos_dep_hash() {
  case "$1" in
    newlib|mlibc|libcxx) echo "dep-hash-unknown:$1" ;;
    *) echo "outputs:$1:${2:-all}:fixed" ;;
  esac
}

stamp() (
  fn="myos_${1}_version_hash"
  key="$("$fn")"
  [ "${#key}" = 64 ] || { echo "$1: invalid key $key" >&2; exit 1; }
  echo "$key"
)

for port in dmenu webkitgtk surf llvm; do
  stamp "$port" >"$tmp/$port"
done
check() (
  for port in dmenu webkitgtk surf llvm; do
    key="$(stamp "$port")"
    case " $* " in
      *" $port "*) [ "$key" != "$(cat "$tmp/$port")" ] || { echo "$port: stale key" >&2; exit 1; } ;;
      *) [ "$key" = "$(cat "$tmp/$port")" ] || { echo "$port: needless rebuild" >&2; exit 1; } ;;
    esac
  done
)
bump() {
  awk -F= -v key="$1" '$1 == key { print key "=" ($2 + 1); next } { print }' "$original" >"$policy"
}

echo '# compiler update' >>"$tmp/Dockerfile"
check
bump newlib
check dmenu
bump mlibc
check webkitgtk surf llvm
bump mlibc_static
check surf llvm
bump libcxx_static
check surf llvm
bump rust
check
bump kernel
check dmenu webkitgtk surf llvm
cp "$original" "$policy"
echo '# source change' >>"$tmp/packages/dmenu/build.sh"
check dmenu
cp "$ROOT/packages/dmenu/build.sh" "$tmp/packages/dmenu/build.sh"
# The source pin of the compiler itself remains an input.
echo '# LLVM upgrade' >>"$tmp/toolchain/libcxx/versions.env"
check llvm
echo 'kernel=0' >>"$policy"
if myos_package_hash newlib </dev/null >/dev/null 2>&1; then
  echo 'duplicate ABI accepted' >&2
  exit 1
fi
