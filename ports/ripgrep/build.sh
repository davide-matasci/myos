#!/bin/sh
# Cross-build full ripgrep (with PCRE2) for myos userspace → target/rg-*-unknown-myos.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=ports/ripgrep/versions.env
. "$ROOT/ports/ripgrep/versions.env"

# rust-lld on PATH (dtolnay toolchain layout); on myos
# (scripts/self-host.sh) the rustc app has it there.
if myos_self_host; then
  export PATH="$ROOT/target/newlib-bin:$PATH"
else
  RUST_LLD_BIN="$(rustc "+$MYOS_NIGHTLY" --print sysroot)/lib/rustlib/$(rustc "+$MYOS_NIGHTLY" -vV | awk '/host:/{print $2}')/bin"
  export PATH="$ROOT/target/newlib-bin:$RUST_LLD_BIN:$PATH"
fi

if myos_ripgrep_is_current || myos_port_reuse ripgrep; then
  echo "ripgrep ELFs up to date"
  for triple in $MYOS_USER_TRIPLES; do
    src="$ROOT/target/rg-${triple}"
    alias="$ROOT/target/coreutils-rg-${triple}"
    if [ -f "$src" ] && [ ! -f "$alias" ]; then
      cp "$src" "$alias"
    fi
  done
  exit 0
fi

if [ ! -d "$ROOT/target/myos-sysroot/lib/rustlib/x86_64-unknown-myos/lib" ]; then
  echo "Building myos sysroot first..."
  "$ROOT/toolchain/std/build-sysroot.sh"
fi

# PCRE2 is the pcre2 package's library (`PORT_DEPS`), built here too when
# it is not current.
"$(myos_port_dir pcre2)/build.sh"

RG="$ROOT/target/ripgrep-src"
# On myos the tree is the myos-src package's, prepared where the package
# was built, its crates in the package's vendor/; the link's path to
# newlib is this tree's.
if myos_self_host; then
  sed "s|-L../../target/newlib-|-L$ROOT/target/newlib-|" \
    "$ROOT/ports/ripgrep/cargo-config.toml" >"$RG/.cargo/config.toml"
else
  "$ROOT/ports/ripgrep/prepare.sh"
fi
TARGET_JSON_DIR="$ROOT/targets"

build_one() (
  triple="$1"
  arch="${triple%%-*}"
  target_json="$TARGET_JSON_DIR/${triple}.json"
  target_dir="$ROOT/target/ripgrep-build-${triple}"
  out="$ROOT/target/rg-${triple}"
  pcre2="$ROOT/target/pcre2-${arch}"

  # Started over when the sysroot, newlib or target spec changed.
  myos_cargo_target_dir "$triple" "$target_dir"
  # Scrub stale pcre2-sys build-script outputs so PCRE2_LIB_DIR link lines apply.
  rm -rf "$target_dir"/*/release-myos/build/pcre2-sys-*          "$target_dir"/release-myos/build/pcre2-sys-* 2>/dev/null || true
  echo "==> ripgrep ($triple, features=pcre2)"
  (
    cd "$RG"
    unset RUSTC
    export PCRE2_LIB_DIR="$pcre2/lib"
    export PCRE2_INCLUDE_DIR="$pcre2/include"
    export PCRE2_SYS_STATIC=1
    # Host build scripts still need a working CC; pcre2-sys short-circuits via PCRE2_LIB_DIR.
    myos_cargo build \
      --profile release-myos \
      --features pcre2 \
      --target "$target_json" \
      --bin rg \
      --target-dir "$target_dir"
  )
  bin="$target_dir/${triple}/release-myos/rg"
  if [ ! -f "$bin" ]; then
    # cargo may place profile dir as release-myos or under release with rename
    bin="$target_dir/${triple}/release/rg"
  fi
  if [ ! -f "$bin" ]; then
    echo "error: rg binary missing under $target_dir/${triple}" >&2
    find "$target_dir/${triple}" -name rg -type f 2>/dev/null | head
    exit 1
  fi
  cp "$bin" "$out"
  # Packed by CI via the existing `target/coreutils-*` glob (workflow edits
  # need `workflow` OAuth scope; boot matrix rebuilds aarch64/riscv kernels).
  cp "$bin" "$ROOT/target/coreutils-rg-${triple}"
  echo "rg -> $out ($(du -h "$out" | awk '{print $1}'))"
)

for triple in $MYOS_USER_TRIPLES; do
  build_one "$triple"
done

myos_self_host || echo "$(myos_ripgrep_version_hash)" >"$MYOS_RIPGREP_VERSION"
