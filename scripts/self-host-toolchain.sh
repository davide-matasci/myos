#!/bin/sh
# self-host-toolchain.sh [-r APPS]
#
# Build on myos what myos's own compiler is made of, with myos's own
# compiler: after scripts/self-host.sh (the kernel and the programs of
# the image, and with them mlibc, target/mlibc-<arch>), for the arch it
# runs on (docs/userspace.md "Building the compiler on myos").
#
# LLVM's C++ runtimes against that mlibc (toolchain/libcxx/build.sh:
# libc++, libc++abi and libunwind, by LLVM's CMake with the cmake app and
# samurai): target/libcxx-<arch>, what every C++ program of myos links,
# the compiler among them.
#
# Then the compiler (packages/llvm/build.sh: LLVM, clang and lld, one
# program, the llvm app's, with every library of LLVM beside it for the
# Rust compiler to link): target/llvm-<arch>, built by the llvm app's
# clang against the mlibc and the libc++ built before it. Hours where
# the machine runs on the host's CPU, days under emulation; a run that
# stops goes on where it stopped.
#
# The sources are fetched here (llvm-project at its pin, the directories
# the build reads: scripts/fetch-rev.sh), over the network, in a plain
# checkout and in the myos-src package's tree alike: the package does not
# carry them.
#
#     get-myos -r /mnt/apps llvm cmake python patch
#     sh /mnt/myos-master/scripts/self-host-toolchain.sh -r /mnt/apps
set -euo pipefail

apps=
if [ "${1-}" = -r ]; then
	[ $# -ge 2 ] || { echo "usage: self-host-toolchain.sh [-r APPS]" >&2; exit 2; }
	apps=$2
	shift 2
fi
SRC=$(cd "$(dirname "$0")/.." && pwd)

# The rest runs in the view of the apps (run-myos): clang and lld, cmake
# and its ninja, python (LLVM's CMake asks for it) and patch.
if [ -z "${MYOS_SELF_HOST-}" ]; then
	MYOS_SELF_HOST=1 exec run-myos ${apps:+-r "$apps"} llvm,cmake,samurai,python,patch:/bin/sh \
		"$SRC/scripts/self-host-toolchain.sh" "$@"
fi

arch=$(uname -m)
cd "$SRC"
[ -f "target/mlibc-$arch/lib/libc.a" ] \
	|| { echo "self-host-toolchain: no target/mlibc-$arch: scripts/self-host.sh builds it" >&2; exit 1; }
# The CA bundle of the fetches (scripts/git-tree.py): the system's.
export SSL_CERT_FILE="${SSL_CERT_FILE:-/lib/cacert.pem}"

# The builds say nothing while they run: how far, a minute at a time.
t0=$(date +%s)
(
	while sleep 60; do
		echo "self-host-toolchain: $(($(date +%s) - t0)) s, $(find "target/libcxx-build-$arch" -name '*.o' 2> /dev/null | grep -c .) objects of the C++ runtimes, $(find "target/llvm-build-$arch" -name '*.o' 2> /dev/null | grep -c .) of LLVM"
	done
) &
beat=$!
trap 'kill $beat 2> /dev/null' EXIT

echo "self-host-toolchain: building libc++, libc++abi and libunwind for $arch"
sh toolchain/libcxx/build.sh > target/libcxx-build.log 2>&1 \
	|| { tail -n 40 target/libcxx-build.log >&2; exit 1; }
echo "self-host-toolchain: the C++ runtimes built in $(($(date +%s) - t0)) s: $SRC/target/libcxx-$arch"

echo "self-host-toolchain: building LLVM, clang and lld for $arch"
t1=$(date +%s)
sh packages/llvm/build.sh > target/llvm-build.log 2>&1 \
	|| { tail -n 40 target/llvm-build.log >&2; exit 1; }
echo "self-host-toolchain: the compiler built in $(($(date +%s) - t1)) s: $SRC/target/llvm-$arch/bin/llvm"
