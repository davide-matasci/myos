#!/bin/sh
# Exercise local packaging and registry repairs with a tiny per-arch port.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir -p scripts toolchain/std toolchain/libcxx packages/llvm bin target
cp "$ROOT/scripts/ci-registry.sh" "$ROOT/scripts/prepare-packages.sh" "$ROOT/scripts/ports.sh" \
  "$ROOT/scripts/myos-c-userspace-lib.sh" "$ROOT/scripts/outputs-hash.py" scripts/
cp "$ROOT/toolchain/std/lib.sh" toolchain/std/
cp "$ROOT/toolchain/libcxx/versions.env" toolchain/libcxx/
cp "$ROOT/toolchain/package-abi.env" toolchain/
cp "$ROOT/packages/llvm/port.env" packages/llvm/
: >scripts/ci-package-migration.txt
cat >packages/llvm/build.sh <<'EOF'
#!/bin/sh
set -euo pipefail
[ "$MYOS_LLVM_ARCHES" = x86_64 ]
echo build >>builds
[ -z "${SKIP_STAMP:-}" ] || exit 0
ROOT="$PWD"
. scripts/myos-c-userspace-lib.sh
mkdir -p target/llvm-x86_64/bin
touch target/llvm-x86_64/bin/llvm
myos_llvm_version_hash >target/.myos-llvm-x86_64-version
EOF

prepare() { sh scripts/prepare-packages.sh x86_64; }
prepare
prepare
[ "$(cat builds)" = build ]
stamp=target/.myos-llvm-x86_64-version
echo stale >"$stamp"
if SKIP_STAMP=1 prepare 2>stale.log; then exit 1; fi
grep -q 'still stale' stale.log
prepare

# An archive missing the binary. Only a pull of this digest can authorize
# repair, and both tag checks must still return it.
tar --zstd -cf incomplete.tar.zst "$stamp"
echo '{}' >manifest
export DIGEST="sha256:$(sha256sum <manifest | cut -d ' ' -f1)"
export MYOS_ORAS_BINDIR="$tmp/bin" RUNNER_TEMP="$tmp" GITHUB_REPOSITORY=test/myos
export MYOS_CI_REGISTRY_PUSH=true GITHUB_TOKEN=fake
unset MYOS_CI_STORE MYOS_CI_STORE_OUT
cat >bin/oras <<'EOF'
#!/bin/sh
set -euo pipefail
case "$1" in
  login) cat >/dev/null ;;
  manifest) [ "$#" = 5 ] && cp manifest "$5" || exit 1 ;;
  pull)
    [ "$2" = "ghcr.io/test/myos/ci-llvm-x86_64@$DIGEST" ]
    [ -z "${FAIL_PULL:-}" ] || exit 1
    cp incomplete.tar.zst "$4/" ;;
  resolve)
    case "${STATE:-}" in
      offline) echo 'timeout' >&2; exit 1 ;;
      absent) echo 'failed to resolve digest: tag: not found' >&2; exit 1 ;;
      race)
        if [ -e checked ]; then echo "sha256:other"; exit 0; fi
        touch checked ;;
    esac
    echo "$DIGEST" ;;
  push) echo "$2" >>"$RUNNER_TEMP/pushed" ;;
  *) exit 1 ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >bin/curl
chmod +x bin/oras bin/curl
registry() { sh scripts/ci-registry.sh "$1" llvm:x86_64; }
FAIL_PULL=1 registry pull | grep -q 'pull failed'
registry push | grep -q 'already present'
if STATE=offline registry push 2>offline.log; then exit 1; fi
grep -q timeout offline.log
rm -r target/llvm-x86_64
registry pull | grep 'missing member target/llvm-x86_64$'
prepare
cp toolchain/package-abi.env original
awk -F= '$1 == "kernel" {print "kernel=" ($2+1); next} {print}' original >toolchain/package-abi.env
prepare
registry push | grep -q 'already present'
cp original toolchain/package-abi.env
prepare
STATE=race registry push | grep -q 'pushed meanwhile'
[ ! -e pushed ]
registry push
[ "$(cat pushed)" = "ghcr.io/test/myos/ci-llvm-x86_64:$(cat "$stamp")" ]
STATE=absent registry push
[ "$(wc -l <pushed)" -eq 2 ]
