#!/bin/sh
# Exercise the PR store with a small sample tree and an offline registry.
set -euo pipefail

cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/toolchain/std" "$tmp/packages" "$tmp/bin"
cp scripts/ci-registry.sh scripts/myos-c-userspace-lib.sh scripts/ports.sh scripts/outputs-hash.py "$tmp/scripts/"
cp toolchain/std/lib.sh "$tmp/toolchain/std/"
cp Dockerfile "$tmp/"
mkdir "$tmp/packages/sample"
printf '%s\n' PORT_BUILD=build.sh 'PORT_OUTPUTS="sample"' >"$tmp/packages/sample/port.env"
cat >"$tmp/packages/sample/cache.sh" <<'FIXTURE'
MYOS_SAMPLE_VERSION="$MYOS_ROOT/target/.myos-sample-version"
myos_sample_version_hash() { echo sample | myos_hash; }
myos_sample_is_current() {
  [ -f "$MYOS_SAMPLE_VERSION" ] && [ "$(cat "$MYOS_SAMPLE_VERSION")" = "$(myos_sample_version_hash)" ] &&
    [ -f "$MYOS_ROOT/target/sample/sample.py" ]
}
FIXTURE
cd "$tmp"
ROOT="$PWD"
unset GITHUB_TOKEN GH_TOKEN MYOS_PORTS_ROOT
export MYOS_ORAS_BINDIR="$ROOT/bin" MYOS_CI_REGISTRY_PUSH=false
export MYOS_CI_STORE="$ROOT/store" MYOS_CI_STORE_OUT="$ROOT/store/ci-store-a"
printf '%s\n' '#!/bin/sh' 'exit 1' >bin/oras
chmod +x bin/oras
. "$ROOT/scripts/myos-c-userspace-lib.sh"

mkdir -p target/sample
touch target/sample/sample.py
myos_sample_version_hash >"$MYOS_SAMPLE_VERSION"
./scripts/ci-registry.sh push sample
./scripts/ci-registry.sh pull sample | grep 'registry hit sample'
unset MYOS_CI_STORE_OUT

# Two producers with the same filename. Truncate the second archive
# after the stamps and sample.py, inside a file the freshness check omits.
cp -R store/ci-store-a store/ci-store-b
dd if=/dev/zero of=target/sample/data bs=1024 count=128 2>/dev/null
tar -cf full.tar target/.myos-sample-version target/.myos-sample-outputs target/sample/sample.py target/sample/data
set -- store/ci-store-b/*.tar.zst
dd if=full.tar bs=1024 count=32 2>/dev/null | zstd -q -c >"$1"
rm -rf target
./scripts/ci-registry.sh pull sample | grep 'registry hit sample'
./scripts/ci-registry.sh current sample

# With only the damaged download, a partial restore must force a rebuild.
mv store/ci-store-a aside
rm -rf target
./scripts/ci-registry.sh pull sample >log 2>&1
grep 'extract failed' log
test -f target/sample/sample.py
test ! -f "$MYOS_SAMPLE_VERSION"
test ! -f target/.myos-sample-outputs
if ./scripts/ci-registry.sh current sample; then
  echo "partial restore passed the freshness check" >&2
  exit 1
fi
