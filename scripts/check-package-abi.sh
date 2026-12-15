#!/bin/sh
# Exercise the same stamp functions CI and local builds call. The only
# stand-in is the registry: non-SDK dependencies have fixed output hashes.
#
#   scripts/check-package-abi.sh        the key rules (CI's ports plan)
#   scripts/check-package-abi.sh sdk    the SDKs' interfaces (CI's build job)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"

# `sdk`: the packages are no longer keyed on the SDKs' headers and symbols,
# so nothing rebuilds them when those change. Each SDK's interface as the
# tree builds it (newlib, mlibc and libc++ are built or pulled by now) is
# compared with the one its generation was reviewed against
# (toolchain/package-sdk.env): a change is a decision, not an oversight.
if [ "${1:-}" = sdk ]; then
  status=0
  for sdk in newlib mlibc libcxx; do
    want="$(sed -n "s/^$sdk=//p" "$ROOT/toolchain/package-sdk.env")"
    have="$(myos_dep_hash "$sdk" compile)"
    case "$have" in
      "outputs-compile:$sdk:"*) have="${have##*:}" ;;
      *)
        echo "error: the interface of $sdk is not known: build it first ($have)" >&2
        status=1
        continue ;;
    esac
    if [ "$have" != "$want" ]; then
      {
        echo "error: the interface of $sdk changed (its headers, or the symbols its libraries define)."
        echo "  The packages built against the old one are kept unless its generation changes:"
        echo "  bump $sdk in toolchain/package-abi.env if they cannot be (docs/ports.md,"
        echo "  \"Toolchain compatibility\"), then record the new interface in toolchain/package-sdk.env:"
        echo "    $sdk=$have"
      } >&2
      status=1
    fi
  done
  [ "$status" -ne 0 ] || echo "check-package-abi: the SDKs' interfaces are the recorded ones"
  exit "$status"
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# The checkout without its build output: every file a key is made of.
for entry in "$ROOT"/*; do
  [ "${entry##*/}" = target ] || cp -R "$entry" "$tmp/"
done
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
  fn="myos_$(printf '%s' "$1" | tr - _)_version_hash"
  key="$("$fn")"
  [ "${#key}" = 64 ] || { echo "$1: invalid key $key" >&2; exit 1; }
  echo "$key"
)

# Every package follows the rules, not those four alone: its key is defined
# while the SDKs' outputs are not known (it reads none of them), a new CI
# compiler leaves it and a kernel generation changes it. The exceptions are
# named here: a package keyed as an image program (the source tree; the
# libc's own tests, which are of the libc the tree builds), and one that
# holds no binary of myos's, which no generation changes.
image_keyed=" myos-src os-test "
no_binary=" acme meson rust x11-fonts "
packages="$(sh "$ROOT/scripts/ports.sh" --build-list package | cut -d ' ' -f 1)"
mkdir "$tmp/keys"
for port in $packages; do
  case "$image_keyed" in *" $port "*) continue ;; esac
  stamp "$port" >"$tmp/keys/$port"
done
# $1: `same` or `changed`, of the packages that hold binaries.
check_all() (
  for port in $packages; do
    case "$image_keyed" in *" $port "*) continue ;; esac
    want="$1"
    case "$no_binary" in *" $port "*) want=same ;; esac
    key="$(stamp "$port")"
    if [ "$want" = same ]; then
      [ "$key" = "$(cat "$tmp/keys/$port")" ] || { echo "$port: needless rebuild" >&2; exit 1; }
    else
      [ "$key" != "$(cat "$tmp/keys/$port")" ] || { echo "$port: stale key" >&2; exit 1; }
    fi
  done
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
check_all same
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
check_all changed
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

# Exercise the actual plan and pull with a tiny single-arch LLVM artifact.
# The fake registry accepts only the pinned digest, never a tag or a push.
cp "$original" "$policy"
cp "$ROOT/toolchain/libcxx/versions.env" "$tmp/toolchain/libcxx/"
cp "$ROOT/scripts/ci-registry.sh" "$ROOT/scripts/ports.sh" "$tmp/scripts/"
mkdir -p "$tmp/toolchain/std" "$tmp/bin" "$tmp/archive/target/llvm-x86_64/bin"
cp "$ROOT/toolchain/std/lib.sh" "$tmp/toolchain/std/"
unset GITHUB_TOKEN GH_TOKEN MYOS_CI_STORE MYOS_CI_STORE_OUT
export MYOS_ORAS_BINDIR="$tmp/bin" RUNNER_TEMP="$tmp" GITHUB_REPOSITORY=test/myos
cd "$tmp"
key="$(cat llvm)"
old="$(printf old | sha256sum | cut -d ' ' -f1)"
digest="sha256:$(printf manifest | sha256sum | cut -d ' ' -f1)"
echo "llvm:x86_64 $key $old $digest" >scripts/ci-package-migration.txt
export EXPECT_REF="ghcr.io/test/myos/ci-llvm-x86_64@$digest"
export EXPECT_OUTPUTS="$old compile=$key"
echo "$old" >archive/target/.myos-llvm-x86_64-version
echo "$old $EXPECT_OUTPUTS" >archive/target/.myos-llvm-x86_64-outputs
touch archive/target/llvm-x86_64/bin/llvm
tar --zstd -cf llvm.tar.zst -C archive target
cat >bin/oras <<'EOF'
#!/bin/sh
case "$1" in
  manifest)
    [ "$3" = "$EXPECT_REF" ] || exit 1
    printf '{"annotations":{"org.myos.ci.outputs":"%s"}}\n' "$EXPECT_OUTPUTS" ;;
  pull)
    [ "$2" = "$EXPECT_REF" ] || exit 1
    cp llvm.tar.zst "$4/" ;;
  *) exit 1 ;;
esac
EOF
chmod +x bin/oras
for publish in false true; do
  export MYOS_CI_REGISTRY_PUSH="$publish"
  sh scripts/ci-registry.sh plan llvm:x86_64 >plan
  [ ! -s plan ]
  sh scripts/ci-registry.sh pull llvm:x86_64 | grep -q '^registry hit .*ABI migration'
  [ "$(cat target/.myos-llvm-x86_64-version)" = "$key" ]
  [ "$(cat target/.myos-llvm-x86_64-outputs)" = "$key $EXPECT_OUTPUTS" ]
done
# Neither another arch nor a new SDK generation can use that digest.
if sh scripts/ci-registry.sh exists llvm:aarch64; then exit 1; fi
bump mlibc
sh scripts/ci-registry.sh plan llvm:x86_64 | grep -q '^llvm:x86_64 missing$'

# Keep the simulated LLVM builds and pushes out of the real plan's log.
if ! sh "$ROOT/scripts/check-package-cache.sh" >cache.log 2>&1; then
  cat cache.log >&2
  exit 1
fi
echo 'check-package-abi: local freshness and registry repair tests passed'
