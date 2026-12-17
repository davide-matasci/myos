#!/bin/sh
# The ports' cache keys and the interface versions (docs/ports.md "Cache
# keys"): what is built against a library port (another library port, a
# pinned program) follows its PORT_INTERFACE and its pins and nothing else
# of it; a program follows the bytes of what it links. Run on the host, in
# seconds, with no network and nothing built.
#
# Usage: ./scripts/test-port-keys.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="$ROOT/scripts/myos-c-userspace-lib.sh"
failed=0

fail() {
  echo "FAIL: $*" >&2
  failed=1
}

# A copy of the checkout to change (without what is built or fetched).
copy="$(mktemp -d "${TMPDIR:-/tmp}/myos-port-keys.XXXXXX")"
trap 'rm -rf "$copy"' EXIT
tar -C "$ROOT" --exclude=./target --exclude=./.git -cf - . | tar -C "$copy" -xf -

# The key of PORT in the copy as it is now. A dependency taken by its bytes
# (myos_dep_hash) has none here, where nothing is built: the hash of its
# outputs is $BYTES, the same for every one, so that a case can change
# the bytes of everything at once and nothing else.
BYTES=0
key() (
  ROOT="$copy"
  # shellcheck source=scripts/myos-c-userspace-lib.sh
  . "$copy/scripts/myos-c-userspace-lib.sh"
  # shellcheck source=toolchain/std/lib.sh
  . "$copy/toolchain/std/lib.sh"
  myos_dep_hash() { printf 'outputs:%s:%s:%s\n' "$1" "${2:-}" "$BYTES"; }
  "myos_$(printf '%s' "$1" | tr - _)_version_hash" 2>/dev/null
)

# `<port>=<key>` of the ports the cases below follow: libraries low and
# high in the stack, the two pinned programs, and a program.
WATCHED="libcxx sqlite glib webkitgtk llvm rustc surf"
keys() (
  for port in $WATCHED; do
    printf '%s=%s\n' "$port" "$(key "$port")"
  done
)

# The ports of $WATCHED whose key differs between the lists $1 and $2.
moved() (
  out=""
  for port in $WATCHED; do
    a="$(printf '%s\n' "$1" | sed -n "s/^$port=//p")"
    b="$(printf '%s\n' "$2" | sed -n "s/^$port=//p")"
    [ "$a" = "$b" ] || out="$out $port"
  done
  printf '%s' "${out# }"
)

# expect WHAT WANT GOT
expect() {
  [ "$2" = "$3" ] || fail "$1: expected '$2', got '$3'"
}

# Put the copy back as the checkout has FILE.
restore() {
  cp "$ROOT/$1" "$copy/$1"
}

# ---- A port's key function and the descriptors agree ------------------------
#
# A library port (PORT_LIBRARY=1) is taken by its interface version
# (myos_dep_interface) by the other library ports and the pinned programs
# (PORT_PINNED=1), and by its bytes (myos_dep_hash) by every other
# program; a port that is no library is always taken by its bytes. And
# every library port a port names in PORT_DEPS is in its key, one way or
# the other: a program follows the bytes of every library it links.
(
  ROOT="$copy"
  # shellcheck source=scripts/ports.sh
  . "$copy/scripts/ports.sh"
  libraries=" "
  for port in $(myos_port_names all); do
    myos_port_load "$port"
    [ "$PORT_LIBRARY" != 1 ] || libraries="$libraries$port "
  done
  for port in $(myos_port_names all); do
    myos_port_load "$port"
    case "$PORT_INTERFACE" in
      ""|0*|*[!0-9]*) echo "$port: PORT_INTERFACE=$PORT_INTERFACE is not a version" ;;
    esac
    if [ "$PORT_LIBRARY" = 1 ] && [ "$PORT_PINNED" = 1 ]; then
      echo "$port: PORT_PINNED is for a program; a library port is keyed so already"
    fi
    for export in $PORT_EXPORTS; do
      (myos_port_load "$export" 2>/dev/null) || echo "$port: PORT_EXPORTS names $export, which is no port"
    done
    fn="myos_$(printf '%s' "$port" | tr - _)_version_hash"
    body="$(awk -v fn="$fn() " 'index($0, fn) == 1 { on = 1 } on { print } on && /^[})]$/ { exit }' "$LIB")"
    [ -n "$body" ] || continue
    by_interface="$(printf '%s\n' "$body" | sed -n 's/^ *myos_dep_interface \([a-z0-9-]*\).*/\1/p' | tr '\n' ' ')"
    by_bytes="$(printf '%s\n' "$body" | sed -n 's/^ *myos_dep_hash \([a-z0-9-]*\).*/\1/p' | tr '\n' ' ')"
    versioned=0
    { [ "$PORT_LIBRARY" = 1 ] || [ "$PORT_PINNED" = 1 ]; } && versioned=1
    for dep in $by_interface; do
      [ "$versioned" = 1 ] || echo "$port: $fn takes $dep by its interface version, but the port is neither PORT_LIBRARY=1 nor PORT_PINNED=1"
      case "$libraries" in
        *" $dep "*) ;;
        *) echo "$port: $fn takes $dep by an interface version, and $dep is no library port" ;;
      esac
    done
    for dep in $by_bytes; do
      case "$libraries" in
        *" $dep "*) [ "$versioned" = 0 ] || echo "$port: a library or pinned port, but $fn takes the library $dep by its bytes" ;;
      esac
    done
    for dep in $PORT_DEPS; do
      case "$libraries" in *" $dep "*) ;; *) continue ;; esac
      case " $by_interface$by_bytes" in
        *" $dep "*) ;;
        *) echo "$port: PORT_DEPS names the library $dep, and $fn does not take it" ;;
      esac
    done
  done
) >"$copy/.said" 2>&1 || fail "the descriptors could not be read: $(cat "$copy/.said")"
[ ! -s "$copy/.said" ] || fail "$(cat "$copy/.said")"

# ---- What moves a key, and what does not ------------------------------------

base="$(keys)"
case "$base" in
  *=unknown-*|*=|*="
"*) fail "a key is undefined: $base" ;;
esac
mlibc="$(key mlibc)"

# A fix in the libc's C, a declaration its headers gain: mlibc is another
# build, and nothing built against its interface is.
echo '/* a fix */' >>"$copy/toolchain/libmyos/fdio.c"
echo 'int a_function_it_gains(void);' >>"$copy/toolchain/mlibc/sysdeps/myos/include/abi-bits/termios.h"
[ "$(key mlibc)" != "$mlibc" ] || fail "a change to mlibc's sources left mlibc's key the same"
expect "a change to mlibc's sources with its interface version unchanged" "" "$(moved "$base" "$(keys)")"
restore toolchain/libmyos/fdio.c
restore toolchain/mlibc/sysdeps/myos/include/abi-bits/termios.h

# The bytes of everything change (the libc's among them): the programs
# follow, and the libraries that hold a copy of another port's files; the
# libraries built against interfaces alone and LLVM's compiler stay. The
# Rust compiler follows LibreSSL's and the llvm port's.
BYTES=1
expect "the bytes of every dependency changed" "glib webkitgtk rustc surf" "$(moved "$base" "$(keys)")"
BYTES=0

# mlibc's interface version bumped: every library and both compilers. (The
# program follows mlibc's bytes, which a real bump changes.)
sed 's/^PORT_INTERFACE=.*/PORT_INTERFACE=2/' "$ROOT/toolchain/mlibc/port.env" >"$copy/toolchain/mlibc/port.env"
grep '^PORT_INTERFACE=2$' "$copy/toolchain/mlibc/port.env" >/dev/null || fail "toolchain/mlibc/port.env states no PORT_INTERFACE"
expect "mlibc's interface version bumped" "libcxx sqlite glib webkitgtk llvm rustc" "$(moved "$base" "$(keys)")"
restore toolchain/mlibc/port.env

# A port with no line of its own is at version 1; stating another moves
# what is built against it, and only that (LLVM is not built against GLib).
echo 'PORT_INTERFACE=2' >>"$copy/packages/glib/port.env"
expect "glib's interface version stated" "glib webkitgtk" "$(moved "$base" "$(keys)")"
restore packages/glib/port.env

# Another upstream version is another interface by itself: a setting of
# libc++'s pins (LLVM's) moves what is built against libc++.
echo 'LLVM_VERSION=another' >>"$copy/toolchain/libcxx/versions.env"
expect "libc++'s pin changed" "libcxx webkitgtk llvm rustc" "$(moved "$base" "$(keys)")"
restore toolchain/libcxx/versions.env

# A comment in the pins is no version: GLib is another build (the file is
# its own), nothing built against it is.
echo '# a note' >>"$copy/packages/glib/versions.env"
expect "a comment in glib's pins" "glib" "$(moved "$base" "$(keys)")"
restore packages/glib/versions.env

# The interface of a port carries what it exports (PORT_EXPORTS): GLib's
# stage holds zlib's header, so another zlib moves what compiles against
# GLib. (GLib itself follows zlib's bytes.)
echo 'ZLIB_VERSION=another' >>"$copy/ports/zlib/versions.env"
expect "the pin of zlib, which glib exports" "webkitgtk" "$(moved "$base" "$(keys)")"
restore ports/zlib/versions.env

# The pins of what is only linked are no part of an interface
# (PORT_LINK_PINS): another glib-networking, GIO's TLS backend in
# libsoup's stage, leaves WebKit's build alone (#664); another libsoup
# does not.
soup="$(key libsoup)"
echo 'GLIB_NETWORKING_VERSION=another' >>"$copy/packages/libsoup/versions.env"
[ "$(key libsoup)" != "$soup" ] || fail "another glib-networking left libsoup's key the same"
expect "the pin of glib-networking, which WebKit only links" "" "$(moved "$base" "$(keys)")"
echo 'LIBSOUP_VERSION=another' >>"$copy/packages/libsoup/versions.env"
expect "libsoup's pin changed" "webkitgtk" "$(moved "$base" "$(keys)")"
restore packages/libsoup/versions.env

# Where a port's directory is says nothing of its interface: a package
# that becomes an image port is another build, and nothing over it is.
mv "$copy/packages/sqlite" "$copy/ports/sqlite"
expect "sqlite moved from packages/ to ports/" "sqlite" "$(moved "$base" "$(keys)")"
mv "$copy/ports/sqlite" "$copy/packages/sqlite"

# A version that is none leaves the keys over it undefined, never a guess.
echo 'PORT_INTERFACE=two' >>"$copy/packages/glib/port.env"
case "$(key webkitgtk)" in
  unknown-*) ;;
  *) fail "a PORT_INTERFACE that is no number gave webkitgtk a key" ;;
esac
restore packages/glib/port.env

expect "the copy put back" "" "$(moved "$base" "$(keys)")"

# ---- The keys before (scripts/registry-keys-before) -------------------------
#
# `<port> <key> <key before>`: a port with a descriptor, two keys.
awk '
  /^#/ || !NF { next }
  NF != 3 || $2 !~ /^[0-9a-f]+$/ || length($2) != 64 || $3 !~ /^[0-9a-f]+$/ || length($3) != 64 || $2 == $3 {
    print "line " NR ": not `<port> <key> <key before>`"; next }
  { print "port " $1 }' "$ROOT/scripts/registry-keys-before" | while read -r kind what; do
  case "$kind" in
    port) (ROOT="$copy"; . "$copy/scripts/ports.sh"; myos_port_load "$what" 2>/dev/null) || echo "no port named $what" ;;
    *) echo "$kind $what" ;;
  esac
done >"$copy/.said"
[ ! -s "$copy/.said" ] || fail "scripts/registry-keys-before: $(cat "$copy/.said")"

if [ "$failed" = 0 ]; then
  echo "the ports' keys: ok"
fi
exit "$failed"
