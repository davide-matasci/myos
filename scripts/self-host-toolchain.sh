#!/bin/sh
# self-host-toolchain.sh [-r APPS] [libcxx|llvm|rustc]
#
# Build on myos what myos's own compiler is made of, with myos's own
# compiler, for the arch it runs on (docs/userspace.md "Building the
# compiler on myos").
#
# mlibc first (toolchain/mlibc/build.sh, by meson), unless
# scripts/self-host.sh, which builds it for the image, left it in
# target/mlibc-<arch>.
#
# LLVM's C++ runtimes against that mlibc (toolchain/libcxx/build.sh:
# libc++, libc++abi and libunwind, by LLVM's CMake with the cmake app and
# samurai): target/libcxx-<arch>, what every C++ program of myos links,
# the compiler among them.
#
# Then the compiler (packages/llvm/build.sh: LLVM, clang and lld, one
# program, the llvm app's; compiled by packages/llvm-libs/build.sh into
# target/llvm-libs-<arch>, with every library of LLVM for the Rust
# compiler to link, and linked from there): target/llvm-<arch>, built by
# the llvm app's clang against the mlibc and the libc++ built before it. Hours where
# the machine runs on the host's CPU, days under emulation; a run that
# stops goes on where it stopped.
#
# Then the Rust compiler (packages/rustc/build.sh: the compiler and the
# std of <arch>-unknown-myos-mlibc, with core and alloc for the arch's
# bare-metal targets), from the source of the pinned nightly, by the
# rustc app, which is that nightly: target/rustc-<arch>. Against the
# LLVM libraries the step before left (target/llvm-libs-<arch>/dev), or the
# llvm-dev app's when it did not run. No cargo yet (issue #829).
#
# `libcxx` stops after the C++ runtimes and `llvm` after LLVM, clang and
# lld; `rustc` builds the runtimes and the Rust compiler, without LLVM
# (the llvm-dev app in its place); no word builds everything.
#
# The sources are fetched here (llvm-project at its pin, the directories
# the build reads: scripts/fetch-rev.sh), over the network, in a plain
# checkout and in the myos-src package's tree alike: the package does not
# carry them. The Rust compiler's is the nightly's source tarball
# (packages/rustc/fetch.sh).
#
#     get-myos -r /mnt/apps llvm cmake meson python patch rustc
#     sh /mnt/myos-master/scripts/self-host-toolchain.sh -r /mnt/apps
set -euo pipefail

apps=
if [ "${1-}" = -r ]; then
	[ $# -ge 2 ] || { echo "usage: self-host-toolchain.sh [-r APPS] [libcxx|llvm|rustc]" >&2; exit 2; }
	apps=$2
	shift 2
fi
upto=${1-all}
case $upto in
libcxx | llvm | rustc | all) ;;
*) echo "usage: self-host-toolchain.sh [-r APPS] [libcxx|llvm|rustc]" >&2; exit 2 ;;
esac
SRC=$(cd "$(dirname "$0")/.." && pwd)

# The rest runs in the view of the apps (run-myos): clang and lld, cmake
# and its ninja, meson (mlibc's), python (LLVM's CMake asks for it) and
# patch; for the Rust compiler, the rustc app and, without an LLVM built
# here, llvm-dev.
if [ -z "${MYOS_SELF_HOST-}" ]; then
	view=llvm,cmake,samurai,meson,python,patch
	case $upto in
	rustc) view=$view,rustc,llvm-dev ;;
	all) view=$view,rustc ;;
	esac
	MYOS_SELF_HOST=1 exec run-myos ${apps:+-r "$apps"} "$view:/bin/sh" \
		"$SRC/scripts/self-host-toolchain.sh" "$upto"
fi

arch=$(uname -m)
cd "$SRC"
mkdir -p target
# The CA bundle of the fetches (scripts/git-tree.py): the system's.
export SSL_CERT_FILE="${SSL_CERT_FILE:-/lib/cacert.pem}"

# The builds say nothing while they run: how far, a minute at a time.
t0=$(date +%s)
(
	while sleep 60; do
		echo "self-host-toolchain: $(($(date +%s) - t0)) s, $(find "target/libcxx-build-$arch" -name '*.o' 2> /dev/null | grep -c .) objects of the C++ runtimes, $(find "target/llvm-build-$arch" -name '*.o' 2> /dev/null | grep -c .) of LLVM, $(find target/rustc-build -name '*.rmeta' 2> /dev/null | grep -c .) crates of the Rust compiler"
	done
) &
beat=$!
trap 'kill $beat 2> /dev/null' EXIT

if [ ! -f "target/mlibc-$arch/lib/libc.a" ]; then
	echo "self-host-toolchain: building mlibc for $arch"
	sh toolchain/mlibc/build.sh > target/mlibc-build.log 2>&1 \
		|| { tail -n 40 target/mlibc-build.log >&2; exit 1; }
	echo "self-host-toolchain: mlibc built in $(($(date +%s) - t0)) s"
fi

echo "self-host-toolchain: building libc++, libc++abi and libunwind for $arch"
t1=$(date +%s)
sh toolchain/libcxx/build.sh > target/libcxx-build.log 2>&1 \
	|| { tail -n 40 target/libcxx-build.log >&2; exit 1; }
echo "self-host-toolchain: the C++ runtimes built in $(($(date +%s) - t1)) s: $SRC/target/libcxx-$arch"
[ "$upto" != libcxx ] || exit 0

if [ "$upto" != rustc ]; then
	echo "self-host-toolchain: building LLVM, clang and lld for $arch"
	t1=$(date +%s)
	sh packages/llvm/build.sh > target/llvm-build.log 2>&1 \
		|| { tail -n 40 target/llvm-build.log >&2; exit 1; }
	echo "self-host-toolchain: the compiler built in $(($(date +%s) - t1)) s: $SRC/target/llvm-$arch/bin/llvm"
fi
[ "$upto" != llvm ] || exit 0

echo "self-host-toolchain: building the Rust compiler for $arch"
t1=$(date +%s)
sh packages/rustc/build.sh > target/rustc-build.log 2>&1 \
	|| { tail -n 40 target/rustc-build.log >&2; exit 1; }
echo "self-host-toolchain: the Rust compiler built in $(($(date +%s) - t1)) s: $SRC/target/rustc-$arch/bin/rustc"
