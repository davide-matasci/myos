#!/bin/sh
# Prepare a myos build tree from fetched upstream oksh (pconfig.h + patches).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
"$ROOT/ports/oksh/fetch.sh"

OKSH="$ROOT/target/oksh-src"
WORK="$ROOT/target/oksh-myos-build"
MYOS="$ROOT/ports/oksh"

rm -rf "$WORK"
mkdir -p "$WORK"

# The tree without the history and the manuals.
cp -a "$OKSH/." "$WORK/"
rm -rf "$WORK/.git" "$WORK/.myos-rev" "$WORK/CVS"
find "$WORK" -name '*.1' -exec rm -f {} +

cp "$MYOS/pconfig.h" "$WORK/pconfig.h"
# Replace ulimit rather than a 200-line reverse patch (needs getrlimit).
cp "$MYOS/c_ulimit.c" "$WORK/c_ulimit.c"
# shf.c stays pristine stock: F_DUPFD/SYS_DUPFD is implemented, so SHF_MAPHI
# remaps low fds above FDBASE (needed so pipeline/redirection shf handles do
# not collide with 0/1/2 — the old "no F_DUPFD" stub made `cat | cat` race).

# tty.c stays pristine stock: myos implements /dev/tty, F_DUPFD/F_DUPFD_CLOEXEC
# and libgloss termios, so oksh's real tty_init (dup console via F_DUPFD into
# tty_fd at FDBASE) works unchanged — no replacement shim needed.

patch_copy() {
  patch -d "$WORK" -p0 --forward --batch < "$MYOS/$1.myos.patch"
}

patch_copy main
patch_copy jobs
patch_copy c_sh
patch_copy lex
# A comment inside $(...) is one: its quotes do not open a string.
patch_copy comsub
# Not SMALL (the history file, KSH_VERSION), but no curses: Ctrl-L's
# terminfo clear needs it (pconfig.h's NO_CURSES).
patch_copy nocurses
patch_copy exec
patch_copy trap

echo "oksh myos tree -> $WORK"
