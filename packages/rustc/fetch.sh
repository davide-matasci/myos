#!/bin/sh
# Fetch the Rust compiler's source (versions.env) into target/rustc-src:
# the tarball of the pinned nightly, checked against its sha256, without
# what a build of the compiler and cargo never reads (the test suite, the
# books, GCC, and the parts of llvm-project that are not LLVM). On myos
# (MYOS_SELF_HOST) the .tar.gz of the same source, unpacked by Python: it
# has no xz there, and the system's tar no exclusions.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=packages/rustc/versions.env
. "$HERE/versions.env"
SRC="$ROOT/target/rustc-src"
TAR="$ROOT/target/rustc-nightly-src-$RUST_NIGHTLY.tar.xz"

if [ "$(cat "$SRC/.myos-fetched" 2>/dev/null)" = "$RUST_SRC_SHA256" ]; then
  exit 0
fi
want="nightly-$RUST_NIGHTLY"
have="$(sed -n 's/^channel = "\(.*\)"/\1/p' "$ROOT/rust-toolchain.toml")"
if [ "$have" != "$want" ]; then
  echo "error: packages/rustc/versions.env pins $want, rust-toolchain.toml $have" >&2
  exit 1
fi
echo "==> fetch the Rust compiler's source ($want)"
p=rustc-nightly-src
if [ -n "${MYOS_SELF_HOST-}" ]; then
  TAR="$ROOT/target/rustc-nightly-src-$RUST_NIGHTLY.tar.gz"
  if ! echo "$RUST_SRC_GZ_SHA256  $TAR" | sha256sum -c - >/dev/null 2>&1; then
    curl -fsSL --retry 4 -o "$TAR" "https://static.rust-lang.org/dist/$RUST_NIGHTLY/rustc-nightly-src.tar.gz"
    echo "$RUST_SRC_GZ_SHA256  $TAR" | sha256sum -c - >/dev/null
  fi
  rm -rf "$SRC"
  python3 "$ROOT/scripts/untar.py" "$TAR" "$SRC" 1 tests src/gcc src/doc \
    src/llvm-project/llvm/test src/llvm-project/clang src/llvm-project/lldb src/llvm-project/flang \
    src/llvm-project/mlir src/llvm-project/polly src/llvm-project/bolt src/llvm-project/libc \
    src/llvm-project/openmp
  rm -f "$TAR"
  printf '%s' "$RUST_SRC_SHA256" >"$SRC/.myos-fetched"
  exit 0
fi
if ! echo "$RUST_SRC_SHA256  $TAR" | sha256sum -c - >/dev/null 2>&1; then
  curl -fsSL --retry 4 -o "$TAR" "https://static.rust-lang.org/dist/$RUST_NIGHTLY/rustc-nightly-src.tar.xz"
  echo "$RUST_SRC_SHA256  $TAR" | sha256sum -c - >/dev/null
fi
rm -rf "$SRC"
mkdir -p "$SRC"
# Anchored: a vendored crate's own tests/ stays (cargo checks every file of
# a vendored crate against its checksum list).
tar -xJf "$TAR" -C "$SRC" --strip-components=1 --anchored \
  --exclude="$p/tests" --exclude="$p/src/gcc" --exclude="$p/src/doc" \
  --exclude="$p/src/llvm-project/llvm/test" --exclude="$p/src/llvm-project/clang" \
  --exclude="$p/src/llvm-project/lldb" --exclude="$p/src/llvm-project/flang" \
  --exclude="$p/src/llvm-project/mlir" --exclude="$p/src/llvm-project/polly" \
  --exclude="$p/src/llvm-project/bolt" --exclude="$p/src/llvm-project/libc" \
  --exclude="$p/src/llvm-project/openmp"
rm -f "$TAR"
printf '%s' "$RUST_SRC_SHA256" >"$SRC/.myos-fetched"
