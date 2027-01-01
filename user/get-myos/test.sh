# get-myos: the image's release file, and in the full mode (the host serves
# this build's packages) the index's header against it, the listing with
# the installed marks, the versions of an app (an upgrade beside the old
# version, either one run, a rollback, pruning by --gc) and the set of apps
# (exact dependency versions, apps.list, -d, generations, --sync). The
# dependency install itself is the `packages` test of run.sh, on the fresh
# system. Then the boot disk (docs/install.md): --upgrade writes the
# mirror's kernel and initramfs into slot b of the running boot disk and
# makes it the default (the launcher boots the disk again to check it comes
# up from b), and --install lays a boot disk out on the scratch disk, from
# the mirror and, in every mode, with --local from the running system.
release_file() {
	cat /lib/myos-release
	grep -q '^release=[0-9]* commit=[0-9a-f]* mlibc=[0-9][0-9]* modules=[0-9][0-9]* netfs=[0-9][0-9]* abi=[0-9][0-9]*$' /lib/myos-release
}
t -t smoke release release_file

# Exercise both defaults without the network. A URL in place of a boot
# file list makes --upgrade and --install stop before touching a disk.
get_myos_mirrors() (
	R=/tmp/get-myos-mirrors
	db=$R/.get-myos
	apps=https://github.com/my2791/myos-packages/releases/latest/download
	os=https://github.com/my2791/myos/releases/download/rolling
	rm -rf "$R"
	mkdir "$R" || exit 1
	cat > "$R/curl" <<-'EOF'
	#!/bin/sh
	while [ "$#" -gt 0 ] && [ "$1" != -o ]; do shift; done
	case $3 in
	*-index.txt) echo '# myos release=42 abi=1' > "$2" ;;
	*-packages.txt) : > "$2" ;;
	*-boot.txt) echo "$3" > "$2" ;;
	*) exit 22 ;;
	esac
	EOF
	chmod +x "$R/curl" || exit 1
	export PATH="$R:$PATH" MYOS_APPS="$R"
	unset MYOS_MIRROR
	get-myos -l || exit 1
	[ "$(cat "$db/mirror")" = "$apps" ] || exit 1

	# A cached OS index must be replaced even without -u, also one from
	# the OS mirror's address before the repository moved.
	for saved in "$os" https://github.com/davide-matasci/myos/releases/download/rolling; do
		echo "$saved" > "$db/mirror"
		echo '# myos release=1 abi=1' > "$db/index"
		get-myos -l > "$R/log" || exit 1
		grep -q '^mirror: release 42 ' "$R/log" || exit 1
		[ "$(cat "$db/mirror")" = "$apps" ] || exit 1
	done

	MYOS_MIRROR=custom get-myos -m pinned -l || exit 1
	get-myos -u -l || exit 1
	[ "$(cat "$db/mirror")" = pinned ] || exit 1
	if get-myos --upgrade; then exit 1; fi
	case $(cat "$db/boot") in "$os"/*-boot.txt) ;; *) exit 1 ;; esac
	if MYOS_MIRROR=custom get-myos --install missing; then exit 1; fi
	case $(cat "$db/boot") in custom/*-boot.txt) ;; *) exit 1 ;; esac
	[ "$(cat "$db/mirror")" = pinned ] || exit 1
	rm -rf "$R"
)
t -t smoke get_myos_mirrors get_myos_mirrors

# A mixed mirror can serve one application even when another requires
# newer syscalls. Check dependencies too, including already cached apps.
get_myos_abi() {
	R=/tmp/get-myos-abi
	rm -rf "$R"
	mkdir -p "$R/.get-myos/pkgs" "$R/good-abcdef12" || return 1
	ln -s good-abcdef12 "$R/good" || return 1
	echo abcdef12 > "$R/.get-myos/pkgs/good"
	abi=$(sed 's/.*abi=//' /lib/myos-release)
	mlibc=$(sed 's/.*mlibc=\([0-9]*\).*/\1/' /lib/myos-release)
	netfs=$(sed 's/.*netfs=\([0-9]*\).*/\1/' /lib/myos-release)
	modules=$(sed 's/.*modules=\([0-9]*\).*/\1/' /lib/myos-release)
	cat > "$R/.get-myos/index" <<EOF
# myos release=1 commit=12345678 abi=999999 per_package=1
good abcdef12 1 0 good.tar.gz - abi=$abi mlibc=$mlibc modules=$modules netfs=$netfs
stale abcdef12 1 0 stale.tar.gz - abi=1 netfs=1
newer abcdef12 1 0 newer.tar.gz - abi=1 netfs=999999
wrapper abcdef12 1 0 wrapper.tar.gz stale@abcdef12 abi=1
unknown abcdef12 1 0 unknown.tar.gz - abi=1 unknown=1
duplicate abcdef12 1 0 duplicate.tar.gz - abi=1 netfs=$netfs netfs=$netfs
future abcdef12 1 0 future.tar.gz - abi=999999
loader abcdef12 1 0 loader.tar.gz - abi=1 mlibc=999999
module abcdef12 1 0 module.tar.gz - abi=1 modules=999999
parent abcdef12 1 0 parent.tar.gz loader@abcdef12 abi=1
invalid abcdef12 1 0 invalid.tar.gz - abi=bad
EOF
	echo "requires abi=$abi mlibc=$mlibc modules=$modules netfs=$netfs" > "$R/good/app"
	get-myos -r "$R" good || return 1
	for name in future loader module parent invalid stale newer wrapper unknown duplicate; do
		if get-myos -r "$R" "$name" > "$R/log" 2>&1; then return 1; fi
		grep -q -e 'requires' -e 'invalid package requirement' "$R/log" || return 1
	done
	# -u upgrades good before parent fails. Serve a new index locally
	# and check that the upgrade has a generation we can roll back.
	mkdir "$R/good-abcdef34" || return 1
	cp "$R/good/app" "$R/good-abcdef34/app" || return 1
	sed 's/^good abcdef12 /good abcdef34 /' "$R/.get-myos/index" > "$R/upgrade"
	cat > "$R/curl" <<-EOF
	#!/bin/sh
	while [ "\$#" -gt 0 ] && [ "\$1" != -o ]; do shift; done
	case \$3 in
	*-index.txt) cp "$R/upgrade" "\$2" ;;
	*-packages.txt) echo good > "\$2" ;;
	*) exit 22 ;;
	esac
	EOF
	chmod +x "$R/curl" || return 1
	# self-host.sh switches mirrors without upgrading unrelated apps.
	echo rolling > "$R/.get-myos/mirror"
	PATH="$R:$PATH" MYOS_MIRROR=local get-myos -r "$R" -u -l > "$R/log" || return 1
	grep -q '^good abcdef34 ' "$R/log" || return 1
	[ "$(cat "$R/.get-myos/mirror")" = local ] || return 1
	[ "$(cat "$R/.get-myos/pkgs/good")" = abcdef12 ] || return 1
	if PATH="$R:$PATH" get-myos -r "$R" -m local -u parent > "$R/log" 2>&1; then return 1; fi
	grep -q 'loader requires mlibc' "$R/log" || return 1
	get-myos -r "$R" --generations | grep -q '^2 \* good@abcdef34$' || return 1
	get-myos -r "$R" --rollback || return 1
	[ "$(cat "$R/.get-myos/pkgs/good")" = abcdef12 ] || return 1
	grep -v '^#' "$R/.get-myos/index" > "$R/rows"
	echo '# myos release=1 commit=12345678 abi=999999' > "$R/.get-myos/index"
	cat "$R/rows" >> "$R/.get-myos/index"
	if get-myos -r "$R" good > "$R/log" 2>&1; then return 1; fi
	grep -q 'newer myos' "$R/log" || return 1
	rm -rf "$R"
}
t -t smoke get_myos_abi get_myos_abi

# With no mirror, the pinned version, not the current one, must be
# checked before starting a command or binding an app globally.
app_abi() (
	R=/tmp/get-myos-launch
	rm -rf "$R"
	mkdir -p "$R/top-abcdef01" "$R/libtest-abcdef02" "$R/libtest-abcdef03" || exit 1
	ln -s top-abcdef01 "$R/top" && ln -s libtest-abcdef03 "$R/libtest" || exit 1
	netfs=$(sed 's/.*netfs=\([0-9]*\).*/\1/' /lib/myos-release)
	echo 'needs libtest@abcdef02' > "$R/top/app"
	echo 'requires abi=1' >> "$R/top/app"
	echo 'requires abi=1 netfs=1' > "$R/libtest-abcdef02/app"
	echo "requires abi=1 netfs=$netfs" > "$R/libtest/app"
	run-myos -r "$R" libtest:/bin/sh -c 'exit 0' || exit 1
	if run-myos -r "$R" top:/bin/sh -c 'exit 0' > "$R/log" 2>&1; then exit 1; fi
	grep -q 'libtest-abcdef02 requires netfs' "$R/log" || exit 1
	mkdir -p "$R/.get-myos/pkgs" || exit 1
	echo abcdef01 > "$R/.get-myos/pkgs/top"
	if get-myos -r "$R" --global top > "$R/log" 2>&1; then exit 1; fi
	grep -q 'libtest-abcdef02 requires netfs' "$R/log" || exit 1
	echo 'needs' > "$R/libtest-abcdef02/app"
	if run-myos -r "$R" top:/bin/sh -c 'exit 0' > "$R/log" 2>&1; then exit 1; fi
	grep -q 'missing ABI metadata' "$R/log" || exit 1
	cp "$R/libtest/app" "$R/libtest-abcdef02/app" || exit 1
	run-myos -r "$R" top:/bin/sh -c 'exit 0' || exit 1
	rm -rf "$R"
)
t -t smoke app_abi app_abi

get_myos_list() {
	get-myos -m $MIRROR -l > /tmp/get-myos-list || return 1
	cat /tmp/get-myos-list
	abi=$(sed 's/.*abi=//' /lib/myos-release)
	grep -q "^mirror: release [0-9]* abi $abi\$" /tmp/get-myos-list || return 1
	grep -q "^system: release [0-9]* abi $abi\$" /tmp/get-myos-list || return 1
	# Each package is marked as the root records it (installed or upgrade,
	# else `-`): the packages test installed those the selected tests
	# name, suite among them with its dependencies.
	while read -r lname lversion ldeps lstate rest; do
		case $lname in mirror: | system:) continue ;; esac
		if [ -e $MYOS_APPS/.get-myos/pkgs/$lname ]; then
			[ "$lstate" = installed ] || [ "$lstate" = upgrade ] || { echo "$lname: $lstate, recorded"; return 1; }
		else
			[ "$lstate" = - ] || { echo "$lname: $lstate, not recorded"; return 1; }
		fi
	done < /tmp/get-myos-list
	grep -q '^suite [0-9a-f]* view-client@[0-9a-f]*,view-lib@[0-9a-f]* installed [0-9a-f]*\*$' /tmp/get-myos-list
}

# demo's state: where ROOT/demo points, its record, the -l line's tail.
demo_is() {
	demo_link=$(readlink $MYOS_APPS/demo) demo_rec=$(cat $MYOS_APPS/.get-myos/pkgs/demo)
	demo_list=$(get-myos -m $MIRROR -l | sed -n 's/^demo [0-9a-f]* - //p')
	echo "demo -> $demo_link, recorded $demo_rec, listed $demo_list"
	[ "$demo_link" = demo-$1 ] && [ "$demo_rec" = $1 ] && [ "$demo_list" = "$2" ]
}
# What demo's view (run-myos $1) has in /lib/demo-marker: the old version's.
demo_marker() {
	run-myos $1:/bin/sh -c 'cat /lib/demo-marker 2> /dev/null || echo none'
}
# Versions (docs/packages.md): demo made to look installed at an older
# version (its directory renamed, a marker added, the pointer and the
# record at it); -u unpacks the index's beside it and flips the pointer,
# keeping the old one; run-myos runs either; --rollback points back; -u
# then flips forward without a download; and versions stay until --gc,
# which keeps those of the current generation only.
get_myos_versions() {
	r=$MYOS_APPS old=000000000000
	want=$(get-myos -m $MIRROR -l | sed -n 's/^demo \([0-9a-f]*\) .*/\1/p')
	demo_is $want "installed $want*" || return 1
	mv $r/demo-$want $r/demo-$old && mkdir -p $r/demo-$old/lib && echo old > $r/demo-$old/lib/demo-marker || return 1
	rm $r/demo && ln -s demo-$old $r/demo && echo $old > $r/.get-myos/pkgs/demo || return 1
	demo_is $old "upgrade $old*" || return 1
	get-myos -m $MIRROR -u > /tmp/versions.out 2>&1 || { cat /tmp/versions.out; return 1; }
	grep -q "^get-myos: demo $want\$" /tmp/versions.out || { cat /tmp/versions.out; return 1; }
	demo_is $want "installed $want*,$old" && [ -x $r/demo/bin/custom/demo ] || return 1
	[ "$(demo_marker demo)" = none ] && [ "$(demo_marker demo@000)" = old ] || return 1
	get-myos --rollback demo || return 1
	demo_is $old "upgrade $old*,$want" && [ "$(demo_marker demo)" = old ] || return 1
	[ "$(demo_marker demo@${want%??????})" = none ] || return 1
	get-myos -m $MIRROR -u > /tmp/versions.out 2>&1 || { cat /tmp/versions.out; return 1; }
	grep -q "^get-myos: demo: back to $want\$" /tmp/versions.out || { cat /tmp/versions.out; return 1; }
	demo_is $want "installed $want*,$old" || return 1
	get-myos --gc > /tmp/versions.out 2>&1 || { cat /tmp/versions.out; return 1; }
	demo_is $want "installed $want*" && [ ! -e $r/demo-$old ]
}
# The set of apps, in a root of its own (the packages' tests use
# $MYOS_APPS after this one): view-client brings view-lib at the version its
# index line and manifest name; the generations follow every change;
# -d refuses a needed app; --rollback and --switch bring a removed app
# back, apps.list with it; --sync to a list without view-client takes it and
# view-lib out; --gc keeps the current generation only; a call without -m
# uses the mirror the index came from.
apps_set() {
	R=/tmp/apps-set
	G="get-myos -r $R"
	rm -rf $R
	$G -m $MIRROR demo appcheck > /tmp/set.out 2>&1 || { cat /tmp/set.out; return 1; }
	[ "$(cat $R/apps.list)" = "$(printf 'demo\nappcheck')" ] || { cat $R/apps.list; return 1; }
	[ "$(cat $R/.get-myos/mirror)" = $MIRROR ] || return 1
	$G view-client > /tmp/set.out 2>&1 || { cat /tmp/set.out; return 1; }
	libs=$(readlink $R/view-lib)
	grep "^view-client " $R/.get-myos/index | grep -q " view-lib@${libs#view-lib-}\$" || return 1
	grep -q "^needs view-lib@${libs#view-lib-}\$" $R/view-client/app || { cat $R/view-client/app; return 1; }
	! grep -q view-lib $R/apps.list || return 1
	$G --generations > /tmp/set.out
	cat /tmp/set.out
	[ "$(wc -l < /tmp/set.out)" -eq 2 ] && grep -q "^2 \* appcheck@.* demo@.* view-client@.* (view-lib@" /tmp/set.out || return 1
	$G -d view-lib > /tmp/set.out 2>&1 && return 1
	grep -q "needed by view-client" /tmp/set.out || { cat /tmp/set.out; return 1; }
	demo=$(readlink $R/demo)
	$G -d demo > /dev/null 2>&1 && [ ! -e $R/demo ] && [ -d $R/$demo ] || return 1
	! grep -q demo $R/apps.list && [ "$(cat $R/.get-myos/generations/current)" = 3 ] || return 1
	$G --rollback > /dev/null 2>&1 && [ "$(readlink $R/demo)" = $demo ] && grep -q '^demo$' $R/apps.list || return 1
	[ "$(cat $R/.get-myos/generations/current)" = 2 ] || return 1
	$G --switch 3 > /dev/null 2>&1 && [ ! -e $R/demo ] || return 1
	echo appcheck > /tmp/set.list
	$G --sync /tmp/set.list > /tmp/set.out 2>&1 || { cat /tmp/set.out; return 1; }
	grep -q "^get-myos: fetching $MIRROR/" /tmp/set.out || { cat /tmp/set.out; return 1; }
	[ ! -e $R/view-client ] && [ ! -e $R/view-lib ] && [ "$(cat $R/apps.list)" = appcheck ] || return 1
	[ "$(cat $R/.get-myos/generations/current)" = 4 ] || return 1
	$G --gc > /dev/null 2>&1 && [ "$(ls $R/.get-myos/generations)" = "$(printf '4\ncurrent')" ] || return 1
	[ "$(ls $R | grep -c -- '-[0-9a-f]*$')" -eq 1 ] && [ -d $R/$(readlink $R/appcheck) ] || { ls $R; return 1; }
	$G --switch 2 > /tmp/set.out 2>&1 && return 1
	rm -rf $R
}

# The running boot disk's ESP, which `mount -a` mounted at /boot: its
# partition in $boot_part.
boot_esp() {
	boot_part=$(grep '^/dev/[^ ]* /boot fat ' /proc/mounts | cut -d' ' -f1)
	boot_part=${boot_part#/dev/}
	[ -n "$boot_part" ] && [ "$(cat /boot/boot/a/version)" = "$(cat /lib/myos-release)" ]
}

# Limine on the running boot disk made stale, so that --upgrade has to
# bring it to the release's (issue #372): the EFI binary changed, and on x86
# limine-bios.sys too and the BIOS stage erased (the bios job's second boot
# then needs the one --upgrade writes again).
stale_limine() {
	boot_esp || return 1
	for f in /boot/EFI/BOOT/*; do
		echo stale >> $f
	done
	bios=/boot/boot/limine/limine-bios.sys
	[ -f $bios ] && echo stale >> $bios
	if [ -f /lib/myos-boot/boot-limine-limine-bios.sys ]; then
		dd if=/dev/zero of=/dev/${boot_part%/*}/p1 bs=4096 count=256 2> /dev/null || return 1
	fi
}

# --upgrade -f (the mirror is this build: not newer) of a disk whose Limine
# is stale: slot b gets the mirror's files, which the disk holds (their
# SHA-256 against the list), and its version; Limine's files are replaced
# by the release's (on x86 with the BIOS stage); limine.conf boots b by
# default, a as the fallback, the global lines the release's, and both
# load the tests module. A second run without -f has nothing to do.
boot_upgrade() {
	grep -q 'slot=a' /proc/cmdline || { cat /proc/cmdline; return 1; }
	stale_limine || return 1
	get-myos -m $MIRROR --upgrade -f > /tmp/upgrade.out 2>&1 || { cat /tmp/upgrade.out; return 1; }
	cat /tmp/upgrade.out
	r=0
	grep -q '^get-myos: Limine: replaced EFI/BOOT/' /tmp/upgrade.out || r=1
	if [ -f /lib/myos-boot/boot-limine-limine-bios.sys ]; then
		grep -q '^get-myos: Limine: replaced boot/limine/limine-bios.sys$' /tmp/upgrade.out \
			&& grep -q '^get-myos: Limine: rewrote the BIOS stage' /tmp/upgrade.out || r=1
	fi
	boot_esp || return 1
	# (Not `name`: run.sh's t reports the test under that variable.)
	while read -r what a b c d; do
		case $what in
		kernel | initramfs) f=boot/b/$what sum=$b ;;
		esp) f=$a sum=$c ;;
		*) continue ;;
		esac
		[ "$f" = boot/limine/limine.conf ] && continue
		got=$(sha256sum /boot/$f | cut -d' ' -f1)
		[ "$got" = "$sum" ] || { echo "$f: $got, list: $sum"; r=1; }
	done < $(get-myos --root)/.get-myos/boot
	head -1 $(get-myos --root)/.get-myos/boot | sed 's/^# myos //' > /tmp/boot-version
	cmp /tmp/boot-version /boot/boot/b/version || r=1
	conf=/boot/boot/limine/limine.conf
	cat $conf
	[ "$(grep -c '^/' $conf)" -eq 2 ] || r=1
	[ "$(grep '^/' $conf | head -1)" = "/myos b" ] || r=1
	[ "$(grep 'path:' $conf | head -1)" = "    path: boot():/boot/b/kernel" ] || r=1
	grep -q '^    cmdline: slot=a$' $conf && grep -q '^timeout: 3$' $conf && grep -q '^serial: yes$' $conf || r=1
	# The tests module stays, loaded by both entries (the release's config
	# has no such line: the new Limine's was the template).
	[ "$(grep -c '^    module_path: boot():/boot/tests$' $conf)" -eq 2 ] || r=1
	[ $r = 0 ] || return 1
	get-myos -m $MIRROR --upgrade 2>&1 | grep -q 'up to date'
}

# What --install made on the scratch disk $1 from the boot list $2: the
# BIOS boot partition, the ESP and the data partition (the rest of the
# disk); the ESP has slot a and Limine's files as the list has them (the
# limine.conf booting slot a alone), slot a's version is the list's
# release, slot b is empty, its fstab names the data partition (at /data);
# the data partition is an empty ext2.
installed_disk() {
	d=$1
	grep "^$d/" /proc/partitions
	grep -q "^$d/p1 2048 1048576 21686148-6449-6e6f-744e-656564454649 .* \"BIOS Boot\"$" /proc/partitions || return 1
	grep -q "^$d/p2 4096 536870912 c12a7328-f81f-11d2-ba4b-00a0c93ec93b .* \"EFI System\"$" /proc/partitions || return 1
	grep -q "^$d/p3 1052672 [0-9]* 0fc63daf-8483-4772-8e79-3d69d8477de4 .* \"myos data\"$" /proc/partitions || return 1
	mkdir -p /tmp/new-esp /tmp/new-data && mount /dev/$d/p2 /tmp/new-esp fat || return 1
	r=0
	while read -r what a b c dd; do
		case $what in
		kernel | initramfs) f=boot/a/$what sum=$b ;;
		esp) f=$a sum=$c ;;
		*) continue ;;
		esac
		got=$(sha256sum /tmp/new-esp/$f | cut -d' ' -f1)
		[ "$got" = "$sum" ] || { echo "$f: $got, list: $sum"; r=1; }
	done < $2
	head -1 $2 | sed 's/^# myos //' > /tmp/boot-version
	cmp /tmp/boot-version /tmp/new-esp/boot/a/version || r=1
	conf=/tmp/new-esp/boot/limine/limine.conf
	cat $conf
	[ "$(grep -c '^/' $conf)" -eq 1 ] && grep -q '^    cmdline: slot=a$' $conf && grep -q '^timeout: 0$' $conf || r=1
	[ -d /tmp/new-esp/boot/b ] && [ -z "$(ls /tmp/new-esp/boot/b)" ] || { echo "slot b not empty"; r=1; }
	g=$(grep "^$d/p3 " /proc/partitions | cut -d' ' -f5)
	grep -q "^PARTUUID=$g /data ext2\$" /tmp/new-esp/fstab || { cat /tmp/new-esp/fstab; r=1; }
	umount /tmp/new-esp
	mount /dev/$d/p3 /tmp/new-data ext2 && [ "$(ls /tmp/new-data)" = lost+found ] && umount /tmp/new-data \
		|| { echo "the data partition is not an empty ext2"; r=1; }
	return $r
}

# The scratch disk (4 GiB) free for --install: nothing of it mounted.
scratch_disk() {
	for m in $(grep "^/dev/nvme1n1/" /proc/mounts | cut -d' ' -f2); do umount $m; done
}

# --install on the scratch disk from the mirror, as installed_disk checks;
# the running boot disk is refused.
boot_install() {
	scratch_disk
	boot=$(grep ' "EFI System"$' /proc/partitions | cut -d/ -f1 | head -1)
	get-myos -m $MIRROR --install $boot 2>&1 | grep -q 'running boot disk' || return 1
	get-myos -m $MIRROR --install /dev/nvme1n1 || return 1
	installed_disk nvme1n1 $(get-myos --root)/.get-myos/boot
}

# --install --local on the scratch disk, no mirror: the running system's
# kernel and initramfs (/proc/boot/) in slot a, at its release, and
# Limine's files from /lib/myos-boot/, and the tests module this boot
# loaded with a config that loads it. In the full mode it runs after the
# mirror's install, last: the host boots the disk it made next (src/main.rs
# `test_boots`).
boot_install_local() {
	scratch_disk
	get-myos --install /dev/nvme1n1 --local || return 1
	list=$(get-myos --root)/.get-myos/local-boot
	cat $list
	[ "$(head -1 $list)" = "# myos $(cat /lib/myos-release)" ] || return 1
	grep -q '^kernel [0-9]* [0-9a-f]* /proc/boot/kernel$' $list \
		&& grep -q '^initramfs [0-9]* [0-9a-f]* /proc/boot/initramfs$' $list || return 1
	installed_disk nvme1n1 $list || return 1
	mount /dev/nvme1n1/p2 /tmp/new-esp fat || return 1
	cmp /proc/boot/kernel /tmp/new-esp/boot/a/kernel && cmp /proc/boot/initramfs /tmp/new-esp/boot/a/initramfs \
		&& cmp /proc/boot/tests /tmp/new-esp/boot/tests \
		&& grep -q '^    module_path: boot():/boot/tests$' /tmp/new-esp/boot/limine/limine.conf
	r=$?
	umount /tmp/new-esp
	return $r
}

# An app in the default root, the boot disk's data partition (/data/apps:
# the full list's own are in /tmp/apps, MYOS_APPS): installed there, it
# runs, and is still there at the next boot (run.sh reboot), global: on
# PATH without run-myos, bound again by /etc/rc at that boot.
apps_data() {
	[ "$(MYOS_APPS= get-myos --root)" = /data/apps ] || return 1
	MYOS_APPS= get-myos -m $MIRROR appcheck || return 1
	ls /data/apps/appcheck/bin/custom/appcheck /data/apps/appcheck/app || return 1
	MYOS_APPS= run-myos appcheck > /tmp/apps-data.out || return 1
	[ "$(cat /tmp/apps-data.out)" = persistent ] || return 1
	MYOS_APPS= get-myos --global appcheck > /tmp/apps-data.out 2>&1 || { cat /tmp/apps-data.out; return 1; }
	[ "$(/bin/custom/appcheck)" = persistent ]
}

# A root without room: the install says how much space there is instead
# of "bad archive" (a T15's 64 MiB /data and Python's 29 MiB), tries once
# (a full disk is not worth three downloads), and leaves no version
# directory or record behind. The root is on an ext2 of the scratch
# disk's 64 MiB p3, filled once appcheck is installed there.
apps_full() {
	d=/dev/nvme1n1/p3
	mkdir -p /tmp/full && mkfs.ext2 $d > /dev/null && mount $d /tmp/full ext2 || return 1
	r=1
	if get-myos -r /tmp/full/apps -m $MIRROR appcheck > /tmp/apps-full.out 2>&1; then
		dd if=/dev/zero of=/tmp/full/fill bs=65536 2> /dev/null
		if ! get-myos -r /tmp/full/apps -m $MIRROR demo > /tmp/apps-full.out 2>&1 &&
			grep -q '^get-myos: not enough space in /tmp/full/apps (0 MiB free' /tmp/apps-full.out &&
			! grep -q 'bad archive\|retrying' /tmp/apps-full.out &&
			[ ! -e /tmp/full/apps/.get-myos/pkgs/demo ] && ! ls -d /tmp/full/apps/.demo-* > /dev/null 2>&1; then
			r=0
		fi
	fi
	[ $r -eq 0 ] || cat /tmp/apps-full.out
	rm -f /tmp/full/fill
	umount /tmp/full || r=1
	return $r
}

# Global apps (`--global`), in a root of their own: demo on PATH without
# run-myos, view-client with view-lib (what it needs) bound too; an app with
# demo's files refused, naming demo; a rollback of demo binds the version it
# moved to, and back; -d view-client takes its binds and view-lib' away, and
# --unglobal demo its own.
apps_global() {
	R=/tmp/apps-global
	G="get-myos -r $R"
	rm -rf $R
	$G -m $MIRROR demo view-client > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	demo=$(readlink $R/demo)
	$G --global demo > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	grep -q "^$R/$demo/bin/custom/demo /bin/custom/demo bind " /proc/mounts && [ -x /bin/custom/demo ] || return 1
	$G --global view-client > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	[ -x /bin/custom/view-client ] && grep -q "^$R/view-lib-[0-9a-f]*/" /proc/mounts || { cat /proc/mounts; return 1; }
	cp -r $R/$demo $R/demo2-000000000001 && ln -s demo2-000000000001 $R/demo2 && echo 000000000001 > $R/.get-myos/pkgs/demo2
	$G --global demo2 > /tmp/glob.out 2>&1 && return 1
	grep -q "is provided by demo\$" /tmp/glob.out || { cat /tmp/glob.out; return 1; }
	rm -rf $R/demo2 $R/demo2-000000000001 $R/.get-myos/pkgs/demo2
	cp -r $R/$demo $R/demo-111111111111 || return 1
	$G --rollback demo > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	grep -q "^$R/demo-111111111111/bin/custom/demo /bin/custom/demo bind " /proc/mounts || { cat /proc/mounts; return 1; }
	$G --rollback demo > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	grep -q "^$R/$demo/bin/custom/demo /bin/custom/demo bind " /proc/mounts || return 1
	$G -d view-client > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	[ ! -e /bin/custom/view-client ] && ! grep -q "^$R/view-" /proc/mounts || { cat /proc/mounts; return 1; }
	$G --unglobal demo > /tmp/glob.out 2>&1 || { cat /tmp/glob.out; return 1; }
	[ ! -e /bin/custom/demo ] && ! grep -q "^$R/" /proc/mounts && [ ! -s $R/.get-myos/binds ] || return 1
	rm -rf $R
}

# An archive cannot write outside the directory it is unpacked in, which
# happens as it downloads, before its checksum can be compared: the test
# web server's packages (src/test_www.rs, `hostile`: a file through a
# symlink to /tmp/hostile-out, absolute or climbing with `..`, and a file
# whose own name climbs there) are each refused by name, leave that
# directory empty and nothing of the package in the root.
get_myos_hostile() {
	R=/tmp/apps-hostile O=/tmp/hostile-out
	rm -rf $R $O
	mkdir -p $O || return 1
	for p in link-abs link-up dotdot; do
		if get-myos -r $R -m http://10.0.2.2:8766/hostile $p > /tmp/hostile.out 2>&1; then
			echo "$p: installed"
			return 1
		fi
		grep -q '^get-myos: cannot write ' /tmp/hostile.out && [ "$(ls $O)" = "" ] \
			&& [ ! -e $R/$p ] && [ ! -e $R/.get-myos/pkgs/$p ] && ! ls -d $R/.$p-* > /dev/null 2>&1 || {
			echo "$p:"
			cat /tmp/hostile.out
			ls -lR $O $R
			return 1
		}
	done
	rm -rf $R $O /tmp/hostile.out
}

t -t net get_myos_hostile get_myos_hostile
t -t net,pkg,suite get_myos_list get_myos_list
t -t net,pkg apps_data apps_data
t -t net,pkg apps_full apps_full
t -t net,pkg,demo get_myos_versions get_myos_versions
t -t net,pkg apps_set apps_set
t -t net,pkg apps_global apps_global
t -t net,pkg,install boot_upgrade boot_upgrade
t_last -t net,pkg,install boot_install
t_last -t install boot_install_local
