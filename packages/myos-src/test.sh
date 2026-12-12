# myos-src, installed on the scratch disk with the compiler it needs
# (`disk`, the runner's disk_apps): myos builds what it is made of, with
# its own rustc and no network.
# A module in the `disk` boot, on every arch; the system itself, its
# sources and the C++ runtimes in a boot of their own (`self-host`), which
# CI runs once a month (docs/testing.md, "In CI"): a quarter of an hour.
SELF_SRC=$DISK_APPS/myos-src/src/myos
# The kernel's bare-metal target on this arch (scripts/self-host.sh).
self_target() {
	case $(uname -m) in
	x86_64) echo x86_64-unknown-none ;;
	aarch64) echo aarch64-unknown-none-softfloat ;;
	riscv64) echo riscv64imac-unknown-none-elf ;;
	esac
}
# A kernel module, built on myos for the kernel's target from the source
# package: core and alloc for a bare-metal target (the rustc app's), the
# crates from vendor/, lld's link of a position-independent module. On
# every arch; the whole kernel is self_kernel's.
self_module() {
	disk_apps myos-src || return 1
	st_target=$(self_target)
	# kernel/build.rs's flags for the module (`nested_elf`).
	st_flags="-C panic=abort"
	[ "$st_target" = x86_64-unknown-none ] \
		|| st_flags="$st_flags -C relocation-model=pic -C link-arg=-pie -C link-arg=-z -C link-arg=notext"
	st_linker=CARGO_TARGET_$(echo "$st_target" | tr 'a-z-' 'A-Z_')_LINKER
	t0=$(date +%s)
	(cd $SELF_SRC && env "$st_linker=ld.lld" RUSTFLAGS="$st_flags" RUSTC_BOOTSTRAP=1 CARGO_HOME=/tmp/disk/cargo-home \
		run-myos -r $DISK_APPS rustc:cargo build --offline --manifest-path modules/hello/Cargo.toml \
		--target "$st_target" --target-dir /tmp/disk/self-module) >&3 2>&1 || return 1
	echo "self_module: built in $(($(date +%s) - t0)) s" >&3
	st_elf=/tmp/disk/self-module/$st_target/debug/hello
	# An ELF, and one the kernel loads in place of the image's.
	[ "$(dd if=$st_elf bs=1 skip=1 count=3 2> /dev/null)" = ELF ] || { echo "no ELF at $st_elf"; return 1; }
	if grep -q "^hello$" /proc/modules; then
		rmmod hello || return 1
	fi
	insmod $st_elf && grep -q "^hello$" /proc/modules
}
t -t net,heavy,disk,exec,self self_module self_module
# The sources the package carries beside the tree, made on myos instead:
# the tree alone, as a plain checkout is (no target/, no vendor/, the
# tree's own cargo settings), gets every upstream fetched at its pin and
# patched by scripts/self-host-sources.sh, over the network, with the
# patch app. Each file the package has of them is then there, the same.
# But for what a build machine makes with a tool myos has not (sbase's bc,
# of yacc), ripgrep's cargo settings, which name the tree they are in, and
# the backups GNU's patch leaves of a file it patched with an offset. On
# x86_64, as self_kernel: minutes of Python and cargo there, many more
# under emulation.
self_sources() {
	disk_apps myos-src patch || return 1
	ss=/tmp/disk/plain
	rm -rf $ss && mkdir -p $ss || return 1
	for ss_f in $(ls -A $SELF_SRC); do
		case $ss_f in
		target | vendor) ;;
		*) cp -a "$SELF_SRC/$ss_f" $ss/ || return 1 ;;
		esac
	done
	sed '/^# packages\/myos-src\/build.sh:/,$d' $SELF_SRC/.cargo/config.toml > $ss/.cargo/config.toml || return 1
	t0=$(date +%s)
	(cd $ss && MYOS_SELF_HOST=1 RUSTC_BOOTSTRAP=1 CARGO_HOME=$ss/target/cargo-home \
		CARGO_HTTP_CAINFO=/lib/cacert.pem SSL_CERT_FILE=/lib/cacert.pem \
		run-myos -r $DISK_APPS rustc,awk,python,patch:/bin/sh scripts/self-host-sources.sh) >&3 2>&1 || return 1
	echo "self_sources: fetched in $(($(date +%s) - t0)) s" >&3
	run-myos -r $DISK_APPS python:python3 - $SELF_SRC/target $ss/target << 'PY' || return 1
import filecmp, os, sys

pkg, got = sys.argv[1:]
skip = {"ripgrep-src/.cargo/config.toml", "sbase-myos-build/bc.c", "sbase-myos-build/bc.h"}
dirs = """acpi-myos smoltcp-myos newlib-src mlibc-src mlibc-compiler-rt libressl-src
oksh-myos-build sbase-myos-build ubase-myos-build dropbear-myos-build curl-src zlib-src
limine-src ripgrep-src patched-crates pcre2-src rust-std-patch""".split()
same = bad = 0
for d in dirs:
    for root, _, files in os.walk(os.path.join(pkg, d)):
        for f in files:
            a = os.path.join(root, f)
            rel = os.path.relpath(a, pkg)
            if rel in skip or rel.endswith(".orig"):
                continue
            b = os.path.join(got, rel)
            if os.path.isfile(b) and filecmp.cmp(a, b, shallow=False):
                same += 1
                continue
            bad += 1
            if bad <= 20:
                print("differs:" if os.path.isfile(b) else "missing:", rel)
print(same, "files the same,", bad, "not")
sys.exit(bad != 0 or same < 15000)
PY
	rm -rf $ss
}
if [ "$(uname -m)" = x86_64 ]; then
	t -t net,heavy,self-host,exec,self -w 1200 self_sources self_sources
fi
# The kernel itself, with every module and no_std program (http among
# them, over the LibreSSL and the newlib the script builds first), the C
# programs and ports against that newlib, the std programs over a std
# built from source, and the initramfs with them in it
# (scripts/self-host.sh), on x86_64, where the
# test machine runs on the host's CPU: under emulation the build is hours.
self_kernel() {
	disk_apps myos-src || return 1
	t0=$(date +%s)
	sh $SELF_SRC/scripts/self-host.sh -r $DISK_APPS >&3 2>&1 || return 1
	echo "self_kernel: built in $(($(date +%s) - t0)) s" >&3
	sk_elf=$SELF_SRC/target/x86_64-unknown-none/debug/kernel
	[ "$(dd if=$sk_elf bs=1 skip=1 count=3 2> /dev/null)" = ELF ] || { echo "no ELF at $sk_elf"; return 1; }
	# Every module and program the build makes, where the image takes them.
	for sk_f in console-x86_64-unknown-none xhci-x86_64-unknown-none init-x86_64-unknown-none netd-x86_64-unknown-none \
		http-x86_64-unknown-none libressl-x86_64/lib/libtls.a \
		newlib-build-x86_64/x86_64-unknown-myos/newlib/libc.a \
		sec-x86_64-unknown-none battery-x86_64-unknown-none \
		oksh-x86_64-unknown-none sbase-x86_64-unknown-none ubase-login-x86_64-unknown-none \
		dropbear-x86_64-unknown-none curl-x86_64-unknown-none limine-x86_64-unknown-none \
		get-myos-x86_64-unknown-none \
		myos-sysroot/lib/rustlib/x86_64-unknown-myos/lib std-thread-x86_64-unknown-myos \
		pcre2-x86_64/lib/libpcre2-8.a rg-x86_64-unknown-myos \
		mlibc-x86_64/lib/libc.a mlibc-x86_64/shared/ld.so; do
		[ -s $SELF_SRC/target/$sk_f ] || { echo "no target/$sk_f"; return 1; }
	done
	sk_fs=$SELF_SRC/target/initramfs-x86_64.cpio.zst
	[ -s $sk_fs ] || { echo "no $sk_fs"; return 1; }
	# In place of the booted slot's kernel and initramfs, with their
	# sha256 beside them, and those of files the initramfs now has
	# from this build: the launcher boots the disk again, and what runs in
	# that boot must be these (run.sh selfbuilt). init is the first
	# program of that boot, console its first module; http is the one
	# with C in it, which that boot fetches a page with; thread is a std
	# program, which that boot runs; sec is a C program, which runs
	# /etc/rc in that boot; sh, sbase and login are ports, which the
	# test's login to that boot and its checks run.
	sk_slot=$(sed -n 's/.*slot=\([ab]\).*/\1/p' /proc/cmdline)
	[ -n "$sk_slot" ] || { echo "no slot in $(cat /proc/cmdline)"; return 1; }
	cp $sk_elf /boot/boot/$sk_slot/kernel || return 1
	cp $sk_fs /boot/boot/$sk_slot/initramfs || return 1
	{
		echo "$(sha256sum $sk_elf | cut -d' ' -f1) /proc/boot/kernel"
		echo "$(sha256sum $sk_fs | cut -d' ' -f1) /proc/boot/initramfs"
		echo "$(sha256sum $SELF_SRC/target/init-x86_64-unknown-none | cut -d' ' -f1) /bin/custom/init"
		echo "$(sha256sum $SELF_SRC/target/console-x86_64-unknown-none | cut -d' ' -f1) /lib/modules/console"
		echo "$(sha256sum $SELF_SRC/target/http-x86_64-unknown-none | cut -d' ' -f1) /bin/custom/http"
		echo "$(sha256sum $SELF_SRC/target/std-thread-x86_64-unknown-myos | cut -d' ' -f1) /bin/std/thread"
		echo "$(sha256sum $SELF_SRC/target/sec-x86_64-unknown-none | cut -d' ' -f1) /bin/etc/sec"
		echo "$(sha256sum $SELF_SRC/target/oksh-x86_64-unknown-none | cut -d' ' -f1) /bin/sh"
		echo "$(sha256sum $SELF_SRC/target/sbase-x86_64-unknown-none | cut -d' ' -f1) /bin/sbase/sha256sum"
		echo "$(sha256sum $SELF_SRC/target/ubase-login-x86_64-unknown-none | cut -d' ' -f1) /bin/ubase/login"
		echo "$(sha256sum $SELF_SRC/target/curl-x86_64-unknown-none | cut -d' ' -f1) /bin/custom/curl"
		echo "$(sha256sum $SELF_SRC/target/get-myos-x86_64-unknown-none | cut -d' ' -f1) /bin/etc/get-myos"
		echo "$(sha256sum $SELF_SRC/target/rg-x86_64-unknown-myos | cut -d' ' -f1) /bin/coreutils/rg"
		echo "$(sha256sum $SELF_SRC/target/mlibc-x86_64/shared/ld.so | cut -d' ' -f1) /lib/ld.so"
		echo "$(sha256sum $SELF_SRC/target/mlibc-x86_64/shared/libc.so | cut -d' ' -f1) /lib/libc.so"
	} > /boot/boot/self-built
	[ "$(sha256sum /boot/boot/$sk_slot/kernel | cut -d' ' -f1)" = "$(sha256sum $sk_elf | cut -d' ' -f1)" ] \
		&& [ "$(sha256sum /boot/boot/$sk_slot/initramfs | cut -d' ' -f1)" = "$(sha256sum $sk_fs | cut -d' ' -f1)" ]
}
if [ "$(uname -m)" = x86_64 ]; then
	t -t net,heavy,self-host,exec,self -w 1800 self_kernel self_kernel
fi

# After it, what the compiler is made of (scripts/self-host-toolchain.sh):
# LLVM's C++ runtimes built on myos against the mlibc self_kernel built,
# by LLVM's CMake (the cmake app, samurai), from llvm-project fetched
# there. A C++ program compiled against these headers and linked with
# this libc++.a (the driver looks in -L before its own tree) throws and
# catches.
self_libcxx() {
	disk_apps myos-src cmake patch || return 1
	t0=$(date +%s)
	sh $SELF_SRC/scripts/self-host-toolchain.sh -r $DISK_APPS libcxx >&3 2>&1 || return 1
	echo "self_libcxx: built in $(($(date +%s) - t0)) s" >&3
	sl_out=$SELF_SRC/target/libcxx-x86_64
	for sl_f in lib/libc++.a lib/libunwind.a include/c++/v1/vector include/c++/v1/__config_site; do
		[ -s $sl_out/$sl_f ] || { echo "no $sl_out/$sl_f"; return 1; }
	done
	cat > /tmp/self-libcxx.cc <<'EOT'
#include <iostream>
#include <map>
#include <stdexcept>
#include <string>
int main() {
	std::map<std::string, int> m{{"a", 1}, {"b", 2}};
	try {
		throw std::runtime_error("built on myos");
	} catch (const std::exception &e) {
		std::cout << e.what() << " " << m.size() << "\n";
	}
}
EOT
	run-myos -r $DISK_APPS llvm:clang++ -O1 -nostdinc++ -isystem $sl_out/include/c++/v1 -L$sl_out/lib \
		-Wl,-Map=/tmp/self-libcxx.map -o /tmp/self-libcxx /tmp/self-libcxx.cc || return 1
	grep -q "$sl_out/lib/libc++.a" /tmp/self-libcxx.map || { echo "not linked with $sl_out/lib/libc++.a"; return 1; }
	sl_said=$(/tmp/self-libcxx)
	rm -f /tmp/self-libcxx /tmp/self-libcxx.cc /tmp/self-libcxx.map
	echo "$sl_said"
	[ "$sl_said" = "built on myos 2" ]
}
if [ "$(uname -m)" = x86_64 ]; then
	t -t net,heavy,self-host,exec,self -w 3600 self_libcxx self_libcxx
fi

# And the compiler itself, in a boot of its own (`toolchain`: hours, on
# the runner's CPU; a run of every test alone, docs/testing.md): mlibc,
# the C++ runtimes, then LLVM, clang and lld built on myos by the llvm
# app's clang (scripts/self-host-toolchain.sh). The program it makes,
# under clang's name beside its own headers, compiles and links (it is
# lld too, which the driver takes from where it is) a C program that
# runs: a compiler of myos made by myos.
self_llvm() {
	disk_apps myos-src cmake patch || return 1
	t0=$(date +%s)
	sh $SELF_SRC/scripts/self-host-toolchain.sh -r $DISK_APPS llvm >&3 2>&1 || return 1
	echo "self_llvm: built in $(($(date +%s) - t0)) s" >&3
	sv_out=$SELF_SRC/target/llvm-x86_64
	for sv_f in bin/llvm lib/clang/22/include/stddef.h lib/mlibc/lib/libc.a lib/mlibc/lib/libc++.a; do
		[ -s $sv_out/$sv_f ] || { echo "no $sv_out/$sv_f"; return 1; }
	done
	ln -sf llvm $sv_out/bin/clang && ln -sf llvm $sv_out/bin/ld.lld || return 1
	cat > /tmp/self-llvm.c <<'EOT'
#include <stddef.h>
#include <stdio.h>
int main(void) {
	printf("%s on myos\n", __VERSION__);
	return 0;
}
EOT
	# In the app's view for its /lib/mlibc, the target's development tree;
	# clang's own headers are two directories above the program in the
	# app (/bin/custom, /lib/clang), one here. The driver names the
	# linker by the path the disk has it at (the package's directory,
	# which $DISK_APPS/myos-src is a link to).
	run-myos -r $DISK_APPS llvm:/bin/sh -c "$sv_out/bin/clang -v -O2 -resource-dir $sv_out/lib/clang/22 -o /tmp/self-llvm /tmp/self-llvm.c" \
		> /tmp/self-llvm.log 2>&1 || { cat /tmp/self-llvm.log; return 1; }
	grep -q "/target/llvm-x86_64/bin/ld.lld\" -pie" /tmp/self-llvm.log \
		|| { cat /tmp/self-llvm.log; echo "not linked by $sv_out/bin/ld.lld"; return 1; }
	sv_said=$(/tmp/self-llvm)
	rm -f /tmp/self-llvm /tmp/self-llvm.c /tmp/self-llvm.log
	echo "$sv_said"
	case $sv_said in
	*"Clang 22."*" on myos") ;;
	*) return 1 ;;
	esac
}
if [ "$(uname -m)" = x86_64 ]; then
	t -t net,heavy,toolchain,exec,self -w 19200 self_llvm self_llvm
fi

# The Rust compiler, in another boot of its own (`toolchain-rust`): mlibc
# and the C++ runtimes again, then the compiler and its standard
# libraries from the pinned nightly's source, built by the rustc app
# (that nightly) against the llvm-dev app's LLVM libraries
# (packages/rustc/build.sh on myos; no cargo, issue #829). The compiler
# it makes, from its own tree (its std beside it, its linker the llvm
# app's lld), compiles a program that runs: rustc made by myos.
self_rustc() {
	disk_apps myos-src cmake patch rustc llvm-dev || return 1
	t0=$(date +%s)
	sh $SELF_SRC/scripts/self-host-toolchain.sh -r $DISK_APPS rustc >&3 2>&1 || return 1
	echo "self_rustc: built in $(($(date +%s) - t0)) s" >&3
	sr_out=$SELF_SRC/target/rustc-$(uname -m)
	sr_lib=$sr_out/lib/rustlib/$(uname -m)-unknown-myos-mlibc
	for sr_f in bin/rustc "${sr_lib#"$sr_out"/}/bin/rust-lld"; do
		[ -s $sr_out/$sr_f ] || { echo "no $sr_out/$sr_f"; return 1; }
	done
	ls $sr_lib/lib/libstd-*.rlib > /dev/null || return 1
	ls $sr_out/lib/rustlib/$(self_target)/lib/libcore-*.rlib > /dev/null || return 1
	cat > /tmp/self-rustc.rs <<'EOT'
use std::collections::BTreeMap;
fn main() {
    let words = ["rustc", "built", "on", "myos"];
    let lens: BTreeMap<&str, usize> = words.iter().map(|w| (*w, w.len())).collect();
    let total = std::thread::spawn(move || lens.values().sum::<usize>()).join().unwrap();
    println!("{} {}", words.join(" "), total);
}
EOT
	# In the llvm app's view: the linker and mlibc (files/rust-lld).
	run-myos -r $DISK_APPS llvm:/bin/sh -c "$sr_out/bin/rustc --print sysroot && $sr_out/bin/rustc -O -o /tmp/self-rustc /tmp/self-rustc.rs" \
		> /tmp/self-rustc.log 2>&1 || { cat /tmp/self-rustc.log; return 1; }
	grep -q "/target/rustc-$(uname -m)\$" /tmp/self-rustc.log \
		|| { cat /tmp/self-rustc.log; echo "not the compiler of $sr_out"; return 1; }
	sr_said=$(/tmp/self-rustc)
	rm -f /tmp/self-rustc /tmp/self-rustc.rs /tmp/self-rustc.log
	echo "$sr_said"
	[ "$sr_said" = "rustc built on myos 16" ]
}
if [ "$(uname -m)" = x86_64 ]; then
	t -t net,heavy,toolchain-rust,exec,self -w 5400 self_rustc self_rustc
fi
