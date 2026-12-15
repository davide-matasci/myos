#!/bin/sh
# The tests of the requirement records (docs/ports.md, "Requirement
# records"): scripts/requires-test.py (what a header may gain, what a
# record's check answers), then the port library's side on a checkout made
# here, with a library port `base`, two library ports over it that keep a
# record (`one`; `two`, built an arch at a time) and a program over the
# three (`app`), compiled by the host's clang. Each case changes `base`
# and says who must be built again: an addition nobody uses, nobody; a
# struct one of them compiles against, that one alone; and nothing is ever
# reused without its record. Needs clang, ar, nm and python3.
set -euo pipefail

REAL="$(cd "$(dirname "$0")/.." && pwd)"

python3 -B "$REAL/scripts/requires-test.py"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-test-requires.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ---- The checkout -------------------------------------------------------------

ROOT="$tmp/root"
mkdir -p "$ROOT/toolchain/std" "$ROOT/target"
ln -s "$REAL/scripts" "$ROOT/scripts"
cp "$REAL/Dockerfile" "$ROOT/Dockerfile"
cp "$REAL/toolchain/std/lib.sh" "$ROOT/toolchain/std/lib.sh"

port() (
  mkdir -p "$ROOT/packages/$1/src"
  shift
  printf '%s\n' "$@" >"$ROOT/packages/$PORT/port.env"
)
PORT=base port base 'PORT_BUILD=build.sh' 'PORT_LIBRARY=1' 'PORT_OUTPUTS="base base-host"' \
  'PORT_LINK_OUTPUTS="base/lib/plugin"' 'PORT_READY="base/lib/libbase.a"'
PORT=one port one 'PORT_BUILD=build.sh' 'PORT_LIBRARY=1' 'PORT_REQUIRES=1' 'PORT_DEPS="base"' \
  'PORT_OUTPUTS="one"' 'PORT_READY="one/lib/libone.a"'
PORT=two port two 'PORT_BUILD=build.sh' 'PORT_LIBRARY=1' 'PORT_REQUIRES=1' 'PORT_ARCH_JOBS=1' 'PORT_DEPS="base"' \
  'PORT_OUTPUTS="two-{arch}"' 'PORT_READY="two-{arch}/lib/libtwo.a"'
PORT=app port app 'PORT_BUILD=build.sh' 'PORT_REQUIRES=1' 'PORT_DEPS="base one two"' \
  'PORT_OUTPUTS="app"' 'PORT_READY="app/bin/app"'

cat >"$ROOT/packages/base/src/base.h" <<'EOF'
#ifndef BASE_H
#define BASE_H
#include <base/point.h>
#define BASE_VERSION 1
int base_add(int a, int b);
int base_norm(const struct base_point *p);
#endif
EOF
cat >"$ROOT/packages/base/src/point.h" <<'EOF'
#ifndef BASE_POINT_H
#define BASE_POINT_H
struct base_point { int x; int y; };
#endif
EOF
cat >"$ROOT/packages/base/src/box.h" <<'EOF'
#ifndef BASE_BOX_H
#define BASE_BOX_H
struct base_box { int w; int h; };
int base_area(const struct base_box *b);
#endif
EOF
cat >"$ROOT/packages/base/src/base.c" <<'EOF'
#include <base.h>
#include <base/box.h>
int base_add(int a, int b) { return a + b; }
int base_norm(const struct base_point *p) { return p->x * p->x + p->y * p->y; }
int base_area(const struct base_box *b) { return b->w * b->h; }
EOF
echo 'int base_plugin(void) { return 1; }' >"$ROOT/packages/base/src/plugin.c"
echo 'echo generated' >"$ROOT/packages/base/src/gen.sh"

# `one` compiles against the point, `two` against the box.
cat >"$ROOT/packages/one/src/one.c" <<'EOF'
#include <base.h>
int one(void) { struct base_point p = { 3, 4 }; return base_add(base_norm(&p), BASE_VERSION); }
EOF
echo 'int one(void);' >"$ROOT/packages/one/src/one.h"
cat >"$ROOT/packages/two/src/two.c" <<'EOF'
#include <base/box.h>
int two(void) { struct base_box b = { 2, 5 }; return base_area(&b); }
EOF
cat >"$ROOT/packages/app/src/app.c" <<'EOF'
int one(void);
int two(void);
int main(void) { return one() == 26 && two() == 10 ? 0 : 1; }
EOF

# ---- Its ports: keys and builds ------------------------------------------------

export MYOS_ROOT="$ROOT"
unset MYOS_SELF_HOST GITHUB_STEP_SUMMARY CC_PRINT_HEADERS CC_PRINT_HEADERS_FILE || true
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=scripts/ports.sh
. "$ROOT/scripts/ports.sh"
T="$ROOT/target"
BUILT=""

sources() (
  find "$ROOT/packages/$1" -type f -print0 | sort -z | xargs -0 sha256sum
)
stamped() (
  [ -f "$T/.myos-$1-version" ] && [ "$(cat "$T/.myos-$1-version")" = "$2" ]
)

myos_base_version_hash() (
  h="$(sources base | myos_hash)"
  printf '%s' "$h"
)
myos_base_is_current() (
  stamped base "$(myos_base_version_hash)" && [ -f "$T/base/lib/libbase.a" ]
)
build_base() {
  if myos_base_is_current; then
    return 0
  fi
  src="$ROOT/packages/base/src"
  rm -rf "$T/base" "$T/base-host"
  mkdir -p "$T/base/include/base" "$T/base/lib/plugin" "$T/base/lib/pkgconfig" "$T/base-host/bin"
  cp "$src/base.h" "$T/base/include/base.h"
  cp "$src/point.h" "$src/box.h" "$T/base/include/base/"
  clang -I"$T/base/include" -c "$src/base.c" -o "$T/base/lib/base.o"
  ar rcs "$T/base/lib/libbase.a" "$T/base/lib/base.o"
  rm -f "$T/base/lib/base.o"
  clang -c "$src/plugin.c" -o "$T/base/lib/plugin/plugin.o"
  printf 'prefix=%s\nCflags: -I${prefix}/include\n' "$T/base" >"$T/base/lib/pkgconfig/base.pc"
  cp "$src/gen.sh" "$T/base-host/bin/gen"
  myos_base_version_hash >"$T/.myos-base-version"
  BUILT="$BUILT base"
}

myos_one_dep_lines() {
  myos_dep_hash base compile
}
myos_one_own_inputs() {
  sources one
}
myos_one_version_hash() (
  h="$({ myos_one_dep_lines; myos_one_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)
myos_one_is_current() (
  stamped one "$(myos_one_version_hash)" && [ -f "$T/one/lib/libone.a" ]
)
build_one() {
  if myos_one_is_current || myos_requires_revalidate one; then
    return 0
  fi
  work="$T/one-build"
  rm -rf "$work" "$T/one"
  mkdir -p "$T/one/lib" "$T/one/include"
  (
    myos_requires_begin one "$work"
    clang -I"$T/base/include" -c "$ROOT/packages/one/src/one.c" -o "$work/one.o"
    ar rcs "$T/one/lib/libone.a" "$work/one.o"
    cp "$ROOT/packages/one/src/one.h" "$T/one/include/one.h"
    myos_requires_record one "$work"
  )
  myos_one_version_hash >"$T/.myos-one-version"
  BUILT="$BUILT one"
}

MYOS_TWO_ARCHES="${MYOS_TWO_ARCHES:-x86_64 aarch64 riscv64}"
myos_two_dep_lines() {
  myos_dep_hash base compile
}
myos_two_own_inputs() {
  sources two
}
myos_two_version_hash() (
  h="$({ myos_two_dep_lines; myos_two_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)
myos_two_is_current() (
  h="$(myos_two_version_hash)"
  for arch in $MYOS_TWO_ARCHES; do
    stamped "two-$arch" "$h" && [ -f "$T/two-$arch/lib/libtwo.a" ] || return 1
  done
)
build_two() {
  for arch in $MYOS_TWO_ARCHES; do
    if (MYOS_TWO_ARCHES="$arch" myos_two_is_current) || myos_requires_revalidate "two:$arch"; then
      continue
    fi
    work="$T/two-build-$arch"
    rm -rf "$work" "$T/two-$arch"
    mkdir -p "$T/two-$arch/lib"
    (
      myos_requires_begin "two:$arch" "$work"
      # (From its build directory, the header by a relative path: as a
      # build system may name it.)
      (cd "$work" && clang -I../base/include -c "$ROOT/packages/two/src/two.c" -o two.o)
      ar rcs "$T/two-$arch/lib/libtwo.a" "$work/two.o"
      myos_requires_record "two:$arch" "$work"
    )
    myos_two_version_hash >"$T/.myos-two-$arch-version"
    BUILT="$BUILT two:$arch"
  done
}

myos_app_dep_lines() {
  myos_dep_hash base
  myos_dep_hash one
  myos_dep_hash two
}
myos_app_own_inputs() {
  sources app
}
myos_app_version_hash() (
  h="$({ myos_app_dep_lines; myos_app_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)
myos_app_is_current() (
  stamped app "$(myos_app_version_hash)" && [ -f "$T/app/bin/app" ]
)
build_app() {
  if myos_app_is_current || myos_requires_revalidate app relink; then
    return 0
  fi
  rm -f "$(myos_requires_stamp app)"
  mkdir -p "$T/app/bin"
  clang "$ROOT/packages/app/src/app.c" "$T/one/lib/libone.a" "$T/two-x86_64/lib/libtwo.a" "$T/base/lib/libbase.a" -o "$T/app/bin/app"
  myos_requires_record app
  myos_app_version_hash >"$T/.myos-app-version"
  BUILT="$BUILT app"
}

# ---- The cases ------------------------------------------------------------------

failed=0
# Build everything, as CI does a port after the ports under it: the output
# of the build to $tmp/log, what was built in BUILT.
build_all() {
  BUILT=""
  {
    build_base
    build_one
    build_two
    build_app
  } >"$tmp/log" 2>&1 || { cat "$tmp/log"; echo "FAIL: the build failed" >&2; exit 1; }
  BUILT="${BUILT# }"
  "$T/app/bin/app" || { echo "FAIL: the program is wrong" >&2; exit 1; }
}
# expect NAME BUILT [LOG LINE...]: what the last build_all built, and what it said.
expect() {
  _e_name="$1" _e_built="$2"
  shift 2
  _e_ok=1
  [ "$BUILT" = "$_e_built" ] || _e_ok=0
  for _e_line in "$@"; do
    grep -F -q -e "$_e_line" "$tmp/log" || _e_ok=0
  done
  if [ "$_e_ok" = 1 ]; then
    echo "ok: $_e_name"
  else
    echo "FAIL: $_e_name: built '$BUILT', expected '$_e_built'${1:+ and: $*}" >&2
    sed 's/^/    /' "$tmp/log" >&2
    failed=1
  fi
}
edit() (
  file="$ROOT/packages/$1"
  sed "$2" "$file" >"$file.new"
  if cmp -s "$file" "$file.new"; then
    echo "FAIL: the edit of $1 changed nothing" >&2
    exit 1
  fi
  mv "$file.new" "$file"
)

build_all
expect "the first build builds everything" "base one two:x86_64 two:aarch64 two:riscv64 app" \
  "==> one: recompile: no record of what its build required" "==> app: relink: no record"
build_all
expect "a second build builds nothing" ""

# The record says what was read, and nothing of this machine.
if grep -q "$tmp" "$T/.myos-one-requires" "$T/.myos-two-x86_64-requires" \
  || ! grep -q '^h base target/base/include/base/point.h ' "$T/.myos-one-requires" \
  || grep -q 'box.h' "$T/.myos-one-requires" \
  || ! grep -q '^h base target/base/include/base/box.h ' "$T/.myos-two-aarch64-requires" \
  || ! grep -q '^s base target/base/lib/libbase.a base_area$' "$T/.myos-two-riscv64-requires"; then
  echo "FAIL: the records are not what the builds read" >&2
  failed=1
fi
# In the registry's artifact with the outputs, and not in their hash.
outputs="$(myos_port_outputs one; myos_port_outputs two x86_64; myos_port_outputs base)"
if [ "$(printf '%s\n' "$outputs" | grep requires | tr '\n' ' ')" != "target/.myos-one-requires target/.myos-two-x86_64-requires " ]; then
  echo "FAIL: the records are not among the outputs" >&2
  failed=1
fi
before="$(myos_outputs_hash_files one)"
cp "$T/.myos-one-requires" "$tmp/record"
echo "line later later" >>"$T/.myos-one-requires"
[ "$(myos_outputs_hash_files one)" = "$before" ] || { echo "FAIL: a record is in its port's output hash" >&2; failed=1; }
cp "$tmp/record" "$T/.myos-one-requires"

# The libc's own C: its outputs' interface is what it was, no key over it changes.
edit base/src/base.c 's/return a + b;/return b + a;/'
build_all
expect "an implementation change relinks the program alone" "base app" "==> app: relink: base changed, which it links whole"

edit base/src/base.h 's/^int base_add/int base_unused(int a);\
int base_add/'
edit base/src/base.c 's/^int base_add/int base_unused(int a) { return a; }\
int base_add/'
build_all
expect "an addition nobody uses recompiles nobody" "base app" \
  "==> one: reuse: base changed, and still supplies what its build required" \
  "==> two:x86_64: reuse: base changed" "==> two:riscv64: reuse: base changed"
build_all
expect "and what was reused is current" ""

# The CI image: in every key, and the tools of a build, not what it made.
echo "# another tool" >>"$ROOT/Dockerfile"
build_all
expect "a change to the CI image alone rebuilds none of them" "base" \
  "==> one: reuse: nothing it was built from changed" "==> two:aarch64: reuse: nothing it was built from changed" \
  "==> app: reuse: nothing it was built from changed"
build_all
expect "and they are current under the new keys" ""

edit base/src/box.h 's/int w; int h;/long w; long h;/'
build_all
expect "a struct one of them compiles against recompiles that one" "base two:x86_64 two:aarch64 two:riscv64 app" \
  "==> one: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/include/base/box.h: a declaration the build read is gone or changed"

edit base/src/point.h 's/int x; int y;/int y; int x;/'
build_all
expect "and the other's, the other" "base one app" "==> one: recompile: base: target/base/include/base/point.h" \
  "==> two:aarch64: reuse: base changed"

edit base/src/base.h 's/BASE_VERSION 1/BASE_VERSION 2/'
edit one/src/one.c 's/BASE_VERSION)/BASE_VERSION - 1)/'
build_all
expect "its own sources rebuild it whatever its record says" "base one app" \
  "==> one: recompile: its own sources changed" "==> two:x86_64: reuse: base changed"

edit base/src/box.h 's/^#define BASE_BOX_H/#define BASE_BOX_H\
#define base_box base_box_v2/'
build_all
expect "a macro of a name a build had seen rebuilds it" "base two:x86_64 two:aarch64 two:riscv64 app" \
  "==> one: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/include/base/box.h: it now defines base_box, a name the build had seen"

# Never without its record, nor with an output missing.
rm "$T/.myos-one-requires" "$T/two-aarch64/lib/libtwo.a"
edit base/src/base.h 's/^int base_add/int base_unused_too(int a);\
int base_add/'
build_all
expect "nothing is reused without its record or its outputs" "base one two:aarch64 app" \
  "==> one: recompile: no record of what its build required" \
  "==> two:aarch64: recompile: target/two-aarch64/lib/libtwo.a is missing" "==> two:riscv64: reuse: base changed"

# The declaration stays and the function goes: the headers say nothing.
edit base/src/base.c 's/^int base_area.*$//'
BUILT=""
{ build_base && build_one && build_two; } >"$tmp/log" 2>&1 || { cat "$tmp/log"; echo "FAIL: the build failed" >&2; exit 1; }
BUILT="${BUILT# }"
expect "a function gone rebuilds who called it" "base two:x86_64 two:aarch64 two:riscv64" \
  "==> one: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/lib/libbase.a no longer defines base_area"

if [ "$failed" = 0 ]; then
  echo "requirement records: all passed"
fi
exit "$failed"
