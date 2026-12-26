#!/bin/sh
# Host test of prepare_root. An empty cached index keeps it offline.
set -eu
cd "$(dirname "$0")/../.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cc -O2 -Ilinux-compat -Iuser/get-myos user/get-myos/pkgtools.c -x c - -lz -o "$work/prepare" <<'C'
#include <stdio.h>
#include <stdlib.h>

static FILE *test_fdopen(int fd, const char *mode) {
    return getenv("FAIL_FDOPEN") ? NULL : fdopen(fd, mode);
}

static int test_fclose(FILE *f) {
    int result = fclose(f);
    return getenv("FAIL_FCLOSE") ? EOF : result;
}

#define fdopen test_fdopen
#define fclose test_fclose
#include "alpine.h"

int main(int argc, char **argv) {
    int bootstrapped;
    pkg_root = argv[1];
    return prepare_root(1, 0, &bootstrapped);
}
C

root="$work/root"
mkdir -p "$root/.get-alpine"
touch "$root/.get-alpine/index"
dns="$root/etc/resolv.conf"
repos="$root/etc/apk/repositories"

# A non-directory in the path is a creation error.
touch "$root/etc"
if "$work/prepare" "$root" 2>"$work/error"; then exit 1; fi
grep -Fq "cannot create $dns" "$work/error"
rm "$root/etc"

if FAIL_FDOPEN=1 "$work/prepare" "$root" 2>"$work/error"; then exit 1; fi
grep -Fq "cannot write $dns" "$work/error"
test ! -e "$dns"

# Preserve custom DNS settings while retrying the repositories file.
echo 'nameserver 192.0.2.1' > "$dns"
if FAIL_FCLOSE=1 "$work/prepare" "$root" 2>"$work/error"; then exit 1; fi
grep -Fq "cannot write $repos" "$work/error"
test ! -e "$repos"

"$work/prepare" "$root"
grep -qxF 'nameserver 192.0.2.1' "$dns"
grep -q '/main$' "$repos"
grep -q '/community$' "$repos"
