#!/bin/sh
# Exercise the PR store with a small Meson tree and an offline registry.
set -euo pipefail

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/toolchain/std" "$tmp/packages" "$tmp/bin"
cp scripts/ci-registry.sh scripts/myos-c-userspace-lib.sh scripts/ports.sh scripts/outputs-hash.py "$tmp/scripts/"
cp toolchain/std/lib.sh "$tmp/toolchain/std/"
cp Dockerfile "$tmp/"
cp -R packages/meson "$tmp/packages/"
cd "$tmp"
ROOT="$PWD"
unset GITHUB_TOKEN GH_TOKEN MYOS_PORTS_ROOT
export MYOS_ORAS_BINDIR="$ROOT/bin" MYOS_CI_REGISTRY_PUSH=false
export MYOS_CI_STORE="$ROOT/store" MYOS_CI_STORE_OUT="$ROOT/store/ci-store-a"
printf '%s\n' '#!/bin/sh' 'exit 1' >bin/oras
chmod +x bin/oras
. "$ROOT/scripts/myos-c-userspace-lib.sh"

mkdir -p target/meson
touch target/meson/meson.py
myos_meson_version_hash >"$MYOS_MESON_VERSION"
./scripts/ci-registry.sh push meson
./scripts/ci-registry.sh pull meson | grep 'registry hit meson'
unset MYOS_CI_STORE_OUT

# Two producers with the same filename. Truncate the second archive
# after the stamps and meson.py, inside a file the freshness check omits.
cp -R store/ci-store-a store/ci-store-b
dd if=/dev/zero of=target/meson/data bs=1024 count=128 2>/dev/null
tar -cf full.tar target/.myos-meson-version target/.myos-meson-outputs target/meson/meson.py target/meson/data
set -- store/ci-store-b/*.tar.zst
dd if=full.tar bs=1024 count=32 2>/dev/null | zstd -q -c >"$1"
rm -rf target
./scripts/ci-registry.sh pull meson | grep 'registry hit meson'
./scripts/ci-registry.sh current meson

# With only the damaged download, a partial restore must force a rebuild.
mv store/ci-store-a aside
rm -rf target
./scripts/ci-registry.sh pull meson >log 2>&1
grep 'extract failed' log
test -f target/meson/meson.py
test ! -f "$MYOS_MESON_VERSION"
test ! -f target/.myos-meson-outputs
if ./scripts/ci-registry.sh current meson; then
  echo "partial restore passed the freshness check" >&2
  exit 1
fi
