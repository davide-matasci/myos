#!/bin/sh
# The ports' cache keys and the interface versions (docs/ports.md "Cache
# keys"): what is built against a library port (another library port, a
# pinned program) follows its PORT_INTERFACE and nothing else of it; a
# program follows the bytes of what it links; and a library port's
# sources do not change under a version without the record saying so
# (scripts/port-interfaces). Run on the host, in seconds, with no network
# and nothing built; CI's plan runs it before it asks for anything by key.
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
  # The descriptors read once, not by every function that asks.
  myos_ports_lib
  myos_dep_hash() { printf 'outputs:%s:%s:%s\n' "$1" "${2:-}" "$BYTES"; }
  for port in "$@"; do
    [ $# = 1 ] || printf '%s=' "$port"
    "myos_$(printf '%s' "$port" | tr - _)_version_hash" 2>/dev/null
    [ $# = 1 ] || echo
  done
)

# `<port>=<key>` of the ports the cases below follow: libraries low and
# high in the stack, the two pinned programs, and a program.
WATCHED="libcxx sqlite libedit glib webkitgtk llvm rustc surf"
keys() {
  # shellcheck disable=SC2086
  key $WATCHED
}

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

# In the copy: what myos_interface_check says of library port PORT
# (nothing when the record holds), the record written again, and the
# interface version of the port in DIR raised by one, whatever it is.
check() (
  ROOT="$copy"
  # shellcheck source=scripts/ports.sh
  . "$copy/scripts/ports.sh"
  myos_interface_check "$1" 2>&1 || true
)
record() {
  "$copy/scripts/ports.sh" --record-interfaces
}
bump() (
  ROOT="$copy"
  # shellcheck source=scripts/ports.sh
  . "$copy/scripts/ports.sh"
  # shellcheck source=/dev/null
  PORT_INTERFACE=1 && . "$copy/$1/port.env"
  echo "PORT_INTERFACE=$((PORT_INTERFACE + 1))" >>"$copy/$1/port.env"
)

# The ports of $WATCHED with no key (`unknown-...`) in the list $1.
undefined() (
  out=""
  for port in $WATCHED; do
    case "$(printf '%s\n' "$1" | sed -n "s/^$port=//p")" in
      unknown-*) out="$out $port" ;;
    esac
  done
  printf '%s' "${out# }"
)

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
    for file in $PORT_INTERFACE_FILES; do
      [ -f "$copy/$file" ] || echo "$port: PORT_INTERFACE_FILES names $file, which is no file"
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

# ---- The versions are the ones the record was written for -------------------
#
# A library port's sources changed and its line in scripts/port-interfaces
# did not: nobody said whether what was built against its version still
# fits. The line of a port that is no library (any more) is stale.
(
  ROOT="$copy"
  # shellcheck source=scripts/ports.sh
  . "$copy/scripts/ports.sh"
  for port in $(myos_port_names all); do
    myos_port_load "$port"
    [ "$PORT_LIBRARY" != 1 ] || myos_interface_check "$port" || true
  done
  [ "$(grep -v '^#' "$MYOS_INTERFACES")" = "$(myos_interface_lines)" ] \
    || echo "scripts/port-interfaces is not what scripts/ports.sh --interfaces prints"
) >"$copy/.said" 2>&1
[ ! -s "$copy/.said" ] || fail "$(cat "$copy/.said")"

# ---- What moves a key, and what does not ------------------------------------

base="$(keys)"
case "$base" in
  *=unknown-*|*=|*="
"*) fail "a key is undefined: $base" ;;
esac
mlibc="$(key mlibc)"

# A fix in the libc's C (the code both libcs share): mlibc is another
# build, nothing built against its interface is, and there is nothing to
# record.
echo '/* a fix */' >>"$copy/toolchain/libmyos/fdio.c"
[ "$(key mlibc)" != "$mlibc" ] || fail "a change to mlibc's sources left mlibc's key the same"
expect "a fix in the libc's C" "" "$(moved "$base" "$(keys)")"
expect "a fix in the libc's C, the record" "" "$(check mlibc)"
restore toolchain/libmyos/fdio.c

# A header of that directory which mlibc installs (include/myos/) is a
# source of its interface as its own are (PORT_INTERFACE_FILES), and so
# is a public name the shared C gives the libc (PORT_INTERFACE_LINES):
# with the line that exports one gone, an archive that calls it no
# longer links.
echo '/* a change */' >>"$copy/toolchain/libmyos/myos_stat.h"
[ -n "$(check mlibc)" ] || fail "a header mlibc installs from toolchain/libmyos changed and mlibc's record holds"
restore toolchain/libmyos/myos_stat.h
grep -v '^MYOS_MLIBC_PUBLIC(arc4random_buf)$' "$ROOT/toolchain/libmyos/random.c" >"$copy/toolchain/libmyos/random.c"
! cmp -s "$ROOT/toolchain/libmyos/random.c" "$copy/toolchain/libmyos/random.c" \
  || fail "toolchain/libmyos/random.c exports no arc4random_buf to mlibc"
[ -n "$(check mlibc)" ] || fail "a public name of mlibc went and mlibc's record holds"
expect "a public name of mlibc went: the keys over mlibc" "libcxx sqlite libedit glib webkitgtk llvm rustc" "$(undefined "$(keys)")"
restore toolchain/libmyos/random.c

# A layout its headers give changes and the version stays (termios grows:
# an archive built against the old one, linked with the new libc, is
# written past its buffer). The record no longer holds: nothing built
# against mlibc has a key, so nothing is reused, and the check says why.
termios=toolchain/mlibc/sysdeps/myos/include/abi-bits/termios.h
nccs="$(sed -n 's/^#define NCCS  *\([0-9][0-9]*\)$/\1/p' "$ROOT/$termios")"
[ -n "$nccs" ] || fail "$termios defines no NCCS"
sed "s/^#define NCCS  *[0-9][0-9]*\$/#define NCCS $((${nccs:-1} * 2))/" "$ROOT/$termios" >"$copy/$termios"
! cmp -s "$ROOT/$termios" "$copy/$termios" || fail "$termios: NCCS was not changed"
expect "a layout changed, the version not: the keys over mlibc" "libcxx sqlite libedit glib webkitgtk llvm rustc" "$(undefined "$(keys)")"
case "$(check mlibc)" in
  *"port mlibc: its sources changed"*"bump PORT_INTERFACE in toolchain/mlibc/port.env"*) ;;
  *) fail "a layout changed, the version not: the check said '$(check mlibc)'" ;;
esac
# The way out for a break: the version bumped, the record written. Every
# library over mlibc and both compilers are other builds.
bump toolchain/mlibc
case "$(check mlibc)" in
  *"record the new version"*) ;;
  *) fail "a version bumped and not recorded: the check said '$(check mlibc)'" ;;
esac
expect "a version bumped and not recorded: the keys over mlibc" "libcxx sqlite libedit glib webkitgtk llvm rustc" "$(undefined "$(keys)")"
record
expect "mlibc's interface version bumped, the record" "" "$(check mlibc)"
bumped="$(keys)"
expect "mlibc's interface version bumped" "libcxx sqlite libedit glib webkitgtk llvm rustc" "$(moved "$base" "$bumped")"
expect "mlibc's interface version bumped: the keys" "" "$(undefined "$bumped")"

# What is built says which requirement it no longer meets: LLVM's stamp
# holds the key for the version before.
mkdir -p "$copy/target"
printf '%s' "$(printf '%s\n' "$base" | sed -n 's/^llvm=//p')" >"$copy/target/.myos-llvm-x86_64-version"
printf '%s' "$(printf '%s\n' "$base" | sed -n 's/^surf=//p')" >"$copy/target/.myos-surf-version"
was="$(ROOT="$ROOT" && . "$ROOT/scripts/ports.sh" && myos_port_load mlibc && echo "$PORT_INTERFACE")"
said="$(
  ROOT="$copy"
  # shellcheck source=scripts/myos-c-userspace-lib.sh
  . "$copy/scripts/myos-c-userspace-lib.sh"
  myos_dep_hash() { printf 'outputs:%s:%s:%s\n' "$1" "${2:-}" "$BYTES"; }
  MYOS_LLVM_ARCHES=x86_64
  myos_llvm_is_current 2>&1 && echo current
  # As the registry script asks (requirement_note), with its own answer.
  have() { [ "$1" = "$(cat "$copy/target/.myos-llvm-x86_64-version")" ]; }
  myos_requirement_search llvm have
)" || true
expect "what LLVM's stale build says, and the search" \
  "llvm: what is built here was built for mlibc interface $was, and mlibc is at interface $((was + 1)): llvm is built again
mlibc $was $((was + 1))" "$said"
# And when it is further behind, of two libraries at once: mlibc bumped
# again and libc++ once, the versions of both are named.
bump toolchain/mlibc
bump toolchain/libcxx
record
cxx="$(ROOT="$ROOT" && . "$ROOT/scripts/ports.sh" && myos_port_load libcxx && echo "$PORT_INTERFACE")"
said="$(
  ROOT="$copy"
  # shellcheck source=scripts/myos-c-userspace-lib.sh
  . "$copy/scripts/myos-c-userspace-lib.sh"
  myos_dep_hash() { printf 'outputs:%s:%s:%s\n' "$1" "${2:-}" "$BYTES"; }
  have() { [ "$1" = "$(cat "$copy/target/.myos-llvm-x86_64-version")" ]; }
  myos_requirement_search llvm have | sort
)" || true
expect "a build two versions of mlibc and one of libc++ behind" \
  "libcxx $cxx $((cxx + 1))
mlibc $was $((was + 2))" "$said"
restore toolchain/libcxx/port.env
restore scripts/port-interfaces
restore toolchain/mlibc/port.env
# The other way out, for a change that breaks nothing (here it would be a
# false claim): the record written, the version as it was. The keys are
# the ones before.
record
expect "a change recorded as compatible" "" "$(moved "$base" "$(keys)")"
# A stamp that differs for another reason (LLVM's sources) blames no
# requirement.
echo '# a change' >>"$copy/packages/llvm/build.sh"
said="$(
  ROOT="$copy"
  # shellcheck source=scripts/myos-c-userspace-lib.sh
  . "$copy/scripts/myos-c-userspace-lib.sh"
  myos_dep_hash() { printf 'outputs:%s:%s:%s\n' "$1" "${2:-}" "$BYTES"; }
  MYOS_LLVM_ARCHES=x86_64
  myos_llvm_is_current 2>&1 && echo current
)" || true
expect "LLVM's sources changed: what its stale build says" "" "$said"
restore packages/llvm/build.sh
restore scripts/port-interfaces
restore "$termios"
rm -f "$copy/target/.myos-llvm-x86_64-version" "$copy/target/.myos-surf-version"

# The bytes of everything change (the libc's among them): the programs
# follow, and the libraries that hold a copy of another port's files or
# take a port that is no library; the libraries built against interfaces
# alone and LLVM's compiler stay. The Rust compiler follows LibreSSL's and
# the llvm port's.
BYTES=1
expect "the bytes of every dependency changed" "libedit glib webkitgtk rustc surf" "$(moved "$base" "$(keys)")"
BYTES=0

# A port with no line of its own is at version 1; stating the next moves
# what is built against it, and only that (LLVM is not built against GLib).
bump packages/glib
record
expect "glib's interface version bumped" "glib webkitgtk" "$(moved "$base" "$(keys)")"
restore packages/glib/port.env
restore scripts/port-interfaces

# Another release of a library's upstream, with the version unchanged:
# the record asks. Recorded as compatible, GLib is another build and
# WebKitGTK is not.
sed 's/^GLIB_VERSION=.*/GLIB_VERSION=another/' "$ROOT/packages/glib/versions.env" >"$copy/packages/glib/versions.env"
grep '^GLIB_VERSION=another$' "$copy/packages/glib/versions.env" >/dev/null || fail "packages/glib/versions.env pins no GLIB_VERSION"
case "$(check glib)" in
  *"port glib: its sources changed"*) ;;
  *) fail "glib's pin changed: the check said '$(check glib)'" ;;
esac
expect "glib's pin changed, nothing recorded: the keys over glib" "webkitgtk" "$(undefined "$(keys)")"
record
expect "a compatible release of glib" "glib" "$(moved "$base" "$(keys)")"
restore packages/glib/versions.env
restore scripts/port-interfaces

# libc++'s pin is LLVM's (one version in the tree): another, recorded as
# compatible, is another libc++ and another compiler, and nothing else
# built against libc++.
echo 'LLVM_TAG=another' >>"$copy/toolchain/libcxx/versions.env"
[ -n "$(check libcxx)" ] || fail "libc++'s pin changed and the record holds"
record
expect "libc++'s pin changed" "libcxx llvm" "$(moved "$base" "$(keys)")"
restore toolchain/libcxx/versions.env
restore scripts/port-interfaces

# WebKitGTK's build compiles HarfBuzz again, at cairo-pango's pin: a
# source of its own, whatever is said of cairo-pango's interface. Another
# pin there (FriBidi's) is cairo-pango's alone.
sed 's/^HARFBUZZ_VERSION=.*/HARFBUZZ_VERSION=another/' "$ROOT/packages/cairo-pango/versions.env" >"$copy/packages/cairo-pango/versions.env"
record
expect "HarfBuzz's pin, recorded as compatible for cairo-pango" "webkitgtk" "$(moved "$base" "$(keys)")"
sed 's/^FRIBIDI_VERSION=.*/FRIBIDI_VERSION=another/' "$ROOT/packages/cairo-pango/versions.env" >"$copy/packages/cairo-pango/versions.env"
record
expect "FriBidi's pin, recorded as compatible for cairo-pango" "" "$(moved "$base" "$(keys)")"
restore packages/cairo-pango/versions.env
restore scripts/port-interfaces

# A comment in the pins is no version: the port whose file it is is
# another build (its directory is its own sources), nothing else is, LLVM
# under libc++'s pins included, and there is nothing to record.
echo '# a note' >>"$copy/packages/glib/versions.env"
echo '# a note' >>"$copy/toolchain/libcxx/versions.env"
expect "a comment in glib's and libc++'s pins" "libcxx glib" "$(moved "$base" "$(keys)")"
expect "a comment in the pins, the record" "" "$(check glib)$(check libcxx)"
restore packages/glib/versions.env
restore toolchain/libcxx/versions.env

# The interface of a port carries what it exports (PORT_EXPORTS): GLib's
# stage holds zlib's header, so another zlib is GLib's to answer for.
# (GLib itself follows zlib's bytes.)
echo 'ZLIB_VERSION=another' >>"$copy/ports/zlib/versions.env"
[ -n "$(check glib)" ] || fail "the pin of zlib, which glib exports, changed and glib's record holds"
expect "the pin of zlib, which glib exports: the keys over glib" "webkitgtk" "$(undefined "$(keys)")"
restore ports/zlib/versions.env

# The pins of what is only linked are no part of an interface
# (PORT_LINK_PINS): another glib-networking, GIO's TLS backend in
# libsoup's stage, is another libsoup and asks nothing (#664); another
# libsoup does.
soup="$(key libsoup)"
echo 'GLIB_NETWORKING_VERSION=another' >>"$copy/packages/libsoup/versions.env"
[ "$(key libsoup)" != "$soup" ] || fail "another glib-networking left libsoup's key the same"
expect "the pin of glib-networking, which WebKit only links" "" "$(moved "$base" "$(keys)")"
expect "the pin of glib-networking, the record" "" "$(check libsoup)"
echo 'LIBSOUP_VERSION=another' >>"$copy/packages/libsoup/versions.env"
[ -n "$(check libsoup)" ] || fail "libsoup's pin changed and the record holds"
restore packages/libsoup/versions.env

# Where a port's directory is says nothing of its interface: a package
# that becomes an image port is another build, and nothing over it is.
mv "$copy/packages/sqlite" "$copy/ports/sqlite"
expect "sqlite moved from packages/ to ports/" "sqlite" "$(moved "$base" "$(keys)")"
expect "sqlite moved from packages/ to ports/, the record" "" "$(check sqlite)"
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
