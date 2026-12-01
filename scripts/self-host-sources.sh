#!/bin/sh
# self-host-sources.sh: fetch and patch, in this tree's target/, the
# sources a build on myos takes (scripts/self-host.sh), on myos itself.
#
# What the myos-src package carries beside the tree, made from a plain
# checkout instead, by the scripts a build machine runs: each upstream at
# its pin (versions.env), with the tree's patches. Needs the network, and
# the patch app beside the build's (get-myos patch). The crates are not
# vendored: cargo takes them from crates.io as it builds.
#
#   git repositories   one commit each, over Python's HTTP
#                      (scripts/fetch-rev.sh: myos's git has no HTTPS)
#   tarballs           curl, sha256sum, Python's tarfile (scripts/untar.py)
#   patches            patch
#   Rust's library     the pinned nightly's rust-src, from
#                      static.rust-lang.org, as toolchain/std patches it
#
# scripts/self-host.sh runs it, in the view of the apps, when the tree has
# no vendor/ (the package's has).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=toolchain/std/lib.sh
. "$ROOT/toolchain/std/lib.sh"
cd "$ROOT"
mkdir -p target

for tool in curl sha256sum awk patch python3 cargo; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "self-host: $tool not found (the sources are fetched with the patch, awk, python and rustc apps)" >&2
    exit 1
  fi
done

# step WHAT COMMAND...: the command's output only when it fails.
step() {
  _s_what="$1"
  shift
  echo "self-host: fetching $_s_what"
  "$@" >target/sources.log 2>&1 || { tail -n 40 target/sources.log >&2; exit 1; }
}

# The two crates the tree patches.
step "the acpi crate" sh modules/acpi/crate/prepare.sh
step "smoltcp" sh user/net/smoltcp/prepare.sh

step "newlib" sh toolchain/newlib/fetch.sh
step "newlib (the myos port)" sh toolchain/newlib/patch.sh
step "mlibc" sh toolchain/mlibc/fetch.sh
step "mlibc (the myos port)" sh toolchain/mlibc/patch.sh
step "LibreSSL" sh ports/libressl/fetch.sh
for port in oksh sbase ubase dropbear; do
  step "$port" sh "ports/$port/prepare.sh"
done
step "curl" sh ports/curl/fetch.sh
step "zlib" sh ports/zlib/fetch.sh
step "Limine" sh ports/limine/fetch.sh
step "PCRE2" sh packages/pcre2/fetch.sh

# ripgrep, and the crates it takes patched. A build script's crates are
# built for the system the build runs on, rustc's own target, on mlibc: the
# libc crate gets that flavour too (the patch std's copy and rustc's
# have), beside the newlib one ripgrep itself is built with.
step "ripgrep" sh ports/ripgrep/prepare.sh
libc_crate="$(echo target/patched-crates/libc-[0-9]*)"
if [ ! -d "$libc_crate/src/new/mlibc" ]; then
  step "the libc crate's mlibc flavour" patch -d "$libc_crate" -p1 -s -F0 -i "$ROOT/toolchain/std/patches/libc-myos.patch"
fi

# Rust's library: rust-src of the pinned nightly (rustup's component, by
# the name and the checksum its server gives), then myos in it.
rust_src() (
  date="${MYOS_NIGHTLY#nightly-}"
  url="https://static.rust-lang.org/dist/$date/rust-src-nightly.tar.gz"
  dest="$ROOT/target/rust-src"
  if [ "$(cat "$dest/.myos-date" 2>/dev/null)" = "$date" ]; then
    return 0
  fi
  rm -rf "$dest"
  tgz="$ROOT/target/rust-src-$date.tar.gz"
  curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 -o "$tgz" "$url"
  sum="$(curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 "$url.sha256" | cut -d' ' -f1)"
  echo "$sum  $tgz" | sha256sum -c -
  # rust-src-nightly/rust-src/lib/rustlib/src/rust/library: library alone.
  python3 "$ROOT/scripts/untar.py" "$tgz" "$dest" 6
  rm -f "$tgz"
  [ -d "$dest/library/std" ] || { echo "error: no library in $url" >&2; exit 1; }
  echo "$date" >"$dest/.myos-date"
)
step "Rust's library ($MYOS_NIGHTLY)" rust_src
# Patched whole or not at all: the stamp is what the patches are.
wired="$MYOS_NIGHTLY $(cat toolchain/std/patches/wire-myos.py toolchain/std/patches/*.patch | sha256sum | cut -d' ' -f1)"
if [ "$(cat target/rust-std-patch/.myos-wired 2>/dev/null)" != "$wired" ]; then
  rm -f target/rust-std-patch/.myos-wired
  step "Rust's library (myos in it)" python3 toolchain/std/patches/wire-myos.py \
    "$ROOT/target/rust-std-patch/library" "$ROOT/target/rust-src/library"
  echo "$wired" >target/rust-std-patch/.myos-wired
fi
rm -f target/sources.log
echo "self-host: the sources are in $ROOT/target"
