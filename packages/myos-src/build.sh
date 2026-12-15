#!/bin/sh
# The myos-src package: target/myos-src, the source of this checkout made
# buildable offline.
#
#   the tree        every checked-in file (git ls-files)
#   target/         the crates the tree patches, as their prepare scripts
#                   leave them (acpi, smoltcp), mlibc's source as its
#                   fetch and patch scripts leave it, and LibreSSL's, which
#                   `http` links, as its fetch script leaves it; with the
#                   stamps that tell the scripts there is nothing to fetch.
#                   The sources of the ports a build on myos makes (oksh,
#                   sbase, ubase, dropbear, curl, zlib, Limine's tool,
#                   ripgrep with PCRE2 and the crates it patches), as
#                   their fetch and prepare scripts leave them.
#                   And Rust's library with myos in it (rust-std-patch:
#                   the pinned nightly's rust-src as toolchain/std patches
#                   it, with the crates it vendors), which the std of the
#                   std programs is built from
#   vendor/         every crate of every workspace in the tree (cargo
#                   vendor: the root's, each module's, each program's)
#                   and of ripgrep's
#   Cargo.lock      beside each workspace's manifest: the versions vendor/
#                   holds (the repository keeps no lock file)
#   .cargo/config.toml   the tree's, with crates.io replaced by vendor/
#
# The crates come from crates.io at build time, LibreSSL and the ports from
# their mirrors and the library from the toolchain rustup installed, as in any build of
# the tree; nothing of them is checked in.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=ports/ripgrep/versions.env
. "$ROOT/ports/ripgrep/versions.env"

if myos_myos_src_is_current || myos_port_reuse myos-src; then
  echo "myos-src up to date"
  exit 0
fi
for tool in git cargo tar curl patch python3; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool not found (README.md)" >&2
    exit 1
  fi
done

OUT="$ROOT/target/myos-src"
rm -rf "$OUT"
mkdir -p "$OUT"
echo "==> myos-src: the tree"
(cd "$ROOT" && git -c safe.directory="$ROOT" ls-files -z | tar --null -T - -cf -) | tar -xf - -C "$OUT"

echo "==> myos-src: the patched crates"
sh "$OUT/modules/acpi/crate/prepare.sh"
sh "$OUT/user/net/smoltcp/prepare.sh"

# newlib as its fetch and patch scripts leave it, without the history.
echo "==> myos-src: newlib's source"
"$ROOT/toolchain/newlib/fetch.sh"
mkdir -p "$OUT/target/newlib-src"
(cd "$ROOT/target/newlib-src" && tar --exclude=./.git -cf - .) | tar -xf - -C "$OUT/target/newlib-src"
sh "$OUT/toolchain/newlib/patch.sh" >/dev/null

# mlibc as its fetch and patch scripts leave it (the subprojects in place,
# the myos sysdeps installed), and the compiler-rt builtins its build
# compiles. A link of the tree is copied as the file it names.
echo "==> myos-src: mlibc's source"
"$ROOT/toolchain/mlibc/fetch.sh" >/dev/null
"$ROOT/toolchain/mlibc/patch.sh" >/dev/null
mkdir -p "$OUT/target/mlibc-src" "$OUT/target/mlibc-compiler-rt"
(cd "$ROOT/target/mlibc-src" && tar -h --exclude=.git -cf - .) | tar -xf - -C "$OUT/target/mlibc-src"
(cd "$ROOT/target/mlibc-compiler-rt" && tar -cf - .) | tar -xf - -C "$OUT/target/mlibc-compiler-rt"

echo "==> myos-src: LibreSSL's source"
sh "$OUT/ports/libressl/fetch.sh"

# The ports a build on myos makes (scripts/self-host.sh), each as its
# build script takes it: fetched, and patched where the port has a prepare
# script, without the history, the tests and the manuals.
echo "==> myos-src: the ports' sources"
# port_tree DIR [FILE...]: target/DIR of this checkout into the package's,
# whole or the files named.
port_tree() (
  dir="$1"
  shift
  [ $# -gt 0 ] || set -- .
  mkdir -p "$OUT/target/$dir"
  (cd "$ROOT/target/$dir" && tar --exclude=./.git -cf - "$@") | tar -xf - -C "$OUT/target/$dir"
)
for port in oksh sbase ubase dropbear; do
  "$ROOT/ports/$port/prepare.sh" >/dev/null
  port_tree "$port-myos-build"
done
"$ROOT/ports/curl/fetch.sh" >/dev/null
port_tree curl-src COPYING include lib src .myos-curl-version
"$ROOT/ports/zlib/fetch.sh" >/dev/null
(cd "$ROOT/target/zlib-src" && port_tree zlib-src LICENSE README ./*.c ./*.h)
"$ROOT/ports/limine/fetch.sh" >/dev/null
port_tree limine-src LICENSE limine.c limine-bios-hdd.h .version
# ripgrep: its tree as prepare.sh leaves it (the myos profile and patches,
# the lock file its crates are vendored by, below), the crates it takes
# from target/patched-crates, and PCRE2's library sources.
"$ROOT/ports/ripgrep/prepare.sh" >/dev/null
port_tree ripgrep-src
for crate in errno libc rustix getrandom; do
  (cd "$ROOT/target/patched-crates" && port_tree patched-crates "$crate"-[0-9]*)
done
# A build script's crates are built for the system the build runs on,
# which on myos is rustc's own target, on mlibc: the libc crate gets that
# flavour too (the patch std's copy and rustc's have), beside the newlib
# one ripgrep itself is built with.
(cd "$OUT"/target/patched-crates/libc-[0-9]* \
  && patch -p1 -s --no-backup-if-mismatch -F0 -i "$ROOT/toolchain/std/patches/libc-myos.patch")
"$(myos_port_dir pcre2)/fetch.sh" >/dev/null
port_tree pcre2-src LICENCE.md src

echo "==> myos-src: Rust's library"
python3 "$OUT/toolchain/std/patches/wire-myos.py" "$OUT/target/rust-std-patch/library" \
  "$(rustc "+$MYOS_NIGHTLY" --print sysroot)/lib/rustlib/src/rust/library" >/dev/null

# Every workspace: the root's, and each manifest that is one of its own
# (the modules and the programs, which kernel/build.rs builds apart).
echo "==> myos-src: the crates"
cd "$OUT"
set --
for m in $(find kernel modules user -name Cargo.toml | sort); do
  if grep -q '^\[workspace\]' "$m"; then
    set -- "$@" -s "$m"
  fi
done
cargo vendor --versioned-dirs "$@" -s target/ripgrep-src/Cargo.toml vendor >"$OUT/.vendor.toml" 2>"$OUT/.vendor.log" \
  || { tail -20 "$OUT/.vendor.log" >&2; exit 1; }
# pcre2-sys with the build script ripgrep's prepare.sh gives it (the
# prebuilt PCRE2), whatever the registry's copy had when it was vendored.
python3 - "vendor/pcre2-sys-$PCRE2_SYS_VERSION" "$ROOT/ports/ripgrep/pcre2-sys-build.rs" <<'PY'
import hashlib, json, shutil, sys

crate, build_rs = sys.argv[1:]
shutil.copy(build_rs, crate + "/build.rs")
path = crate + "/.cargo-checksum.json"
sums = json.load(open(path))
sums["files"]["build.rs"] = hashlib.sha256(open(build_rs, "rb").read()).hexdigest()
json.dump(sums, open(path, "w"))
PY
{
  printf '\n# packages/myos-src/build.sh: the crates of the tree are in vendor/.\n'
  sed -n '/^\[source/,$p' "$OUT/.vendor.toml"
} >>"$OUT/.cargo/config.toml"
rm -f "$OUT/.vendor.toml" "$OUT/.vendor.log"
grep -q '^directory = "vendor"$' "$OUT/.cargo/config.toml" \
  || { echo "error: cargo vendor named no vendor directory" >&2; exit 1; }

myos_myos_src_version_hash >"$MYOS_MYOS_SRC_VERSION"
echo "myos-src -> $OUT ($(find "$OUT/vendor" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ') crates)"
