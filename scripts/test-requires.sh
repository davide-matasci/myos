#!/bin/sh
# The tests of the requirement records (docs/ports.md, "Requirement
# records"): scripts/requires-test.py (what a header may gain, what a
# record's check answers, a link kept and run again), then the port
# library's side on a checkout made here, whose ports have build scripts
# as the real ones (they source the library, which takes their build in
# hand: myos_port_hook) and are built by
# the host's clang and ld.lld: a library `base`; two libraries over it
# (`one`; `two`, built an arch at a time); a program over the three that
# ships base's headers (`app`); a program whose link is not seen
# (`opaque`) and one whose script says so (`bypath`); a program of the
# build machine (`tool`); a program the compiler links itself (`driver`);
# a library built in a tree it keeps, whose
# script looks into what it made (`kept`); one whose script leaves no
# stamp (`lazy`); a library whose script is another port's too, by its
# argument (`plain`, and `alt`, whose own script ends in it); a library
# that is configured first, by a probe that is gone when its build ends
# (`probe`); one built an arch at a time over another that is
# (`three`). Each case changes
# something and says who is built again, linked again, repackaged or
# left as it is, and why. Its registry is a directory (the checkout's own
# scripts/ci-registry.sh). Needs clang, ld.lld, ar, nm, zstd and python3.
set -euo pipefail

REAL="$(cd "$(dirname "$0")/.." && pwd)"

python3 -B "$REAL/scripts/requires-test.py"

for tool in clang ld.lld ar nm zstd; do
  command -v "$tool" >/dev/null || { echo "error: $0 needs $tool" >&2; exit 1; }
done

tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-test-requires.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# ---- The real ports ---------------------------------------------------------------

# A build is taken in hand where its script sources the library, which
# knows the port by the script (myos_script_port): every port's script is
# found to be its own, and sources the library, but the ones whose key
# names no port under them (the std library's own: toolchain/std/lib.sh).
(
  unset MYOS_SELF_HOST MYOS_PORT_BUILDING MYOS_PORT_HOOKED || true
  ROOT="$REAL" MYOS_ROOT="$REAL"
  # shellcheck source=scripts/myos-c-userspace-lib.sh
  . "$REAL/scripts/myos-c-userspace-lib.sh"
  "$REAL/scripts/ports.sh" --build-list all >"$tmp/scripts"
  while read -r name script; do
    got="$(myos_script_port "$REAL/$script" || true)"
    if [ "$got" != "$name" ]; then
      echo "FAIL: $script is the build script of $name, and is taken for that of ${got:-none}" >&2
      exit 1
    fi
    grep -q -F 'scripts/myos-c-userspace-lib.sh"' "$REAL/$script" \
      || grep -q "^myos_$(printf '%s' "$name" | tr - _)_version_hash() " "$REAL/toolchain/std/lib.sh" \
      || { echo "FAIL: $script does not source scripts/myos-c-userspace-lib.sh: nothing watches the build of $name" >&2; exit 1; }
  done <"$tmp/scripts"
  for other in scripts/ci-registry.sh scripts/test-requires.sh packages/lua/fetch.sh; do
    ! myos_script_port "$REAL/$other" >/dev/null || { echo "FAIL: $other is taken for a build script" >&2; exit 1; }
  done
  echo "ok: every port's build script is known for its port's"
)

# ---- The checkout -------------------------------------------------------------

ROOT="$tmp/root"
mkdir -p "$ROOT/scripts" "$ROOT/toolchain/std" "$ROOT/target" "$ROOT/registry"
for f in "$REAL"/scripts/*; do
  case "${f##*/}" in
    ci-registry.sh | myos-c-userspace-lib.sh) ;;
    *) ln -s "$f" "$ROOT/scripts/${f##*/}" ;;
  esac
done
# (The keys of the ports here come with the library, for the real
# ci-registry.sh too, `the-registry.sh` below; before it, whose last line
# is the hook of a build script.)
cat >"$ROOT/scripts/myos-c-userspace-lib.sh" <<EOF
. "$ROOT/keys.sh"
. "$REAL/scripts/myos-c-userspace-lib.sh"
EOF
ln -s "$REAL/scripts/ci-registry.sh" "$ROOT/scripts/the-registry.sh"
cp "$REAL/Dockerfile" "$ROOT/Dockerfile"
cp "$REAL/toolchain/std/lib.sh" "$ROOT/toolchain/std/lib.sh"
# (The linker by its path, for the link nothing watches; found before a
# build puts another first in PATH.)
command -v ld.lld >"$ROOT/lld"
command -v llvm-strip >"$ROOT/strip" || command -v strip >"$ROOT/strip"

# The registry: the last build of a piece from its own sources
# (`<piece>.req-<own>.tar`) and the store of a build's links
# (`<piece>.relink-<key>.tar`), as scripts/ci-registry.sh keeps them; the
# store of a run (MYOS_CI_STORE) is that script's own, the real one.
cat >"$ROOT/scripts/ci-registry.sh" <<'EOF'
#!/bin/sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${MYOS_CI_STORE:-}" ]; then
  exec "$ROOT/scripts/the-registry.sh" "$@"
fi
. "$ROOT/scripts/myos-c-userspace-lib.sh"
piece="$(printf '%s' "$2" | tr : -)"
case "$1" in
  pull-candidate) f="$ROOT/registry/$piece.req-$(myos_key_own "${2%%:*}").tar" ;;
  pull-store) f="$ROOT/registry/$piece.relink-$3.tar" ;;
  *) exit 2 ;;
esac
if [ ! -f "$f" ]; then
  echo "registry: no ${f##*/}"
  exit 1
fi
tar -C "$ROOT" -xf "$f"
echo "registry: ${f##*/}"
EOF
chmod +x "$ROOT/scripts/ci-registry.sh"

# The keys of its ports, as scripts/myos-c-userspace-lib.sh has the real
# ones: sourced after it by every script here.
cat >"$ROOT/keys.sh" <<'EOF'
T="$ROOT/target"
sources() (
  find "$ROOT/packages/$1" -type f -print0 | sort -z | xargs -0 sha256sum
)
stamped() (
  [ -f "$T/.myos-$1-version" ] && [ "$(cat "$T/.myos-$1-version")" = "$2" ]
)
myos_base_version_hash() (
  sources base | myos_hash
)
myos_base_is_current() (
  stamped base "$(myos_base_version_hash)" && [ -f "$T/base/lib/libbase.a" ]
)
myos_one_version_hash() (
  { sources one; myos_dep_hash base compile; } | myos_hash
)
myos_one_is_current() (
  stamped one "$(myos_one_version_hash)" && [ -f "$T/one/lib/libone.a" ]
)
MYOS_TWO_ARCHES="${MYOS_TWO_ARCHES:-x86_64 aarch64 riscv64}"
myos_two_version_hash() (
  { myos_dep_hash base compile; sources two; } | myos_hash
)
myos_two_is_current() (
  h="$(myos_two_version_hash)"
  for arch in $MYOS_TWO_ARCHES; do
    stamped "two-$arch" "$h" && [ -f "$T/two-$arch/lib/libtwo.a" ] || return 1
  done
)
myos_app_version_hash() (
  {
    sources app
    myos_dep_hash base
    myos_dep_hash one
    myos_dep_hash two
  } | myos_hash
)
myos_app_is_current() (
  stamped app "$(myos_app_version_hash)" && [ -f "$T/app/bin/app" ]
)
myos_opaque_version_hash() (
  { sources opaque; myos_dep_hash base; } | myos_hash
)
myos_opaque_is_current() (
  stamped opaque "$(myos_opaque_version_hash)" && [ -f "$T/opaque/bin/opaque" ]
)
myos_bypath_version_hash() (
  { sources bypath; myos_dep_hash base; } | myos_hash
)
myos_bypath_is_current() (
  stamped bypath "$(myos_bypath_version_hash)" && [ -f "$T/bypath/bin/bypath" ]
)
myos_tool_version_hash() (
  { sources tool; myos_dep_hash base compile; } | myos_hash
)
myos_tool_is_current() (
  stamped tool "$(myos_tool_version_hash)" && [ -f "$T/tool/bin/tool" ]
)
myos_kept_version_hash() (
  { sources kept; myos_dep_hash base compile; } | myos_hash
)
myos_kept_is_current() (
  stamped kept "$(myos_kept_version_hash)" && [ -f "$T/kept/lib/libkept.a" ]
)
myos_driver_version_hash() (
  { sources driver; myos_dep_hash base; } | myos_hash
)
myos_driver_is_current() (
  stamped driver "$(myos_driver_version_hash)" && [ -f "$T/driver/bin/driver" ]
)
myos_lazy_version_hash() (
  sources lazy | myos_hash
)
myos_plain_version_hash() (
  { sources plain; myos_dep_hash base compile; } | myos_hash
)
myos_plain_is_current() (
  stamped plain "$(myos_plain_version_hash)" && [ -f "$T/plain/lib/libplain.a" ]
)
myos_alt_version_hash() (
  { sources plain; sources alt; myos_dep_hash base compile; } | myos_hash
)
myos_alt_is_current() (
  stamped alt "$(myos_alt_version_hash)" && [ -f "$T/alt/lib/libalt.a" ]
)
myos_lazy_is_current() (
  stamped lazy "$(myos_lazy_version_hash)" && [ -d "$T/lazy" ]
)
myos_probe_version_hash() (
  { sources probe; myos_dep_hash base; } | myos_hash
)
myos_probe_is_current() (
  stamped probe "$(myos_probe_version_hash)" && [ -f "$T/probe/lib/libprobe.a" ]
)
# (Of the arches it is asked for, as the real ones built an arch at a
# time: myos_dep_hash.)
MYOS_THREE_ARCHES="${MYOS_THREE_ARCHES:-x86_64 aarch64 riscv64}"
myos_three_version_hash() (
  _myos_hash_arches="$MYOS_THREE_ARCHES"
  { sources three; myos_dep_hash two; } | myos_hash
)
myos_three_is_current() (
  h="$(myos_three_version_hash)"
  for arch in $MYOS_THREE_ARCHES; do
    stamped "three-$arch" "$h" && [ -f "$T/three-$arch/lib/libthree.a" ] || return 1
  done
)
EOF

# port NAME BUILD-SCRIPT-BODY DESCRIPTOR-LINE...: a port whose build script
# starts as every real one does.
port() (
  name="$1" body="$2"
  shift 2
  mkdir -p "$ROOT/packages/$name/src"
  printf '%s\n' 'PORT_BUILD=build.sh' "$@" >"$ROOT/packages/$name/port.env"
  cat >"$ROOT/packages/$name/build.sh" <<EOF
#!/bin/sh
set -euo pipefail
ROOT="\$(cd "\$(dirname "\$0")/../.." && pwd)"
. "\$ROOT/scripts/myos-c-userspace-lib.sh"
if myos_${name}_is_current; then
  exit 0
fi
src="\$ROOT/packages/$name/src" work="\$T/$name-build"
CC="clang -ffreestanding -fno-stack-protector -fPIC"
$body
EOF
  chmod +x "$ROOT/packages/$name/build.sh"
)

port base '
rm -rf "$work" "$T/base" "$T/base-host"
mkdir -p "$work" "$T/base/include/base" "$T/base/lib/plugin" "$T/base/lib/pkgconfig" "$T/base/share/base" "$T/base-host/bin"
cp "$src/base.h" "$T/base/include/base.h"
for h in point box extra; do
  [ ! -f "$src/$h.h" ] || cp "$src/$h.h" "$T/base/include/base/$h.h"
done
$CC -I"$T/base/include" -c "$src/base.c" -o "$work/base.o"
ar rcsD "$T/base/lib/libbase.a" "$work/base.o"
$CC -c "$src/plugin.c" -o "$T/base/lib/plugin/plugin.o"
printf "prefix=%s\nVersion: %s\nCflags: -I\${prefix}/include\n" "$T/base" "$(cat "$src/version")" >"$T/base/lib/pkgconfig/base.pc"
cp "$src/words.txt" "$T/base/share/base/words.txt"
cp "$src/gen.sh" "$T/base-host/bin/gen"
myos_base_version_hash >"$T/.myos-base-version"
echo base >>"$ROOT/built"
' 'PORT_LIBRARY=1' 'PORT_OUTPUTS="base base-host"' 'PORT_LINK_OUTPUTS="base/lib/plugin"' 'PORT_READY="base/lib/libbase.a"'

port one '
rm -rf "$work" "$T/one"
mkdir -p "$work" "$T/one/lib" "$T/one/include"
$CC -I"$T/base/include" -c "$src/one.c" -o "$work/one.o"
ar rcsD "$T/one/lib/libone.a" "$work/one.o"
cp "$src/one.h" "$T/one/include/one.h"
myos_one_version_hash >"$T/.myos-one-version"
echo one >>"$ROOT/built"
' 'PORT_LIBRARY=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="one"' 'PORT_READY="one/lib/libone.a"'

# (From its build directory, the header by a relative path: as a build
# system may name it.)
port two '
for arch in $MYOS_TWO_ARCHES; do
  if (MYOS_TWO_ARCHES="$arch"; myos_two_is_current); then
    continue
  fi
  rm -rf "$work-$arch" "$T/two-$arch"
  mkdir -p "$work-$arch" "$T/two-$arch/lib"
  (cd "$work-$arch" && $CC -I../base/include -c "$src/two.c" -o two.o)
  ar rcsD "$T/two-$arch/lib/libtwo.a" "$work-$arch/two.o"
  myos_two_version_hash >"$T/.myos-two-$arch-version"
  echo "two:$arch" >>"$ROOT/built"
done
' 'PORT_LIBRARY=1' 'PORT_ARCH_JOBS=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="two-{arch}"' 'PORT_READY="two-{arch}/lib/libtwo.a"'

# Linked by the linker's name, stripped, with base's headers and a file
# of its data beside it.
port app '
rm -rf "$work" "$T/app"
mkdir -p "$work" "$T/app/bin" "$T/app/sdk"
$CC -I"$T/base/include" -I"$T/one/include" -c "$src/app.c" -o "$work/app.o"
ld.lld -o "$T/app/bin/app" --entry=_start -z max-page-size=4096 "$work/app.o" \
  -L"$T/one/lib" -lone "$T/two-x86_64/lib/libtwo.a" -L"$T/base/lib" -lbase
"$(cat "$ROOT/strip")" -s "$T/app/bin/app"
cp -R "$T/base/include" "$T/app/sdk/include"
cp "$T/base/share/base/words.txt" "$T/app/sdk/words.txt"
myos_app_version_hash >"$T/.myos-app-version"
echo app >>"$ROOT/built"
' 'PORT_DEPS="base one two"' 'PORT_OUTPUTS="app"' 'PORT_READY="app/bin/app"'

# Linked by the linker's path: a link nothing sees.
port opaque '
rm -rf "$work" "$T/opaque"
mkdir -p "$work" "$T/opaque/bin"
$CC -I"$T/base/include" -c "$src/opaque.c" -o "$work/opaque.o"
"$(cat "$ROOT/lld")" -o "$T/opaque/bin/opaque" --entry=_start "$work/opaque.o" -L"$T/base/lib" -lbase
myos_opaque_version_hash >"$T/.myos-opaque-version"
echo opaque >>"$ROOT/built"
' 'PORT_DEPS="base"' 'PORT_OUTPUTS="opaque"' 'PORT_READY="opaque/bin/opaque"'

# The same, by what a script that runs a linker by its path runs.
port bypath '
rm -rf "$work" "$T/bypath"
mkdir -p "$work" "$T/bypath/bin"
$CC -I"$T/base/include" -c "$src/bypath.c" -o "$work/bypath.o"
"$(myos_watched_linker "$(cat "$ROOT/lld")")" -o "$T/bypath/bin/bypath" --entry=_start "$work/bypath.o" -L"$T/base/lib" -lbase
myos_bypath_version_hash >"$T/.myos-bypath-version"
echo bypath >>"$ROOT/built"
' 'PORT_DEPS="base"' 'PORT_OUTPUTS="bypath"' 'PORT_READY="bypath/bin/bypath"'

# A program of the machine that builds, from one of base's headers.
port tool '
rm -rf "$T/tool"
mkdir -p "$T/tool/bin"
clang -I"$T/base/include" "$src/tool.c" -o "$T/tool/bin/tool"
myos_tool_version_hash >"$T/.myos-tool-version"
echo tool >>"$ROOT/built"
' 'PORT_DEPS="base"' 'PORT_OUTPUTS="tool"' 'PORT_READY="tool/bin/tool"'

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
echo 'one two three' >"$ROOT/packages/base/src/words.txt"
echo 1 >"$ROOT/packages/base/src/version"

# `one` compiles against the point, `two` against the box, the programs
# against what base.h brings: the point.
cat >"$ROOT/packages/one/src/one.c" <<'EOF'
#include <base.h>
#ifndef BASE_SPARE
#define BASE_SPARE 8
#endif
char one_spare[BASE_SPARE];
int one(void) { struct base_point p = { 3, 4 }; return base_add(base_norm(&p), BASE_VERSION); }
EOF
echo 'int one(void);' >"$ROOT/packages/one/src/one.h"
cat >"$ROOT/packages/two/src/two.c" <<'EOF'
#include <base/box.h>
int two(void) { struct base_box b = { 2, 5 }; return base_area(&b); }
EOF
cat >"$ROOT/packages/app/src/app.c" <<'EOF'
#include <base.h>
#include <one.h>
int two(void);
void _start(void) { volatile int x = one() + two() + base_add(1, BASE_VERSION); for (;;) x++; }
EOF
cat >"$ROOT/packages/opaque/src/opaque.c" <<'EOF'
#include <base.h>
void _start(void) { volatile int x = base_add(2, BASE_VERSION); for (;;) x++; }
EOF
cp "$ROOT/packages/opaque/src/opaque.c" "$ROOT/packages/bypath/src/bypath.c"
cat >"$ROOT/packages/tool/src/tool.c" <<'EOF'
#include <base.h>
int main(void) { return BASE_VERSION - 1; }
EOF

# Built in a tree it keeps, as a build system does: a file is compiled
# when it is newer than its object. Its script's first test looks into
# the archive too (as tcc's and curl's into their programs).
port kept '
mkdir -p "$work" "$T/kept/lib"
for f in a b; do
  if [ ! -f "$work/$f.o" ] || [ "$src/$f.c" -nt "$work/$f.o" ]; then
    $CC -I"$T/base/include" -c "$src/$f.c" -o "$work/$f.o"
    echo "kept:$f" >>"$ROOT/built"
  fi
done
rm -f "$T/kept/lib/libkept.a"
ar rcsD "$T/kept/lib/libkept.a" "$work/a.o" "$work/b.o"
myos_kept_version_hash >"$T/.myos-kept-version"
' 'PORT_LIBRARY=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="kept"' 'PORT_READY="kept/lib/libkept.a"'
sed 's|^if myos_kept_is_current|if { myos_kept_is_current \&\& [ -s "$T/kept/lib/libkept.a" ]; }|' \
  "$ROOT/packages/kept/build.sh" >"$ROOT/packages/kept/build.sh.new"
grep -q -e '-s "$T/kept/lib/libkept.a"' "$ROOT/packages/kept/build.sh.new"
mv "$ROOT/packages/kept/build.sh.new" "$ROOT/packages/kept/build.sh"
chmod +x "$ROOT/packages/kept/build.sh"
cat >"$ROOT/packages/kept/src/a.c" <<'EOF'
#include <base/point.h>
int kept_a(struct base_point *p) { return p->x; }
EOF
cat >"$ROOT/packages/kept/src/b.c" <<'EOF'
#include <base/box.h>
long kept_b(struct base_box *b) { return b->w; }
EOF

# Linked by clang itself, which finds its linker beside itself before it
# looks in PATH.
port driver '
rm -rf "$work" "$T/driver"
mkdir -p "$work" "$T/driver/bin"
$CC -I"$T/base/include" -c "$src/driver.c" -o "$work/driver.o"
clang -fuse-ld=lld -nostdlib -static -Wl,--entry=_start -o "$T/driver/bin/driver" "$work/driver.o" -L"$T/base/lib" -lbase
myos_driver_version_hash >"$T/.myos-driver-version"
echo driver >>"$ROOT/built"
' 'PORT_DEPS="base"' 'PORT_OUTPUTS="driver"' 'PORT_READY="driver/bin/driver"'
cp "$ROOT/packages/opaque/src/opaque.c" "$ROOT/packages/driver/src/driver.c"

# Configured as a configure script does it: its flags from base's
# pkg-config file, a probe compiled and gone, the answer in a header of
# its own; and its tree is gone when the build ends. It looks for what
# is beside its compiler, as a script that takes llvm-ar from there does
# (toolchain/libcxx/build.sh), and runs the compiler it finds there.
port probe '
rm -rf "$work" "$T/probe"
mkdir -p "$work" "$T/probe/lib"
beside="$(dirname "$(readlink -f "$(command -v clang)")")"
ls "$beside" >"$ROOT/beside-clang"
"$beside/clang" --version >/dev/null
flags="$(sed -n "s|^Cflags: ||p" "$T/base/lib/pkgconfig/base.pc" | sed "s|\${prefix}|$T/base|")"
printf "#include <base.h>\n#ifndef BASE_FAST\n#error slow\n#endif\n" >"$work/conftest.c"
if $CC $flags -c "$work/conftest.c" -o "$work/conftest.o" 2>/dev/null; then
  echo "#define HAVE_FAST 1" >"$work/config.h"
else
  : >"$work/config.h"
fi
rm -f "$work/conftest.c" "$work/conftest.o"
$CC $flags -I"$work" -c "$src/probe.c" -o "$work/probe.o"
ar rcsD "$T/probe/lib/libprobe.a" "$work/probe.o"
rm -rf "$work"
myos_probe_version_hash >"$T/.myos-probe-version"
echo probe >>"$ROOT/built"
' 'PORT_LIBRARY=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="probe"' 'PORT_READY="probe/lib/libprobe.a"'
cat >"$ROOT/packages/probe/src/probe.c" <<'EOF'
#include <base.h>
#include "config.h"
#ifdef HAVE_FAST
int probe(void) { return base_add(1, 2); }
#else
int probe(void) { return base_add(2, 1); }
#endif
EOF

# Built an arch at a time, over `two`, which is too.
port three '
for arch in $MYOS_THREE_ARCHES; do
  if (MYOS_THREE_ARCHES="$arch"; myos_three_is_current); then
    continue
  fi
  rm -rf "$work-$arch" "$T/three-$arch"
  mkdir -p "$work-$arch" "$T/three-$arch/lib"
  $CC -c "$src/three.c" -o "$work-$arch/three.o"
  ar rcsD "$T/three-$arch/lib/libthree.a" "$work-$arch/three.o"
  myos_three_version_hash >"$T/.myos-three-$arch-version"
  echo "three:$arch" >>"$ROOT/built"
done
' 'PORT_LIBRARY=1' 'PORT_ARCH_JOBS=1' 'PORT_DEPS="two"' 'PORT_OUTPUTS="three-{arch}"' 'PORT_READY="three-{arch}/lib/libthree.a"'
cat >"$ROOT/packages/three/src/three.c" <<'EOF'
int two(void);
int three(void) { return two() + 1; }
EOF

# Its build leaves no stamp: never current.
port lazy '
mkdir -p "$T/lazy"
echo lazy >>"$ROOT/built"
' 'PORT_OUTPUTS="lazy"'
echo 'nothing' >"$ROOT/packages/lazy/src/lazy.txt"

# One script for two ports, as scripts/build-c-smokes.sh is: `plain`, and
# with the argument `alt` the port whose own script ends in this one
# (user/c-mlibc/build.sh).
port plain '
mkdir -p "$work" "$T/$what/lib"
$CC -I"$T/base/include" -c "$src/plain.c" -o "$work/$what.o"
ar rcsD "$T/$what/lib/lib$what.a" "$work/$what.o"
"myos_${what}_version_hash" >"$T/.myos-$what-version"
echo "$what" >>"$ROOT/built"
' 'PORT_LIBRARY=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="plain"' 'PORT_READY="plain/lib/libplain.a"'
sed 's|^if myos_plain_is_current; then|what="${1:-plain}"\nif "myos_${what}_is_current"; then|' \
  "$ROOT/packages/plain/build.sh" >"$ROOT/packages/plain/build.sh.new"
grep -q -x 'what="${1:-plain}"' "$ROOT/packages/plain/build.sh.new"
mv "$ROOT/packages/plain/build.sh.new" "$ROOT/packages/plain/build.sh"
chmod +x "$ROOT/packages/plain/build.sh"
cat >"$ROOT/packages/plain/src/plain.c" <<'EOF'
#include <base/box.h>
long plain_w(struct base_box *b) { return b->w; }
EOF
mkdir -p "$ROOT/packages/alt"
printf '%s\n' 'PORT_BUILD=build.sh' 'PORT_LIBRARY=1' 'PORT_DEPS="base"' 'PORT_OUTPUTS="alt"' \
  'PORT_READY="alt/lib/libalt.a"' >"$ROOT/packages/alt/port.env"
cat >"$ROOT/packages/alt/build.sh" <<'EOF'
#!/bin/sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
. "$ROOT/scripts/myos-c-userspace-lib.sh"
exec "$ROOT/packages/plain/build.sh" alt
EOF
chmod +x "$ROOT/packages/alt/build.sh"

# ---- The cases ------------------------------------------------------------------

export MYOS_ROOT="$ROOT"
unset MYOS_SELF_HOST MYOS_PORT_BUILDING MYOS_PORT_HOOKED MYOS_LINK_LOG GITHUB_STEP_SUMMARY CC_PRINT_HEADERS CC_PRINT_HEADERS_FILE MYOS_TWO_ARCHES \
  MYOS_THREE_ARCHES CC_PRINT_OPTIONS CC_PRINT_OPTIONS_FILE \
  MYOS_CI_STORE MYOS_CI_STORE_OUT MYOS_CI_REGISTRY_PULL MYOS_CI_REGISTRY_PUSH COMPILER_PATH || true
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=scripts/ports.sh
. "$ROOT/scripts/ports.sh"
# shellcheck source=/dev/null
. "$ROOT/keys.sh"
ALL="base one two app opaque bypath tool"
BUILT=""
failed=0

# build PORT...: their build scripts in this order, as CI runs a port
# after the ports under it: what they said to $tmp/log, what was built
# (compiled) in BUILT. 1 when one of them fails.
build() {
  : >"$ROOT/built"
  _b_status=0
  for _b_port in "$@"; do
    "$ROOT/packages/$_b_port/build.sh" || { _b_status=1; break; }
  done >"$tmp/log" 2>&1
  BUILT="$(tr '\n' ' ' <"$ROOT/built")"
  BUILT="${BUILT% }"
  return "$_b_status"
}
must_build() {
  build "$@" || { cat "$tmp/log"; echo "FAIL: the build failed" >&2; exit 1; }
}
build_all() {
  # shellcheck disable=SC2086
  must_build $ALL
}
fail() {
  echo "FAIL: $*" >&2
  failed=1
}
# expect NAME BUILT [LOG LINE...]: what the last build built, and what it said.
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
# What a build of `app` from nothing makes now: the program at $tmp/fresh.
# (What is there of it is put back: the cases go on from its record.)
fresh_app() (
  rm -rf "$tmp/keep"
  mkdir "$tmp/keep"
  for f in app .myos-app-version .myos-app-requires .myos-app-relink; do
    mv "$T/$f" "$tmp/keep/$f"
  done
  env MYOS_PORT_BUILDING=app "$ROOT/packages/app/build.sh" >/dev/null 2>&1
  cp "$T/app/bin/app" "$tmp/fresh"
  rm -rf "$T/app" "$T/.myos-app-version"
  for f in app .myos-app-version .myos-app-requires .myos-app-relink; do
    mv "$tmp/keep/$f" "$T/$f"
  done
)

# A script alone, on a checkout with nothing built: the ports under it first.
must_build app
expect "a build script builds the ports under its own first" "base one two:x86_64 two:aarch64 two:riscv64 app" \
  "==> app: recorded what its build required: 3 headers read; 1 of 1 programs can be linked again"
build_all
expect "the first build builds everything" "opaque bypath tool" \
  "==> bypath: recorded what its build required: 2 headers read; 1 of 1 programs can be linked again" \
  "==> opaque: recompile: no build from its sources as they are, here or in the registry" \
  "0 of 1 programs can be linked again; not target/opaque/bin/opaque"
build_all
expect "a second build builds nothing" ""
if grep -q '==>' "$tmp/log"; then
  fail "a build of what is current says something"
fi

# The records say what was read, and nothing of this machine.
records=""
for piece in base one two-x86_64 two-aarch64 two-riscv64 app opaque bypath tool; do
  records="$records $T/.myos-$piece-requires"
done
# shellcheck disable=SC2086
if grep -q "$tmp" $records \
  || ! grep -q '^h base target/base/include/base/point.h ' "$T/.myos-one-requires" \
  || grep -q 'box.h' "$T/.myos-one-requires" \
  || ! grep -q '^g base target/base/lib/pkgconfig/base.pc$' "$T/.myos-one-requires" \
  || ! grep -q '^g base target/base/share/base/words.txt$' "$T/.myos-one-requires" \
  || grep -q 'base-host' "$T/.myos-one-requires" \
  || ! grep -q '^h base target/base/include/base/box.h ' "$T/.myos-two-aarch64-requires" \
  || ! grep -q '^s base target/base/lib/libbase.a base_area$' "$T/.myos-two-riscv64-requires" \
  || ! grep -q '^r 1 ld.lld$' "$T/.myos-app-requires" \
  || ! grep -q '^x 1 dep [0-9a-f]* target/two-x86_64/lib/libtwo.a$' "$T/.myos-app-requires" \
  || ! grep -q '^t base target/base/include target/app/sdk/include$' "$T/.myos-app-requires" \
  || ! grep -q '^c base target/base/share/base/words.txt target/app/sdk/words.txt ' "$T/.myos-app-requires" \
  || ! grep -q '^f base target/base/share/base/words.txt ' "$T/.myos-app-requires" \
  || ! grep -q '^o target/opaque/bin/opaque$' "$T/.myos-opaque-requires" \
  || ! grep -q '^image ' "$T/.myos-tool-requires" \
  || grep -q '^image ' "$T/.myos-app-requires"; then
  fail "the records are not what the builds read"
fi
# In the registry's artifact with the outputs, and not in their hash.
outputs="$(myos_port_outputs one; myos_port_outputs two x86_64; myos_port_outputs base)"
if [ "$(printf '%s\n' "$outputs" | grep requires | tr '\n' ' ')" != "target/.myos-one-requires target/.myos-two-x86_64-requires target/.myos-base-requires " ]; then
  fail "the records are not among the outputs"
fi
before="$(myos_outputs_hash_files one)"
cp "$T/.myos-one-requires" "$tmp/record"
echo "line later later" >>"$T/.myos-one-requires"
[ "$(myos_outputs_hash_files one)" = "$before" ] || fail "a record is in its port's output hash"
cp "$tmp/record" "$T/.myos-one-requires"
[ ! -e "$ROOT/target/.myos-build/app" ] || fail "a build's log outlives it"

# The libc's own C: its interface is what it was, and no library over it
# has another key; the programs link it.
edit base/src/base.c 's/return a + b;/return b + a;/'
cp "$T/app/bin/app" "$tmp/app.before"
build_all
expect "an implementation change links the program again, and compiles the one whose link was not seen" "base opaque" \
  "==> base: recompile: its own sources changed" \
  "==> app: relink: base changed, and still supplies what its compiles required: linked target/app/bin/app again" \
  "==> opaque: recompile: base changed what a program links, and no link of target/opaque/bin/opaque was kept" \
  "==> bypath: relink: base changed, and still supplies what its compiles required: linked target/bypath/bin/bypath again"
fresh_app
if cmp -s "$T/app/bin/app" "$tmp/app.before" || ! cmp -s "$T/app/bin/app" "$tmp/fresh"; then
  fail "the program linked again is not the one a build makes"
fi

edit base/src/base.h 's/^int base_add/int base_unused(int a);\
int base_add/'
edit base/src/base.c 's/^int base_add/int base_unused(int a) { return a; }\
int base_add/'
GITHUB_STEP_SUMMARY="$tmp/summary"
export GITHUB_STEP_SUMMARY
build_all
unset GITHUB_STEP_SUMMARY
expect "an addition nobody uses compiles nobody whose link is known" "base opaque" \
  "==> one: reuse: base changed, and still supplies what its build required" \
  "==> two:x86_64: reuse: base changed" "==> two:riscv64: reuse: base changed" "==> tool: reuse: base changed" \
  "==> app: relink: base changed, and still supplies what its compiles required: linked target/app/bin/app again (target/base/lib/libbase.a changed), copied 1 of its files anew (target/base/include/base.h changed)"
cmp -s "$T/base/include/base.h" "$T/app/sdk/include/base.h" || fail "a header it ships was not copied again"
# shellcheck disable=SC2016
grep -F -q -e '- `one`: **reuse**: base changed' "$tmp/summary" || fail "the job's summary does not say what was reused"
build_all
expect "and what was reused is current" ""

# A header nobody read, and the same archive.
cat >"$ROOT/packages/base/src/extra.h" <<'EOF'
struct base_extra { int e; };
EOF
build_all
expect "a new header is one more file to ship" "base" \
  "==> one: reuse: base changed" "==> opaque: reuse: base changed" \
  "==> app: repackage: base changed, and still supplies what its compiles required: copied 1 of its files anew"
cmp -s "$T/base/include/base/extra.h" "$T/app/sdk/include/base/extra.h" || fail "a new header was not shipped"

# The CI image: in every key, and the tools of a build, not what it made
# (but a program that runs on that image).
echo "# another tool" >>"$ROOT/Dockerfile"
build_all
expect "a change to the CI image alone compiles the build machine's program" "tool" \
  "==> base: reuse: nothing it was built from changed" "==> one: reuse: nothing it was built from changed" \
  "==> two:aarch64: reuse: nothing it was built from changed" "==> app: reuse: nothing it was built from changed" \
  "==> opaque: reuse: nothing it was built from changed" \
  "==> tool: recompile: its outputs hold programs of the build machine, built in another CI image"
build_all
expect "and they are current under the new keys" ""

edit base/src/box.h 's/int w; int h;/long w; long h;/'
build_all
expect "a struct one of them compiles against compiles that one" "base two:x86_64 two:aarch64 two:riscv64 opaque" \
  "==> one: reuse: base changed" "==> tool: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/include/base/box.h: it now declares base_box, a name the build had seen" \
  "==> app: relink: base, two:x86_64, two:aarch64, two:riscv64 changed, and still supply" \
  "linked target/app/bin/app again (target/base/lib/libbase.a, target/two-x86_64/lib/libtwo.a changed), copied 1 of its files anew (target/base/include/base/box.h changed)"
fresh_app
cmp -s "$T/app/bin/app" "$tmp/fresh" || fail "the program linked with the new library is not the one a build makes"

edit base/src/point.h 's/int x; int y;/int y; int x;/'
build_all
# The others read it, and only `one` names it: a declaration nobody of a
# port's own files names is nothing to that port, in a header it read
# or not.
expect "and of the others, the one that names it" "base one opaque" \
  "==> one: recompile: base: target/base/include/base/point.h: it now declares base_point, a name the build had seen" \
  "==> two:aarch64: reuse: base changed" "==> tool: reuse: base changed" \
  "==> bypath: relink: base changed, and still supplies what its compiles required" \
  "==> app: relink: base changed, and still supplies what its compiles required: linked target/app/bin/app again (target/base/lib/libbase.a changed), copied 1 of its files anew (target/base/include/base/point.h changed)"
fresh_app
cmp -s "$T/app/bin/app" "$tmp/fresh" || fail "the program linked with the library compiled again is not the one a build makes"

edit one/src/one.c 's/BASE_VERSION)/BASE_VERSION + 1)/'
build_all
expect "its own sources compile it whatever its record says" "one" \
  "==> one: recompile: its own sources changed" "==> app: relink: one changed"

edit base/src/box.h 's/^#define BASE_BOX_H/#define BASE_BOX_H\
#define base_box base_box_v2/'
must_build base one two tool
expect "a macro of a name a build had seen compiles it" "base two:x86_64 two:aarch64 two:riscv64" \
  "==> one: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/include/base/box.h: it now defines base_box, a name the build had seen"
build_all

# A macro no header spells, that a source has its own number for: what
# the compiles' sources saw is in the record with what the headers did.
edit base/src/base.h 's/^int base_add/#define BASE_SPARE 64\
int base_add/'
must_build base one two
expect "a macro only a source tests compiles that source's port" "base one" \
  "==> one: recompile: base: target/base/include/base.h: it now defines BASE_SPARE, a name the build had seen" \
  "==> two:x86_64: reuse: base changed"
build_all

# A file it ships as a dependency's and that is gone is put back before
# the port is current again, with what else there is to copy.
rm "$T/app/sdk/include/base/box.h"
edit base/src/point.h 's/^struct base_point/struct base_spot { int s; };\
struct base_point/'
must_build base app
expect "a copy that is gone is put back" "base" \
  "==> app: repackage: base changed" "target/base/include/base/point.h changed" \
  "put back 1 of its files that were gone or no longer a dependency's (target/app/sdk/include/base/box.h)"
cmp -s "$T/base/include/base/box.h" "$T/app/sdk/include/base/box.h" || fail "the copy that was gone was not put back"
build_all

# Nor is a port current with a file of its own missing that its script's
# own test does not look at (a header it installs: the ports over it
# compile against it), whatever else its record would answer.
rm "$T/one/include/one.h"
edit base/src/base.h 's/^int base_add/int base_unused_again(int a);\
int base_add/'
must_build base one
expect "a port with a file of its own missing is built" "base one" \
  "==> one: recompile: target/one/include/one.h, a file its build made, is gone"
[ -f "$T/one/include/one.h" ] || fail "the file that was missing is still missing"
build_all

# Never without its record, nor with an output missing.
rm "$T/.myos-one-requires" "$T/two-aarch64/lib/libtwo.a"
edit base/src/base.h 's/^int base_add/int base_unused_too(int a);\
int base_add/'
build_all
expect "nothing is reused without its record or its outputs" "base one two:aarch64" \
  "==> one: recompile: no build from its sources as they are, here or in the registry" \
  "==> two:x86_64: reuse: base changed" \
  "==> two:aarch64: recompile: target/two-aarch64/lib/libtwo.a, a file its build made, is gone" \
  "==> app: repackage: base changed"
# Built over what a build with no record left: nothing says what that
# build read, and nothing of it is in what this one made, which made
# every directory it compiled in and every object in its archive. Its
# record is of what it read, as a first build's.
if grep -q -e '^H base ' -e '^i \*$' "$T/.myos-one-requires" \
  || ! grep -q '==> one: recorded what its build required: 2 headers read; it made every directory it compiled and linked in' "$tmp/log"; then
  fail "a port built from nothing over a build with no record requires every header"
fi
[ ! -e "$T/.myos-one-requires.before" ] || fail "what the record holds was kept beside it"
edit base/src/base.h 's/^int base_add/int base_unused_again(int a);\
int base_add/'
must_build base one
expect "and is reused as any other" "base" "==> one: reuse: base changed, and still supplies what its build required"
build_all

# The declaration stays and the function goes: the headers say nothing.
cp "$ROOT/packages/base/src/base.c" "$tmp/base.c"
edit base/src/base.c 's/^int base_area.*$//'
must_build base one two
expect "a function gone compiles who called it" "base two:x86_64 two:aarch64 two:riscv64" \
  "==> one: reuse: base changed" \
  "==> two:x86_64: recompile: base: target/base/lib/libbase.a no longer defines base_area"
cp "$tmp/base.c" "$ROOT/packages/base/src/base.c"
build_all

# One arch of a port built an arch at a time: the others are not asked.
edit base/src/box.h 's/long w; long h;/long h; long w;/'
MYOS_TWO_ARCHES=aarch64
export MYOS_TWO_ARCHES
must_build base two
unset MYOS_TWO_ARCHES
expect "a run for one arch is of that arch" "base two:aarch64" "==> two:aarch64: recompile: base: target/base/include/base/box.h"
if grep -q -e 'two:x86_64' -e 'two:riscv64' "$tmp/log"; then
  fail "a run for one arch asked another's record"
fi
build_all
expect "and the others in theirs" "two:x86_64 two:riscv64 opaque"

# A port built an arch at a time over another: one arch of it, where
# only that arch of the other is built, has a key (of that arch's piece)
# and a record, and is current; with the others there its key is the one
# every arch has, and its record answers for it.
rm -rf "$T/two-x86_64" "$T/two-riscv64" "$T/.myos-two-x86_64-version" "$T/.myos-two-riscv64-version" \
  "$T/.myos-two-x86_64-outputs" "$T/.myos-two-riscv64-outputs" "$T/.myos-two-x86_64-requires" "$T/.myos-two-riscv64-requires"
MYOS_TWO_ARCHES=aarch64 MYOS_THREE_ARCHES=aarch64
export MYOS_TWO_ARCHES MYOS_THREE_ARCHES
must_build three
expect "one arch of a port, over that arch alone of the port under it, is built" "three:aarch64" \
  "==> three:aarch64: recorded what its build required: "
case "$(myos_three_version_hash)" in
  unknown-*) fail "one arch of a port over one arch of another has no key" ;;
esac
(myos_three_is_current) || fail "one arch of a port over one arch of another is not current when built"
must_build three
expect "and current" ""
edit two/src/two.c 's/return base_area(&b);/return 0 + base_area(\&b);/'
must_build two three
expect "and asked its record when that arch changes" "two:aarch64" \
  "==> three:aarch64: reuse: two:aarch64 changed, and still supplies what its build required"
unset MYOS_TWO_ARCHES MYOS_THREE_ARCHES
must_build two three
expect "and when the other arches come" "two:x86_64 two:riscv64 three:x86_64 three:riscv64" \
  "==> three:aarch64: reuse: "

# A port that is configured first: what its probe read is kept while it
# is there (the probe is gone before the build ends, and the tree with
# its answer after it), and of base's other files it requires as they
# are the one it opened.
must_build probe
expect "a port a probe configures" "probe" \
  "==> probe: recorded what its build required: 2 headers read; 1 of the 2 other files of its dependencies opened"
if grep -q '^i \*$' "$T/.myos-probe-requires" \
  || ! grep -q '^f base target/base/lib/pkgconfig/base.pc ' "$T/.myos-probe-requires" \
  || ! grep -q '^g base target/base/share/base/words.txt$' "$T/.myos-probe-requires"; then
  fail "the record of a configured port is not what its build read"
fi
# The compiler a watched build finds is the watch's: what the build finds
# beside it is what is beside the real one.
ls "$(dirname "$(readlink -f "$(command -v clang)")")" >"$tmp/beside-clang"
cmp -s "$ROOT/beside-clang" "$tmp/beside-clang" \
  || fail "a watched build does not find beside its compiler what is beside the real one"
echo 'one two three four' >"$ROOT/packages/base/src/words.txt"
must_build base one probe
expect "a file nobody opened changes for nobody" "base" \
  "==> one: reuse: base changed, and still supplies what its build required" \
  "==> probe: reuse: base changed, and still supplies what its build required"
echo 2 >"$ROOT/packages/base/src/version"
must_build base one probe
expect "a file one of them opened compiles that one" "base probe" \
  "==> one: reuse: base changed, and still supplies what its build required" \
  "==> probe: recompile: base: target/base/lib/pkgconfig/base.pc changed"
edit base/src/base.h 's/^int base_add/#define BASE_FAST 1\
int base_add/'
must_build base one probe
expect "a macro only a probe tested compiles the port it configured" "base probe" \
  "==> one: reuse: base changed, and still supplies what its build required" \
  "==> probe: recompile: base: target/base/include/base.h: it now defines BASE_FAST, a name the build had seen"
# Built by a build that left no record (before there were records): the
# next build makes its tree anew, and requires what it read alone.
rm "$T/.myos-probe-requires"
edit base/src/base.h 's/^int base_add/int base_unused_more(int a);\
int base_add/'
must_build base probe
expect "a port with no record is built" "base probe" \
  "==> probe: recompile: no build from its sources as they are, here or in the registry" \
  "it made every directory it compiled and linked in, and every object in what it made: nothing of the build before it is required"
if grep -q -e '^H base ' -e '^i \*$' "$T/.myos-probe-requires"; then
  fail "a port built from nothing over a build with no record requires every header"
fi
edit base/src/base.h 's/^int base_add/int base_unused_most(int a);\
int base_add/'
must_build base probe
expect "and reused from then on" "base" "==> probe: reuse: base changed, and still supplies what its build required"
build_all

# The registry: what is not here is its last build from the same sources,
# asked the same; the objects of its links only when one is run.
key="$(sed -n 's/^store //p' "$T/.myos-app-requires")"
(
  cd "$ROOT"
  for f in $(myos_port_outputs app); do
    [ ! -e "$f" ] || echo "$f"
  done | tar -cf "registry/app.req-$(myos_key_own app).tar" -T -
  tar -cf "registry/app.relink-$key.tar" target/.myos-app-relink
)
wipe_app() {
  rm -rf "$T/app" "$T/.myos-app-version" "$T/.myos-app-outputs" "$T/.myos-app-requires" "$T/.myos-app-relink" \
    "$T/.myos-app-requires.pulled" "$T/.myos-app-requires.before"
}
wipe_app
build_all
expect "the registry's build from the same sources is reused" "" \
  "registry: app.req-" "==> app: reuse: nothing it was built from changed"
[ ! -e "$T/.myos-app-relink" ] || fail "the objects of its links were fetched for nothing"
[ -e "$T/.myos-app-requires.pulled" ] || fail "the registry's build, where there was none, is not known as that"
wipe_app
edit base/src/base.c 's/return b + a;/return a + b;/'
build_all
expect "and linked again from the registry's objects" "base opaque" \
  "registry: app.req-" "registry: app.relink-$key.tar" \
  "==> app: relink: base changed, and still supplies what its compiles required: linked target/app/bin/app again"
fresh_app
cmp -s "$T/app/bin/app" "$tmp/fresh" || fail "the program linked from the registry's objects is not the one a build makes"
wipe_app
rm "$ROOT/registry/app.relink-$key.tar"
edit base/src/base.c 's/return a + b;/return a + b + 0;/'
build_all
expect "or compiled where the registry has no objects" "base app opaque" \
  "==> app: recompile: a dependency changed what its programs link, and the objects to link them again are not here"
# (Built from nothing after the registry's: a record of itself alone.)
if [ -e "$T/.myos-app-requires.pulled" ] || [ -e "$T/.myos-app-requires.before" ]; then
  fail "the build after the registry's left what it carried"
fi
wipe_app
MYOS_CI_REGISTRY_PULL=0
export MYOS_CI_REGISTRY_PULL
build_all
unset MYOS_CI_REGISTRY_PULL
expect "and the registry is not asked where it is turned off" "app" \
  "==> app: recompile: no build from its sources as they are"
if grep -q '^registry:' "$tmp/log"; then
  fail "the registry was asked with MYOS_CI_REGISTRY_PULL=0"
fi

# The store of a run (a pull request's jobs hand each other what they
# build, and push to no registry): a job's build of the same sources under
# another key, over a dependency that came out otherwise there, is asked
# the same. By the real scripts/ci-registry.sh, with an oras that has
# nothing.
mkdir "$ROOT/oras"
printf '#!/bin/sh\nexit 1\n' >"$ROOT/oras/oras"
chmod +x "$ROOT/oras/oras"
build_all
(
  unset GITHUB_TOKEN GH_TOKEN
  MYOS_CI_REGISTRY_PUSH=false MYOS_CI_STORE_OUT="$ROOT/store" MYOS_ORAS_BINDIR="$ROOT/oras" \
    "$ROOT/scripts/the-registry.sh" push app
) >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "the push to the run's store failed"; }
[ "$(cat "$ROOT"/store/ci-app-*.own 2>/dev/null)" = "$(myos_key_own app)" ] \
  || fail "the run's store does not say what its build of app was built from"
wipe_app
cat >>"$ROOT/packages/base/src/extra.h" <<'EOF'
struct base_more { int m; };
EOF
(
  unset GITHUB_TOKEN GH_TOKEN
  MYOS_CI_STORE="$ROOT/store" MYOS_ORAS_BINDIR="$ROOT/oras"
  export MYOS_CI_STORE MYOS_ORAS_BINDIR
  build_all
  printf '%s' "$BUILT" >"$tmp/built"
)
BUILT="$(cat "$tmp/built")"
expect "a build of this run under another key is taken and asked" "base" \
  "registry candidate app: a build from the same sources, for other dependencies (from the store of this run)" \
  "==> app: repackage: base changed, and still supplies what its compiles required: copied 1 of its files anew"
wipe_app
rm "$ROOT"/store/ci-app-*.own
(
  unset GITHUB_TOKEN GH_TOKEN
  MYOS_CI_STORE="$ROOT/store" MYOS_ORAS_BINDIR="$ROOT/oras"
  export MYOS_CI_STORE MYOS_ORAS_BINDIR
  build_all
  printf '%s' "$BUILT" >"$tmp/built"
)
BUILT="$(cat "$tmp/built")"
expect "and one the store does not name is not" "app" \
  "registry candidate app: none" "==> app: recompile: no build from its sources as they are"

# An oras that could not be fetched as the file its pin names (here: an
# archive of another program, from a curl that answers anything) is not
# installed, and nothing of it is run: the registry then has no answer.
mkdir "$ROOT/fetch" "$ROOT/no-oras"
printf '#!/bin/sh\n: >"%s/ran"\n' "$ROOT/fetch" >"$ROOT/fetch/oras"
chmod +x "$ROOT/fetch/oras"
tar -czf "$ROOT/fetch/oras.tar.gz" -C "$ROOT/fetch" oras
cat >"$ROOT/fetch/curl" <<EOS
#!/bin/sh
while [ \$# -gt 1 ]; do
  [ "\$1" != -o ] || cp "$ROOT/fetch/oras.tar.gz" "\$2"
  shift
done
EOS
chmod +x "$ROOT/fetch/curl"
if (
  unset GITHUB_TOKEN GH_TOKEN MYOS_CI_STORE
  PATH="$ROOT/fetch:$PATH" MYOS_ORAS_BINDIR="$ROOT/no-oras" "$ROOT/scripts/the-registry.sh" pull-candidate app
) >"$tmp/log" 2>&1; then
  cat "$tmp/log"
  fail "a registry without its oras answered"
elif [ -e "$ROOT/no-oras/oras" ] || [ -e "$ROOT/fetch/ran" ]; then
  cat "$tmp/log"
  fail "an oras that is not the file its pin names was installed or run"
elif ! grep -q 'is not the file its pin names' "$tmp/log"; then
  cat "$tmp/log"
  fail "a fetch that failed its check was not said"
else
  echo "ok: an oras that fails its checksum is neither installed nor run"
fi

# A build that fails: its status, and nothing that says the port is built.
cp "$ROOT/packages/one/src/one.c" "$tmp/one.c"
echo 'int broken(void) { return; } }' >>"$ROOT/packages/one/src/one.c"
if build one; then
  fail "a build that failed ended well"
fi
if [ -e "$T/.myos-one-requires" ] || (myos_one_is_current); then
  fail "a build that failed left the port as built"
fi
# (What it compiled before it failed may be in its tree: its log stays
# for the record of the build that goes on from there.)
[ -s "$T/.myos-build/one/headers.kept" ] || fail "a build that failed left no log of what it read"
cp "$tmp/one.c" "$ROOT/packages/one/src/one.c"
build_all
expect "and is built when it can be" "one"
if [ -e "$T/.myos-build/one" ] || [ -e "$T/.myos-one-requires.before" ] \
  || ! grep -q '^h base target/base/include/base/point.h ' "$T/.myos-one-requires"; then
  fail "the build after one that failed left its record or its log wrong"
fi

# A script that builds in a tree it keeps compiles what changed: the
# record is of what every object in the tree read, not of this build's
# compiles alone.
must_build kept
expect "a port built in a tree it keeps" "kept:a kept:b" "==> kept: recorded what its build required: "
edit kept/src/a.c 's/return p->x;/return p->x + 0;/'
must_build kept
expect "is compiled where it changed" "kept:a" "==> kept: recompile: its own sources changed"
grep -q '^h base target/base/include/base/box.h ' "$T/.myos-kept-requires" \
  || fail "the record of a build in a kept tree forgot what the build before read"
edit base/src/box.h 's/long h; long w;/long w; long h;/'
must_build base kept
expect "and still requires what its other objects read" "base" \
  "==> kept: recompile: base: target/base/include/base/box.h"

# Built by a build that left no record, in the tree it keeps: the objects
# of that build are in what the next one makes, and nothing says what
# they read. Every header of the ports under it is required as it is.
rm "$T/.myos-kept-requires"
edit base/src/base.h 's/^int base_add/int base_unused_last(int a);\
int base_add/'
must_build base kept
expect "a port with no record, in a tree it keeps, compiles what changed" "base" \
  "==> kept: recompile: no build from its sources as they are, here or in the registry"
grep -q '^H base ' "$T/.myos-kept-requires" \
  || fail "the record of a build over objects nothing knows requires only what the build read"
edit kept/src/a.c 's/return p->x + 0;/return 0 + p->x;/'
must_build kept
expect "and one of its files" "kept:a" "==> kept: recompile: its own sources changed"
grep -q '^H base ' "$T/.myos-kept-requires" \
  || fail "a build that compiled one file of a kept tree is taken for one from nothing"

# Current by its stamp, and its script's own test says no: built by the
# script as before there were records, from the sources and the ports
# its record is of.
: >"$T/kept/lib/libkept.a"
must_build kept
expect "a port its own script finds wanting is built" ""
[ -s "$T/kept/lib/libkept.a" ] || fail "the port its script found wanting was not built"
[ -f "$T/.myos-kept-requires" ] || fail "the port its script found wanting lost its record"

# A stamp taken away asks for a build, whatever the record says.
rm "$T/.myos-kept-version"
must_build kept
expect "a stamp taken away is a build asked for" "" "==> kept: recompile: it has no stamp"
(myos_kept_is_current) || fail "the port whose stamp was taken away was not built"

# A link the compiler runs is a link like any other.
must_build driver
expect "a program the compiler links itself is linked through the watch" "driver" \
  "==> driver: recorded what its build required: " "1 of 1 programs can be linked again"
edit base/src/base.c 's/return a + b + 0;/return 0 + a + b;/'
must_build base driver
expect "and linked again" "base" "==> driver: relink: base changed"

# A build that ends well and leaves its port not current (here: no
# stamp) ends well, with no record.
must_build lazy
expect "a build that leaves its port not current still ends well" "lazy" \
  "==> lazy: no record: its build ended well and left it not current"
[ ! -e "$T/.myos-lazy-requires" ] || fail "a port that is not current has a record"

# A script that a port's own script ends in is that port's build, taken
# in hand once: not the build of the port the script is of when it is
# run by itself.
must_build alt
expect "a script two ports share builds the one that was asked" "alt" \
  "==> alt: recorded what its build required: "
! grep -q -e '==> plain' "$tmp/log" || fail "the script alt ends in was taken for a build of plain"
! (myos_plain_is_current) || fail "plain was built by the build of alt"
must_build plain
expect "and the other by itself" "plain" "==> plain: recorded what its build required: "

# A build nothing watched (here: as on myos) leaves the record of the
# build before beside what it made: the record is not asked. The ports
# under it are then as that record has them, and what is here was
# compiled against another struct.
edit base/src/box.h 's/long w; long h;/long h; long w;/'
must_build base
MYOS_SELF_HOST=1 "$ROOT/packages/plain/build.sh" >"$tmp/log" 2>&1 || { cat "$tmp/log"; fail "the build nothing watches failed"; }
(myos_plain_is_current) || fail "the build nothing watches left plain not current"
edit base/src/box.h 's/long h; long w;/long w; long h;/'
must_build base plain
expect "a record is not asked about a build it is not of" "base plain" \
  "==> plain: recompile: what is here was built again with nothing watching: its record is of the build before"

if [ "$failed" = 0 ]; then
  echo "requirement records: all passed"
fi
exit "$failed"
