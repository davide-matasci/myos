# The kernel's own tests: what has no port directory of its own. The exec
# limits, #! scripts, the console's CR, and the Linux compatibility layer
# (docs/linux-compat.md): its module is in every image and loaded at boot
# when the image was built with the feature (`--features linux_compat`),
# with the musl test programs.

# exec limits: 40 arguments and a 711-byte environment string through oksh
# (libgloss execve) into sbase programs.
exec_limits() {
	A="a b c d e f g h"
	A="$A $A $A $A $A"
	X=$A$A$A$A$A$A$A$A$A
	set -- $(/bin/sbase/echo $A)
	Y=$(X=$X /bin/sbase/printenv X)
	echo "args=$# env=${#Y}"
	[ $# -eq 40 ] && [ ${#Y} -eq 711 ]
}
t -t exec,smoke exec_limits exec_limits

# #! scripts: exec runs the interpreter with the script's path in front of
# its arguments, and the line's one argument before that; a missing
# interpreter fails the exec. sbase env execs them itself (the shell would
# fall back to running them on its own). /usr/bin/env is a program, so a
# script can name its interpreter through it.
exec_script() {
	printf '#!/bin/sh\necho "$0 $*"\n' > /tmp/script1
	printf '#!/bin/sh -e\nfalse\necho not reached\n' > /tmp/script2
	printf '#!/nonexistent/sh\necho no\n' > /tmp/script3
	out=$(/bin/sbase/env /tmp/script1 a b)
	echo "script1: $out"
	[ "$out" = "/tmp/script1 a b" ] || return 1
	out=$(/bin/sbase/env /tmp/script2)
	echo "script2: $out"
	[ -z "$out" ] || return 1
	! /bin/sbase/env /tmp/script3 > /dev/null 2>&1 || return 1
	printf '#!/usr/bin/env sh\necho "env $1"\n' > /tmp/script4
	out=$(/bin/sbase/env /tmp/script4 a)
	echo "script4: $out"
	[ "$out" = "env a" ]
}
t -t exec,smoke exec_script exec_script

# A script run with as many arguments as exec takes has two too many once
# its interpreter and its path are in front of them. The exec is refused
# while the caller still has its image: it used to fail after the
# interpreter's was in, and return there. The caller is a program that
# calls execv itself and says that it returned (sigexec_smoke.c): a shell
# would run the script on its own, and hide what exec answered.
exec_script_args() {
	printf '#!/bin/sh\nexit 0\n' > /tmp/script5
	/bin/etc/sigexec_smoke script-args /tmp/script5
}
t -t exec exec_script_args exec_script_args

# One open file description per open, shared by a fork's and a dup's copies
# of the fd (POSIX): a child's writes advance the offset the parent writes
# at next, so a redirected group's output is complete and in order, through
# the shell's own fd too.
fd_offsets() {
	{ echo one; /bin/sbase/echo two; echo three; } > /tmp/fdo.txt
	cat /tmp/fdo.txt
	[ "$(cat /tmp/fdo.txt)" = "one
two
three" ] || return 1
	exec 4> /tmp/fdd.txt
	echo a >&4
	/bin/sbase/echo b >&4
	echo c >&4
	exec 4>&-
	cat /tmp/fdd.txt
	[ "$(cat /tmp/fdd.txt)" = "a
b
c" ]
}
t -t fs,smoke fd_offsets fd_offsets

# Paths up to PATH_MAX (docs/fs.md): 4095 bytes, counted on the whole
# absolute path. A file at 4095 bytes is made, read and stat'ed by its
# absolute path and by its name from a deep cwd; at 4096, given whole or
# joined to the cwd (the name alone is short), the calls fail with
# ENAMETOOLONG ("too long"), not ENOENT. sbase's mkdir -p and rm -r build
# the paths in PATH_MAX buffers.
path_max() {
	s=0123456789
	s=$s$s$s$s$s$s$s$s$s$s
	d=/tmp/pathmax
	while [ $((${#d} + 101)) -le 4000 ]; do d=$d/$s; done
	f=
	while [ $((${#d} + 1 + ${#f})) -lt 4095 ]; do f=${f}f; done
	rm -rf /tmp/pathmax
	mkdir -p "$d" || { echo "mkdir -p of ${#d} bytes failed"; return 1; }
	cd "$d" || { echo "cd to ${#d} bytes failed"; return 1; }
	ok=1
	{ echo hi > "$f" && [ "$(cat "$d/$f")" = hi ] && [ -f "$d/$f" ] && ls "$f" > /dev/null; } || { echo "4095 bytes failed"; ok=0; }
	for p in "${f}g" "$d/${f}g"; do
		for cmd in "echo hi > '$p'" "cat '$p'" "ls '$p'" "mkdir '$p'"; do
			out=$(eval "$cmd" 2>&1) && { echo "4096 bytes worked: ${cmd%% *}"; ok=0; }
			case $out in
			*"too long"*) ;;
			*) echo "4096 bytes, ${cmd%% *}: $out" | cut -c 1-200; ok=0 ;;
			esac
		done
	done
	cd /
	rm -r /tmp/pathmax || { echo "rm -r failed"; ok=0; }
	[ $ok = 1 ]
}
t -t fs,smoke path_max path_max

# An fd holds its file, not its name: it follows a rename (of the file or
# of a directory above it), a new file that takes the old name is not the
# one it reads or writes, and a file unlinked under it stays readable,
# under a name no listing shows, until it is closed.
fd_identity() {
	echo one > /tmp/fdi.a
	exec 4< /tmp/fdi.a 5>> /tmp/fdi.a
	mv /tmp/fdi.a /tmp/fdi.b
	echo new > /tmp/fdi.a
	echo two >&5
	got=$(cat <&4)
	exec 4<&- 5>&-
	echo "renamed: $got"
	[ "$got" = "one
two" ] && [ "$(cat /tmp/fdi.a)" = new ] || return 1
	mkdir /tmp/fdi.d
	echo three > /tmp/fdi.d/f
	exec 4< /tmp/fdi.d/f
	mv /tmp/fdi.d /tmp/fdi.e
	got=$(cat <&4)
	exec 4<&-
	echo "directory renamed: $got"
	[ "$got" = three ] || return 1
	exec 4< /tmp/fdi.b
	rm /tmp/fdi.b /tmp/fdi.a /tmp/fdi.e/f
	rmdir /tmp/fdi.e
	listed=$(ls -a /tmp | grep -c unlinked)
	got=$(cat <&4)
	exec 4<&-
	echo "unlinked: $got, listed $listed"
	[ "$got" = "one
two" ] && [ "$listed" = 0 ]
}
t -t fs,smoke fd_identity fd_identity

# rmmod: a module that provides nothing (hello) unloads and loads again;
# one with a registration (the block driver's disks) is refused and keeps
# working.
rmmod_hello() {
	grep -q "^hello$" /proc/modules && rmmod hello && ! grep -q "^hello$" /proc/modules \
		&& insmod /lib/modules/hello && grep -q "^hello$" /proc/modules
}
rmmod_busy() {
	! rmmod virtio_blk && grep -q "^virtio_blk$" /proc/modules && ls /dev/vda/data
}
# A /proc/pci rescan re-probes the drivers: the disks are the same ones
# after it, and still readable. (A sector, not the disk's tail: tail reads
# all of it, and on aarch64 and riscv64 vda is the 579 MiB boot disk.)
pci_rescan() {
	ls /dev > /tmp/dev-before.txt
	echo rescan > /proc/pci || return 1
	ls /dev > /tmp/dev-after.txt
	cmp /tmp/dev-before.txt /tmp/dev-after.txt \
		&& [ "$(dd if=/dev/vda/data bs=512 count=1 2> /dev/null | wc -c)" -eq 512 ]
}
# GPT partitions: the launcher's scratch disk (nvme1n1) carries a GPT with a
# 20 MiB FAT16 of ESP type in entry 1, entry 2 empty and 64 MiB of Linux
# data in entry 3: /dev/nvme1n1/p1 and p3, listed in /proc/partitions. A
# partition reads no further than its end; the FAT mounts from p1, an ext2
# made on p3 works and leaves p1 as it was. A rescan keeps a mounted
# partition; with the primary header wiped, the backup at the end of the
# disk gives the same partitions; mkfs.fat makes p3 a FAT32 volume. (The
# port tests reuse the whole disk.)
partitions() {
	d=/dev/nvme1n1
	[ "$(ls $d | tr '\n' ' ')" = "data info p1 p3 " ] || { ls $d; return 1; }
	[ -b $d/p1 ] && [ -b $d/p3 ] || return 1
	cat > /tmp/parts.want <<-EOF
	nvme1n1/p1 2048 20971520 c12a7328-f81f-11d2-ba4b-00a0c93ec93b 61726373-6374-4068-8000-000000000001 "EFI system"
	nvme1n1/p3 65536 67108864 0fc63daf-8483-4772-8e79-3d69d8477de4 61726373-6374-4068-8000-000000000003 "scratch"
	EOF
	grep '^nvme1n1/' /proc/partitions > /tmp/parts.got
	cmp -s /tmp/parts.want /tmp/parts.got || { cat /proc/partitions; return 1; }
	[ "$(dd if=$d/p1 bs=512 skip=40959 count=1 2> /dev/null | wc -c)" -eq 512 ] || return 1
	[ "$(dd if=$d/p1 bs=512 skip=40960 count=1 2> /dev/null | wc -c)" -eq 0 ] || return 1
	mkdir -p /tmp/esp /tmp/p3 && mount $d/p1 /tmp/esp fat || return 1
	[ "$(cat /tmp/esp/msg)" = scratch-esp ] && umount /tmp/esp || return 1
	mkfs.ext2 $d/p3 > /dev/null && mount $d/p3 /tmp/p3 ext2 || return 1
	echo kept > /tmp/p3/k && umount /tmp/p3 && mount $d/p3 /tmp/p3 ext2 || return 1
	[ "$(cat /tmp/p3/k)" = kept ] || return 1
	echo rescan > /proc/pci && [ "$(cat /tmp/p3/k)" = kept ] && umount /tmp/p3 || return 1
	mount $d/p1 /tmp/esp fat && [ "$(cat /tmp/esp/msg)" = scratch-esp ] && umount /tmp/esp || return 1
	dd if=/dev/zero of=$d/data bs=512 seek=1 count=1 conv=notrunc 2> /dev/null || return 1
	echo rescan > /proc/pci || return 1
	grep '^nvme1n1/' /proc/partitions > /tmp/parts.got
	cmp -s /tmp/parts.want /tmp/parts.got || { echo "no backup GPT"; cat /proc/partitions; return 1; }
	mount $d/p3 /tmp/p3 ext2 && [ "$(cat /tmp/p3/k)" = kept ] && umount /tmp/p3 || return 1
	# mkfs.fat: p3 becomes an empty FAT32 volume that keeps a file and a
	# directory across a remount.
	mkfs.fat $d/p3 && mount $d/p3 /tmp/p3 fat || return 1
	[ -z "$(ls /tmp/p3)" ] || { ls /tmp/p3; return 1; }
	mkdir "/tmp/p3/A dir" && cp /bin/sbase/ls "/tmp/p3/A dir/ls" && umount /tmp/p3 || return 1
	mount $d/p3 /tmp/p3 fat && cmp /bin/sbase/ls "/tmp/p3/A dir/ls" && umount /tmp/p3
}
# The boot disk's layout (docs/install.md; a virtio disk on every arch,
# vdc on x86), as `mount -a` mounted it at boot: the ESP at /boot (the
# partition /proc/boot/partuuid names) holds the kernel, the initramfs and
# the version in slot a, an empty slot b, the one limine.conf, which boots
# slot a and tells the kernel so (/proc/cmdline), and fstab, which
# names the data partition: an ext2 at /data, which holds only what the
# boot script put there (boot_rc). The build's disk has the tests module
# too (boot/tests, what this boot loaded), which the entry loads after the
# initramfs: the one line the release's config (/lib/myos-boot) lacks.
boot_disk() {
	data=$(grep '"myos data"$' /proc/partitions | cut -d' ' -f1)
	[ -n "$data" ] || { cat /proc/partitions; return 1; }
	disk=${data%/*}
	esp=$(grep "^$disk/p[0-9]* .* c12a7328-f81f-11d2-ba4b-00a0c93ec93b " /proc/partitions | cut -d' ' -f1)
	[ -n "$esp" ] || { cat /proc/partitions; return 1; }
	cat /proc/mounts /boot/fstab
	r=0
	grep -q "^$esp .* $(cat /proc/boot/partuuid) " /proc/partitions || r=1
	grep -q "^/dev/$esp /boot fat " /proc/mounts && grep -q "^/dev/$data /data ext2 " /proc/mounts || r=1
	grep -q "^PARTUUID=$(grep "^$data " /proc/partitions | cut -d' ' -f5) /data ext2$" /boot/fstab || r=1
	/bin/sbase/find /boot > /tmp/boot-esp.txt
	[ -s /boot/boot/a/kernel ] && [ -s /boot/boot/a/initramfs ] || r=1
	[ -d /boot/boot/b ] && [ -z "$(ls /boot/boot/b)" ] || r=1
	grep -q '^    path: boot():/boot/a/kernel$' /boot/boot/limine/limine.conf || r=1
	[ "$(cat /boot/boot/a/version)" = "$(cat /lib/myos-release)" ] || r=1
	grep -q 'slot=a' /proc/cmdline || r=1
	[ "$(/bin/sbase/find /boot -name limine.conf | wc -l)" -eq 1 ] || r=1
	# What this boot came from (/proc/boot/) is slot a's, and Limine's files
	# the initramfs carries for `get-myos --install --local` are the ESP's.
	cmp /proc/boot/kernel /boot/boot/a/kernel && cmp /proc/boot/initramfs /boot/boot/a/initramfs || r=1
	cmp /proc/boot/tests /boot/boot/tests || r=1
	tests_line='^    module_path: boot():/boot/tests$'
	[ "$(grep -c "$tests_line" /boot/boot/limine/limine.conf)" -eq 1 ] || r=1
	while read -r what path size sum file; do
		if [ "$path" = boot/limine/limine.conf ]; then
			grep -v "$tests_line" "/boot/$path" > /tmp/boot-conf.txt
			cmp "$file" /tmp/boot-conf.txt || r=1
		else
			cmp "$file" "/boot/$path" || r=1
		fi
	done < /lib/myos-boot/boot.txt
	[ $r = 0 ] || { cat /tmp/boot-esp.txt; return 1; }
	[ "$(ls /data | tr '\n' ' ')" = "dropbear etc home lost+found " ]
}
# The boot script (etc/rc, docs/install.md), which run.sh waited for: as
# root, it bound the data partition's /data/dropbear over /etc/dropbear,
# copied the image's rc.local to /data/etc and ran it, which loaded the
# Linux layer and started dropbear on port 2222.
boot_rc() {
	cat /proc/mounts
	grep -q '^/data/dropbear /etc/dropbear bind' /proc/mounts || return 1
	cmp /etc/rc.local /data/etc/rc.local || return 1
	grep -q "^linux$" /proc/modules || return 1
	cat /tmp/boot.done
	grep -q '^\[ OK \] boot complete (/data/etc/rc.local)$' /tmp/boot.done || return 1
	ps | grep -q ' dropbear$' || { ps; return 1; }
}
# /boot/fstab edited on the running system (docs/install.md): a line naming
# the scratch disk's p3 (FAT since `partitions`) by its unique GUID mounts it
# under /mnt, its mount point made there (/mnt is /tmp/mnt, bound over it);
# a line naming a /dev path is refused and one whose partition is not there
# skipped, without stopping the others; a second `mount -a` leaves what is
# mounted. `mount PARTUUID=...` mounts by GUID too. The fstab is restored.
fstab_mount() {
	cp /boot/fstab /tmp/fstab.orig || return 1
	g=$(grep '^nvme1n1/p3 ' /proc/partitions | cut -d' ' -f5)
	{
		echo "/dev/nvme1n1/p3 /mnt/bad fat"
		echo "PARTUUID=00000000-0000-4000-8000-00000000dead /mnt/gone fat"
		echo "PARTUUID=$g /mnt/scratch/p3 fat rw"
	} >> /boot/fstab
	mount -a > /tmp/mount-a.out 2>&1
	rc=$?
	cp /tmp/fstab.orig /boot/fstab
	cat /tmp/mount-a.out /proc/mounts
	[ $rc = 1 ] || return 1
	grep -q 'PARTUUID=<guid>' /tmp/mount-a.out && grep -q 'dead, skipped$' /tmp/mount-a.out || return 1
	grep -q "^/dev/nvme1n1/p3 /tmp/mnt/scratch/p3 fat " /proc/mounts && [ -d "/mnt/scratch/p3/A dir" ] || return 1
	mount -a || return 1
	[ "$(grep -c '^/dev/nvme1n1/p3 ' /proc/mounts)" -eq 1 ] || return 1
	umount /mnt/scratch/p3 && mkdir -p /mnt/x && mount PARTUUID=$g /mnt/x fat && [ -d "/mnt/x/A dir" ] && umount /mnt/x
}
t -t modules rmmod_hello rmmod_hello
t -t modules rmmod_busy rmmod_busy
t -t pci pci_rescan pci_rescan
# The virtio-scsi disk (modules/virtio_scsi): the launcher gives every boot
# a virtio-scsi host with one 1 MiB disk, the first `sd` disk (the USB
# stick comes later, on the USB thread). It reads and writes by sector,
# and ends where READ CAPACITY said.
scsi_disk() {
	d=/dev/sda/data
	[ -e $d ] || { echo "no $d"; ls /dev; return 1; }
	! grep -q 'sda$' /proc/usb || { echo "sda is a USB stick"; cat /proc/usb; return 1; }
	dd if=/dev/zero of=/tmp/scsi.in bs=512 count=1 2> /dev/null || return 1
	printf 'scsi-disk-%s' "$$" | dd of=/tmp/scsi.in conv=notrunc 2> /dev/null || return 1
	dd if=/tmp/scsi.in of=$d bs=512 seek=3 count=1 conv=notrunc 2> /dev/null || { echo "write failed"; return 1; }
	dd if=$d of=/tmp/scsi.out bs=512 skip=3 count=1 2> /dev/null || { echo "read failed"; return 1; }
	cmp /tmp/scsi.in /tmp/scsi.out || return 1
	[ "$(dd if=$d bs=512 skip=2047 count=1 2> /dev/null | wc -c)" -eq 512 ] || { echo "last sector"; return 1; }
	[ "$(dd if=$d bs=512 skip=2048 count=1 2> /dev/null | wc -c)" -eq 0 ] || { echo "past the end"; return 1; }
}
t -t blk scsi_disk scsi_disk
# The SD card (modules/sdmmc): the launcher gives every virt boot QEMU's
# SDHCI controller on PCI with a 4 GiB card, a high-capacity one (addressed
# by block). It reads and writes one block and several (more than one
# command's worth), past 2 GiB too, and ends where its CSD says. The Pi 3's
# card is its boot disk, on the sdhost and of standard capacity (addressed
# by byte): init mounted its ESP on /boot, which has the loader U-Boot
# started, and it ends where its CSD says (it is not written to).
sdmmc() {
	d=/dev/mmcblk0
	[ -e $d/data ] || { ls /dev; return 1; }
	if grep -q ' sdhost ' $d/info; then
		# High speed (CMD6), the controller's interrupt routed, the data
		# through the FIFO.
		grep -Eq ' speed high clock [1-9][0-9]* dma none irq on$' $d/info &&
			grep -q "^$d/p2 /boot fat " /proc/mounts && [ -s /boot/EFI/BOOT/BOOTAA64.EFI ] ||
			{ cat $d/info /proc/partitions /proc/mounts; return 1; }
		read -r _ size _ < $d/info
		n=$((size / 512))
		[ "$(dd if=$d/data bs=512 skip=$((n - 1)) count=1 2> /dev/null | wc -c)" -eq 512 ] || { echo "last block"; return 1; }
		[ "$(dd if=$d/data bs=512 skip=$n count=1 2> /dev/null | wc -c)" -eq 0 ] || { echo "past the end"; return 1; }
		return 0
	fi
	# High speed (CMD6 and the host control's bit), the blocks by ADMA2,
	# the waits on the controller's interrupt: its INTx (QEMU's sdhci-pci
	# has no MSI), on x86_64 through the I/O APIC as the firmware's _PRT
	# routes it (the acpi module's AML interpreter).
	grep -Eq '^mmcblk0 4294967296 sdhci pci [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] model "QEMU!" serial "[0-9a-f]{8}" speed high clock [1-9][0-9]* dma adma2 irq on$' $d/info ||
		{ cat $d/info; return 1; }
	seq 40000 > /tmp/sd.seq && dd if=/tmp/sd.seq of=/tmp/sd.in bs=512 count=300 2> /dev/null || return 1
	for at in 1:1 4000:300 5242880:300; do
		lba=${at%:*} n=${at#*:}
		dd if=/tmp/sd.in of=$d/data bs=512 seek=$lba count=$n conv=notrunc 2> /dev/null || { echo "write $at"; return 1; }
		dd if=$d/data of=/tmp/sd.out bs=512 skip=$lba count=$n 2> /dev/null || { echo "read $at"; return 1; }
		dd if=/tmp/sd.in of=/tmp/sd.want bs=512 count=$n 2> /dev/null && cmp /tmp/sd.want /tmp/sd.out || { echo "at $at"; return 1; }
	done
	[ "$(dd if=$d/data bs=512 skip=8388607 count=1 2> /dev/null | wc -c)" -eq 512 ] || { echo "last block"; return 1; }
	[ "$(dd if=$d/data bs=512 skip=8388608 count=1 2> /dev/null | wc -c)" -eq 0 ] || { echo "past the end"; return 1; }
}
t -t blk,sdmmc,smoke sdmmc sdmmc
# The Raspberry Pi's firmware (modules/rpi_firmware): /proc/firmware has
# what it answers through the mailbox: the revisions, the core clock (the
# sdhost's), the USB controller's power. A board without the mailbox has
# no /proc/firmware, and nothing to check.
rpi_firmware() {
	[ -e /proc/firmware ] || return 0
	cat /proc/firmware
	grep -q '^firmware 0x' /proc/firmware && grep -Eq '^clock core [1-9][0-9]* Hz$' /proc/firmware &&
		grep -Eq '^power usb (on|off)$' /proc/firmware
}
t -t smoke,rpi_firmware rpi_firmware rpi_firmware
# /dev/sdio (docs/raspberry-pi.md "SDIO"): the SDIO cards the sdmmc module
# brought up, for drivers that are programs; each says what it is. QEMU's
# boards have none (the Pi 3's Wi-Fi controller is probed and finds no
# card); a Raspberry Pi's Wi-Fi chip is one.
sdio() {
	[ -d /dev/sdio ] || { ls /dev; return 1; }
	for d in /dev/sdio/*/; do
		[ -e "$d/info" ] || continue
		cat "$d/info"
		grep -Eq '^id [0-9a-f]{4}:[0-9a-f]{4}$' "$d/info" && grep -Eq '^functions [1-7]$' "$d/info" &&
			grep -Eq '^irq (on|off|none)$' "$d/info" || return 1
	done
}
t -t smoke,sdmmc,sdio sdio sdio
# A full filesystem: the write that fills it gives what fit, the next says
# ENOSPC, natively and under the Linux layer (apk on a full /data stopped
# with "I/O error", the generic failure's errno), as does a pwrite into a
# grown file's hole (fileio_smoke.c, linux-smoke.c). An ext2 on the scratch
# disk's 64 MiB p3, before the partition test formats it (and leaves it the
# FAT volume the fstab test mounts).
enospc() {
	d=/dev/nvme1n1/p3
	mkdir -p /tmp/p3 && mkfs.ext2 $d > /dev/null && mount $d /tmp/p3 ext2 || return 1
	r=0
	/bin/etc/fileio_smoke enospc /tmp/p3 || r=1
	if grep -q "^linux$" /proc/modules && [ -x /bin/linux/linux-smoke ]; then
		linux /bin/linux/linux-smoke enospc /tmp/p3/lx || r=1
	fi
	rm -f /tmp/p3/fill /tmp/p3/lx
	umount /tmp/p3 || r=1
	return $r
}
t -t blk,fs,ext2,linux enospc enospc
t -t blk,smoke partitions partitions
t -t blk boot_disk boot_disk
# The boot archives are zstd frames (src/initramfs.rs, issue #621), which
# the kernel decoded at boot (kernel/src/fs/zstd.rs) into the tree these
# tests run from: /proc/boot/ has them as Limine loaded them.
boot_zstd() {
	magic="$(printf '\050\265\057\375')"
	for m in initramfs tests; do
		[ "$(dd if=/proc/boot/$m bs=4 count=1 2> /dev/null)" = "$magic" ] || { echo "$m: not a zstd frame"; return 1; }
	done
}
t -t blk boot_zstd boot_zstd
t -t smoke boot_rc boot_rc
# Root's home (etc/policy): /home/root, on the data partition's /home,
# which /etc/rc bound over the image's.
boot_home() {
	[ "$HOME" = /home/root ] || { echo "HOME=$HOME"; return 1; }
	grep -q '^/data/home /home bind' /proc/mounts || { cat /proc/mounts; return 1; }
	echo home > ~/.boot-home && [ "$(cat /data/home/root/.boot-home)" = home ] || return 1
	rm ~/.boot-home
}
t -t smoke,security boot_home boot_home
t -t fs,smoke fstab_mount fstab_mount

# A terminal is a directory (docs/tty.md): `data` is the terminal, `ctl` its
# state as text. /proc/self/fd/N names what an fd is open on, /proc/self/tty
# the controlling terminal's directory; a field written to ctl reads back,
# a bad line is refused.
tty_ctl() {
	tty=$(readlink /proc/self/tty) || return 1
	echo "tty: $tty"
	[ "$tty" = /dev/ttyS0 ] || return 1
	exec 5< /dev/console/data || return 1
	fd5=$(readlink /proc/self/fd/5)
	exec 5<&-
	echo "fd 5: $fd5"
	[ "$fd5" = /dev/console/data ] || return 1
	cat $tty/ctl
	old=$(grep '^cflag ' $tty/ctl)
	echo 'cflag 0x0' > $tty/ctl || return 1
	[ "$(grep '^cflag ' $tty/ctl)" = 'cflag 0x0' ] || return 1
	echo "$old" > $tty/ctl || return 1
	[ "$(grep '^cflag ' $tty/ctl)" = "$old" ] || return 1
	echo bogus > $tty/ctl 2>/dev/null && return 1
	grep -q '^winsize [0-9]* [0-9]*$' $tty/ctl
}
t -t tty,console tty_ctl tty_ctl

# The kernel's terminals (docs/tty.md): ttyS0 on the serial port (this
# session's) and tty1…tty9 on the console's text screens, init's getty on
# the ones /etc/ttys names (4), tty1's screen shown. `screen N` on the
# console's ctl shows another (0 the console's own), a tty refuses it.
# Text written to a screen not shown is kept: shown, it is drawn whole.
ttys() {
	ls /dev | tr '\n' ' '
	echo
	for t in ttyS0 tty1 tty5 tty9; do
		[ "$(ls /dev/$t | tr '\n' ' ')" = "ctl data " ] || return 1
	done
	ps
	[ "$(ps | grep -c ' getty$')" = 4 ] || return 1
	grep -q '^screen 1$' /dev/console/ctl || return 1
	echo 'screen 2' > /dev/console/ctl || return 1
	grep -q '^screen 2$' /dev/console/ctl || return 1
	echo 'screen 10' > /dev/console/ctl 2>/dev/null && return 1
	echo 'screen 0' > /dev/tty2/ctl 2>/dev/null && return 1
	[ "$(grep '^winsize' /dev/tty9/ctl)" = "$(grep '^winsize' /dev/console/ctl)" ] || return 1
	printf 'tty9\n' > /dev/tty9/data || return 1
	[ -e /dev/fb/ctl ] || { echo 'screen 1' > /dev/console/ctl; return 0; }
	read -r w h depth chan pitch mode < /dev/fb/ctl
	echo 'screen 0' > /dev/console/ctl || return 1
	blank=$(console_cells '')
	echo 'screen 1' > /dev/console/ctl || return 1
	shown=$(top_cells)
	printf '\033[H\033[JQQ\033[10;1H' > /dev/console/data
	hidden=$(top_cells)
	echo 'screen 0' > /dev/console/ctl || return 1
	back=$(top_cells)
	printf '\033[H\033[J\n' > /dev/console/data
	echo 'screen 1' > /dev/console/ctl
	echo "screen 1: $shown; screen 0 written meanwhile: $hidden; screen 0 shown: $back; blank: $blank"
	[ "$hidden" = "$shown" ] || { echo "screen 0's text was drawn while screen 1 was shown"; return 1; }
	[ "$back" != "$blank" ] && [ "$back" != "$shown" ] || { echo "screen 0 was not drawn when shown"; return 1; }
}

# /proc/self/exe names the program a process runs: the real path of the
# file its exec loaded (a multicall tool's hardlink by its own name).
proc_exe() {
	exe=$(/bin/sbase/readlink /proc/self/exe)
	echo "exe: $exe"
	[ "$exe" = /bin/sbase/readlink ] || return 1
	ls /proc/self | grep -qx exe
}
t -t proc proc_exe proc_exe

# /proc/self/limits, Linux's table (the main thread's stack and the fd
# table have a limit, nothing else), and /proc/self/stack, that stack's
# range (lowest address and end, in hex): what mlibc's getrlimit and
# pthread_attr_get_np read (libc_smoke.c).
proc_limits() {
	limits=$(cat /proc/self/limits) || return 1
	range=$(cat /proc/self/stack) || return 1
	stack=$(echo "$limits" | sed -n 's/^Max stack size  *\([0-9]*\)  *\([0-9]*\)  *bytes$/\1 \2/p')
	size=$((0x${range#*-} - 0x${range%-*}))
	echo "stack: $range ($size bytes), limits: $stack"
	echo "$limits" | head -n 1 | grep -q '^Limit  *Soft Limit  *Hard Limit  *Units$' || return 1
	[ "$stack" = "$size $size" ] || return 1
	echo "$limits" | grep -q '^Max open files  *[0-9][0-9]*  *[0-9][0-9]*  *files$' || return 1
	echo "$limits" | grep -q '^Max cpu time  *unlimited  *unlimited  *seconds$'
}
t -t proc proc_limits proc_limits
# /proc/self/statm and /proc/<pid>/statm, Linux's memory line: seven
# numbers in pages, the resident one (counted for the reader itself)
# above zero and within the size, which another process reads as both.
proc_statm() {
	line=$(cat /proc/self/statm) || return 1
	echo "statm: $line"
	set -- $line
	[ $# -eq 7 ] && [ "$1" -gt 0 ] && [ "$2" -gt 0 ] && [ "$2" -le "$1" ] && [ "$3" = 0 ] && [ "$6" = "$1" ] || return 1
	other=$(cat /proc/$$/statm) || return 1
	set -- $other
	[ "$2" = "$1" ] || return 1
	grep -q '^statm$' <<-EOF
		$(ls /proc/self)
	EOF
}
t -t proc proc_statm proc_statm

# /proc/self/fd listed while a file is open (here fd 7): its entry's path
# takes the mount table's lock, which the listing held, and the system froze
# (`find /`, its directories open, under the bind of /proc that
# `linux --root` makes). Listed directly and through a bind, by ls and find.
proc_fd_listing() {
	exec 7< /etc/policy
	ls /proc/self/fd | grep -qx 7 || return 1
	find /proc/self/fd > /dev/null || return 1
	mkdir -p /tmp/proc-bind && mount /proc /tmp/proc-bind bind || return 1
	ls /tmp/proc-bind/self/fd | grep -qx 7 && find /tmp/proc-bind/self > /dev/null
	r=$?
	umount /tmp/proc-bind
	exec 7<&-
	return $r
}
t -t proc proc_fd_listing proc_fd_listing

# A file made anew for each read is read from one text per open file
# (issue #472): a bind made between two reads of one fd is not in the rest
# it reads (whose lines would otherwise shift), and a new open shows it. A
# first read past its end (dd's skip seeks) reads nothing; umount takes
# the bind away.
proc_one_text() {
	[ -z "$(dd if=/proc/mounts bs=1 skip=1000000 2> /dev/null)" ] || return 1
	mkdir -p /tmp/one-text /tmp/one-text-at || return 1
	exec 4< /proc/mounts
	read -r first <&4
	mount /tmp/one-text /tmp/one-text-at bind || { exec 4<&-; return 1; }
	rest=$(cat <&4)
	exec 4<&-
	now=$(cat /proc/mounts)
	umount /tmp/one-text-at || return 1
	echo "$first"
	echo "$rest"
	! echo "$rest" | grep -q one-text-at && echo "$now" | grep -q '^/tmp/one-text /tmp/one-text-at bind ' \
		&& ! grep -q one-text-at /proc/mounts
}
t -t proc proc_one_text proc_one_text

# A pty comes from /dev/pts/clone: the fd it returns is /dev/pts/N/master,
# the pair's directory lists master, data and ctl, its window size is set
# through ctl, master is not openable by name, and the pair goes away with
# its last fd.
pty_clone() {
	exec 6<> /dev/pts/clone || return 1
	m=$(readlink /proc/self/fd/6)
	echo "master: $m"
	d=${m%/master}
	[ "$d" != "$m" ] || return 1
	[ "$(ls $d | sort | tr '\n' ' ')" = "ctl data master " ] || return 1
	grep -q '^winsize 24 80$' $d/ctl || return 1
	echo 'winsize 50 132' > $d/ctl || return 1
	grep -q '^winsize 50 132$' $d/ctl || return 1
	echo flush > $d/ctl || return 1
	( exec 7< $d/master ) 2>/dev/null && return 1
	exec 6>&-
	! [ -e $d/ctl ]
}
t -t tty pty_clone pty_clone

# Opening a directory's clone makes a new object and is its data
# (docs/events.md, docs/sockets-unix.md), as /dev/pts/clone is a new pair's
# master: the fd's link names it, its status is beside it, and it goes
# with its last fd, so none is left behind that nobody holds.
clone_open() {
	for c in /dev/event/clone /dev/timer/clone /dev/wait/clone /dev/sig/clone /net/unix/clone; do
		exec 7<> $c || { echo "open $c"; return 1; }
		d=$(readlink /proc/self/fd/7)
		echo "$c: $d"
		case $d in ${c%/clone}/*/data) ;; *) return 1 ;; esac
		d=${d%/data}
		[ -n "$(cat $d/status)" ] || return 1
		exec 7>&-
		! [ -e $d/status ] || { echo "$d outlived its fd"; return 1; }
	done
}
t -t events,netfs clone_open clone_open

# The console's keyboard map is a line of its ctl (docs/keymap.md): init
# loaded the Swiss one; `keymap PATH` loads another; a missing file is
# refused and leaves the loaded map; a pty has no keymap.
keymap_ctl() {
	grep -q '^keymap /lib/kbd/ch.map$' /dev/console/ctl || return 1
	echo 'keymap /lib/kbd/us.map' > /dev/console/ctl || return 1
	grep -q '^keymap /lib/kbd/us.map$' /dev/console/ctl || return 1
	echo 'keymap /lib/kbd/none.map' > /dev/console/ctl 2>/dev/null && return 1
	grep -q '^keymap /lib/kbd/us.map$' /dev/console/ctl || return 1
	exec 6<> /dev/pts/clone || return 1
	d=$(readlink /proc/self/fd/6)
	d=${d%/master}
	echo 'keymap /lib/kbd/us.map' > $d/ctl 2>/dev/null && return 1
	exec 6>&-
	echo 'keymap /lib/kbd/ch.map' > /dev/console/ctl
}
t -t console keymap keymap_ctl

# The board description (docs/platform.md): one line per component,
# each ending in the source it came from. The CPUs and the interrupt
# controller are always there; the console UART and the PCIe host bridge
# too, except on a PC, whose arch does not need them described (QEMU's
# `pc` has no SPCR and no MCFG), and the host bridge on a board without
# PCI (the Raspberry Pi 3); an arm board with a GIC names its PSCI conduit
# (power-off, reboot); no component reads differently from the two
# sources. The devices the drivers attached for DMA have a line each
# (none on a board without such a device), all coherent on QEMU's boards,
# none with `dma=noncoherent` (aarch64).
platform() {
	cat /proc/platform
	grep -q '^source [a-z+]*$' /proc/platform || return 1
	grep -q '^cpus [0-9]* ([a-z]*)$' /proc/platform || return 1
	grep -q '^intc [a-z0-9]* 0x[0-9a-f]* ' /proc/platform || return 1
	if ! grep -q '^intc apic ' /proc/platform; then
		grep -q '^uart [a-z0-9]* 0x[0-9a-f]* ' /proc/platform || return 1
		# A board with PCI devices (not the Raspberry Pi 3) describes its
		# host bridge.
		if grep -qv '^#' /proc/pci; then
			grep -q '^pci ecam 0x[0-9a-f]* 0x[0-9a-f]* bus [0-9]*-[0-9]* (' /proc/platform || return 1
		fi
	fi
	if grep -q '^intc gic' /proc/platform; then
		grep -q '^psci [hs][vm]c ([a-z]*)$' /proc/platform || return 1
	fi
	# The MSI controller (aarch64, riscv64), where the board has one.
	! grep '^msi ' /proc/platform | grep -Evq '^msi (its|v2m|imsic) 0x[0-9a-f]* \((acpi|dt)\)$' || return 1
	! grep '^dma ' /proc/platform | grep -Evq '^dma (pci [0-9a-f:.]*|mmio 0x[0-9a-f]*)( 0x[0-9a-f]* 0x[0-9a-f]*( bus 0x[0-9a-f]*)?)* (non)?coherent$' || return 1
	if grep -q 'dma=noncoherent' /proc/cmdline; then
		! grep -q '^dma .* coherent$' /proc/platform || return 1
	elif ! grep -q '^model Raspberry Pi' /proc/platform; then
		# QEMU's boards mark their devices coherent; a Raspberry Pi's are
		# not (its tree says nothing, and the kernel takes that for not).
		! grep -q '^dma .* noncoherent$' /proc/platform || return 1
	fi
	! grep -q 'differs' /proc/platform
}
t -t smoke platform platform

# The firmware's AML on a PC (the acpi module's interpreter,
# docs/platform.md "AML"): it ran to its end, found the PCI root
# bridge's interrupt routes (_PRT, handed to the kernel for INTx) and
# _S5, which power-off then uses.
acpi_aml() {
	grep -q '^intc apic ' /proc/platform || return 0
	grep -Eq '^prt \\[A-Z0-9_.]+ bus 0 routes [1-9][0-9]*$' /proc/acpi/aml &&
		grep -Eq '^routes [1-9][0-9]*$' /proc/acpi/aml &&
		grep -Eq '^_S5 [0-9]+ [0-9]+$' /proc/acpi/aml &&
		grep -q '^source: AML interpreter$' /proc/acpi/s5 ||
		{ cat /proc/acpi/aml /proc/acpi/s5; return 1; }
}
t -t smoke acpi acpi_aml

# A battery through the firmware's AML (docs/platform.md "Batteries"):
# the launcher's test boots give the PC an SSDT with one (src/acpi_battery.rs),
# its methods evaluated at each read of /proc/acpi/battery, and battery
# prints it; a second adapter's _PSR fails, and both say why.
acpi_battery() {
	grep -q '^intc apic ' /proc/platform || return 0
	out=$(cat /proc/acpi/battery) &&
		printf '%s\n' "$out" | grep -qx 'BAT0 present 1' &&
		printf '%s\n' "$out" | grep -qx 'BAT0 state discharging' &&
		printf '%s\n' "$out" | grep -qx 'BAT0 percent 75' &&
		printf '%s\n' "$out" | grep -qx 'BAT0 remaining 30000 mWh' &&
		printf '%s\n' "$out" | grep -qx 'BAT0 rate 10000 mW' &&
		printf '%s\n' "$out" | grep -qx 'AC online 0' &&
		battery > /tmp/battery.out &&
		grep -qx 'BAT0: 75% discharging, 3:00 left' /tmp/battery.out &&
		grep -qx 'AC: offline' /tmp/battery.out &&
		printf '%s\n' "$out" | grep -q '^AC2 error _PSR: ' &&
		grep -q '^AC2: unknown (_PSR: ' /tmp/battery.out ||
		{ cat /proc/acpi/battery /proc/acpi/aml /tmp/battery.out; return 1; }
}
t -t smoke,acpi battery acpi_battery

# The firmware's tables in one file for a disassembler elsewhere
# (docs/platform.md "The tables"): the DSDT first, then every table the
# root lists, each whole; on a PC the test boots' SSDT (src/acpi_battery.rs,
# OEM table id BATTERY) among them.
acpi_dump() {
	[ -e /proc/acpi/dump ] || return 0
	[ "$(dd if=/proc/acpi/dump bs=4 count=1 2> /dev/null)" = DSDT ] || { echo "starts with:"; dd if=/proc/acpi/dump bs=16 count=1 2> /dev/null | od -c; return 1; }
	grep -q '^intc apic ' /proc/platform || return 0
	tr -c 'A-Z' '\n' < /proc/acpi/dump | grep -qx FACP &&
		tr -c 'A-Z' '\n' < /proc/acpi/dump | grep -qx BATTERY ||
		{ echo "no FACP or BATTERY SSDT in /proc/acpi/dump"; cat /proc/acpi/tables; return 1; }
}
t -t smoke,acpi acpi_dump acpi_dump

# Interrupt domains (irqchip, docs/interrupts.md "Interrupt domains"):
# the pl061 module makes the PL061 GPIO controller's lines interrupts of
# their own, behind the controller's one. Its probe sets an idle input to
# interrupt while low and enables that line's interrupt through the
# kernel; the handler quietens the line. A thread of the module then
# gives the line's interrupt back (KernelApi::irq_disable): the kernel
# masks it through the domain, and the line asserted again interrupts
# nobody (/proc/pl061: `check given back`). The controller's interrupt
# was taken, and the line's handler (a domain number, 4096 and up) is
# gone. Only a board without ACPI tables has the PL061 (QEMU's aarch64
# GICv3 boots); on the others the module finds none.
irq_counts() {
	# The count of the handler called "$1" ("$2" its second word) at an
	# interrupt of at least $3.
	while read -r n count w1 w2; do
		[ "$w1" = "$1" ] && [ "$w2" = "$2" ] && [ "${n%:}" -ge "$3" ] && [ "$count" -gt 0 ] && return 0
	done < /proc/interrupts
	return 1
}
irq_domain() {
	insmod /lib/modules/pl061 && grep -q "^pl061$" /proc/modules || return 1
	grep -q '^source dt$' /proc/platform && grep -q '^intc gicv' /proc/platform || return 0
	i=0
	while [ $i -lt 5 ] && ! [ -e /proc/pl061 ]; do
		sleep 1
		i=$((i + 1))
	done
	grep -qx 'check given back' /proc/pl061 && irq_counts pl061 "" 32 &&
		! grep -q ' pl061 check$' /proc/interrupts ||
		{ cat /proc/pl061 /proc/interrupts; return 1; }
}
t -t irq,modules irq_domain irq_domain

# FAT read-write (the fat module, modules/fat/fatvol, host-tested against
# dosfstools): on the launcher's FAT16 disk, which /ok mounted at /tmp/fat,
# files and a directory with long names are written, moved across
# directories, a time set; the volume is unmounted and mounted again and
# all of it reads back, then goes. The host runs `fsck.fat -n` on the image
# after the boot.
fat_rw() {
	d=/tmp/fat
	dev=$(grep " $d fat " /proc/mounts | cut -d' ' -f1)
	[ -n "$dev" ] || { echo "$d is not mounted"; return 1; }
	mkdir "$d/A long directory" && echo one > "$d/A long directory/First File.txt" || return 1
	dd if=/bin/sbase/ls of=$d/big bs=1024 count=100 2>/dev/null && cp $d/big /tmp/fat-big || return 1
	mv "$d/A long directory/First File.txt" $d/moved.txt && mv "$d/A long directory" $d/dir2 || return 1
	mkdir $d/dir2/sub && mv $d/big $d/dir2/sub/big && echo two >> $d/moved.txt || return 1
	touch -T 981173106 $d/moved.txt || return 1
	umount $d && mount $dev $d fat || return 1
	ls $d
	[ "$(cat $d/moved.txt)" = "one
two" ] && cmp $d/dir2/sub/big /tmp/fat-big || return 1
	l=$(ls -l $d/moved.txt)
	echo "ls: $l"
	case $l in *"Feb 03  2001"*) ;; *) return 1 ;; esac
	rm -r $d/dir2 $d/moved.txt /tmp/fat-big && [ "$(ls $d)" = msg ]
}
t -t fat fat_rw fat_rw

# A rename from one filesystem to another is EXDEV, which mv answers by
# copying: a file goes from the tmpfs to the FAT volume and back, and
# keeps what it holds.
mv_across() {
	d=/tmp/fat
	grep -q " $d fat " /proc/mounts || { echo "$d is not mounted"; return 1; }
	echo across > /tmp/mv-x && mv /tmp/mv-x $d/mv-x || return 1
	[ ! -e /tmp/mv-x ] && [ "$(cat $d/mv-x)" = across ] || return 1
	mv $d/mv-x /tmp/mv-y || return 1
	[ ! -e $d/mv-x ] && [ "$(cat /tmp/mv-y)" = across ] && rm /tmp/mv-y
}
t -t fat,fs mv_across mv_across

# A file's owner is its label's, which chown cannot change: it succeeds and
# does nothing, so a copy that keeps its original's owner (cp -p) is made;
# of a file that is not there it fails.
chown_nothing() {
	echo owned > /tmp/chown-a || return 1
	chown root /tmp/chown-a && cp -p /tmp/chown-a /tmp/chown-b || return 1
	[ "$(cat /tmp/chown-b)" = owned ] && rm /tmp/chown-a /tmp/chown-b || return 1
	! chown root /tmp/chown-a 2> /dev/null
}
t -t fs chown_nothing chown_nothing
# How full the FAT volume is (statvfs, the fat module's statfs): a file
# takes its clusters and gives them back (fileio_smoke.c).
fat_space() {
	/bin/etc/fileio_smoke space /tmp/fat
}
t -t fat fat_space fat_space

# USB (docs/usb.md): every boot has a USB controller (the virt boards'
# xHCI, the Raspberry Pi 3's DWC2) with a hub on its first port and a
# memory stick behind the hub, the same FAT volume as /dev/vda/data. The
# stick is enumerated on the USB thread after the modules load, so the
# test waits for its /dev/$USB_DISK/data: sdb where sda is the virtio-scsi
# disk (the kernel hands out the sd letters to both), sda on the Pi 3,
# which has no other; /proc/usb lists the hub and the stick with their
# drivers, the stick's line naming its disk; the volume mounts and reads.
export USB_DISK=sda
grep -q ' virtio_scsi ' /dev/sda/info 2>/dev/null && USB_DISK=sdb
# /proc/usb's device lines of the controllers whose line names `$1`, or
# one of its words (`ehci`, `uhci`, `ohci`: their modules' describe), or
# of every other one with `-v` first.
usb_devs() {
	inv=
	[ "$1" = -v ] && { inv=1; shift; }
	on=
	while read -r l; do
		case "$l" in
		controller*)
			on=
			for k in $1; do
				case "$l" in *" $k "*) on=1 ;; esac
			done
			[ -z "$inv" ] || { [ -n "$on" ] && on= || on=1; }
			continue
			;;
		esac
		[ -z "$on" ] || echo "$l"
	done < /proc/usb
}
# Whether the devices `usb_devs` lists for `$1` (or `-v $2`) match the
# last argument.
usb_has() {
	eval "pat=\${$#}"
	case "$1" in -v) usb_devs -v "$2" ;; *) usb_devs "$1" ;; esac | grep -q -- "$pat"
}
wait_for() {
	n=$1
	shift
	while ! "$@" 2>/dev/null; do
		n=$((n - 1))
		[ $n -gt 0 ] || return 1
		sleep 1
	done
}
usb_disk() {
	wait_for 30 test -e /dev/$USB_DISK/data || { cat /proc/usb; return 1; }
	cat /proc/usb
	grep -q ' hub ' /proc/usb || return 1
	grep -q ":usb_storage $USB_DISK$" /proc/usb || return 1
	mkdir -p /tmp/usb && mount /dev/$USB_DISK/data /tmp/usb fat || return 1
	[ "$(cat /tmp/usb/msg)" = fat-msg ]
}
t -t usb,blk usb_disk usb_disk

# Several processes using the stick's filesystem at once: eight writers and
# one renaming and removing names. A filesystem module serializes its
# calls, and the kernel's tree lock is held across a syscall's use of a
# path: a call on a USB disk sleeps for the transfer's completion interrupt,
# and a waiter that spun on either lock from its syscall, interrupts masked,
# froze a machine whose one CPU (or whose CPU 0, where the user tasks run
# too) was the one that interrupt went to: the holder never woke (a stick
# holding /data on a laptop). The launcher throttles the stick so QEMU too
# completes a transfer after the driver started waiting for it.
usb_fs_parallel() {
	mkdir -p /tmp/usb
	grep -q " /tmp/usb fat " /proc/mounts || mount /dev/$USB_DISK/data /tmp/usb fat || return 1
	pids=
	for i in 1 2 3 4 5 6 7 8; do
		/bin/sbase/dd if=/dev/zero of=/tmp/usb/par$i bs=4096 count=24 2>/dev/null &
		pids="$pids $!"
	done
	(
		for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
			echo $i > /tmp/usb/parn && mv /tmp/usb/parn /tmp/usb/parm && rm /tmp/usb/parm || exit 1
		done
	) &
	pids="$pids $!"
	wait $pids
	! [ -e /tmp/usb/parn ] && ! [ -e /tmp/usb/parm ] || { ls -l /tmp/usb; return 1; }
	for i in 1 2 3 4 5 6 7 8; do
		[ "$(/bin/sbase/wc -c < /tmp/usb/par$i)" -eq 98304 ] || { ls -l /tmp/usb; return 1; }
		rm /tmp/usb/par$i
	done
}
t -t usb,blk,fs,fat usb_fs_parallel usb_fs_parallel

# /dev/usb (docs/usb.md): the USB serial adapter the launcher puts on the
# hub (QEMU's FTDI, vendor class) is no kernel driver's, so usbdev lists it.
# Holding its ctl brings the endpoint files; a control transfer through ep0
# reads its device descriptor; its line loops back, so the bytes written
# to the bulk OUT endpoint come back on the bulk IN one, after the FTDI's
# two status bytes. A second holder is refused, and the endpoint files go
# with the first.
usbdev() {
	wait_for 30 sh -c 'grep -lq "^id 0403:6001$" /dev/usb/*/info' || { ls /dev/usb; cat /proc/usb; return 1; }
	d=$(grep -l '^id 0403:6001$' /dev/usb/*/info) && d=${d%/info}
	grep -q '^ep81 bulk in 64$' $d/info && grep -q '^ep02 bulk out 64$' $d/info || { cat $d/info; return 1; }
	! [ -e $d/ep0 ] || { echo "ep0 before ctl is held"; return 1; }
	exec 4<$d/ctl || return 1
	{ ! sh -c ": < $d/ctl" 2>/dev/null && [ -e $d/ep0 ] && grep -q '^held$' $d/info; } || { echo "ctl not held"; exec 4<&-; return 1; }
	# GET_DESCRIPTOR(device): its 18 bytes, idVendor and idProduct at 8.
	printf '\200\006\000\001\000\000\022\000' > $d/ep0 || { echo "control failed"; exec 4<&-; return 1; }
	/bin/sbase/dd if=$d/ep0 of=/tmp/usbdev.desc bs=64 count=1 2>/dev/null
	printf '\003\004\001\140' > /tmp/usbdev.id
	{ [ "$(wc -c < /tmp/usbdev.desc)" -eq 18 ] \
		&& /bin/sbase/dd if=/tmp/usbdev.desc bs=1 skip=8 count=4 2>/dev/null | cmp -s - /tmp/usbdev.id; } \
		|| { echo "not its descriptor"; exec 4<&-; return 1; }
	rm -f /tmp/usbdev.desc /tmp/usbdev.id
	printf myos-usb > $d/ep02 || { echo "bulk out failed"; exec 4<&-; return 1; }
	got=$(/bin/sbase/dd if=$d/ep81 bs=4096 count=1 2>/dev/null | /bin/sbase/dd bs=1 skip=2 2>/dev/null)
	exec 4<&-
	[ "$got" = myos-usb ] || { echo "looped back: $got"; return 1; }
	! [ -e $d/ep0 ] && ! grep -q '^held$' $d/info || { echo "still held"; return 1; }
}
t -t usb,usbdev usbdev usbdev

# The ICH9 EHCI (docs/usb.md, ehci): the launcher's MTP responder (QEMU's
# usb-mtp) on it at high speed, which usbdev lists, its bulk endpoints of
# 512-byte packets (high speed's). Its device descriptor through ep0 (a
# control transfer on the async schedule), then an MTP OpenSession command
# on the bulk OUT endpoint, answered OK (0x2001) on the bulk IN one.
usb_ehci() {
	wait_for 30 sh -c 'grep -lq "^id 46f4:0004$" /dev/usb/*/info' || { ls /dev/usb; cat /proc/usb; return 1; }
	usb_has ehci ' high 46f4:0004 ' || { cat /proc/usb; return 1; }
	d=$(grep -l '^id 46f4:0004$' /dev/usb/*/info) && d=${d%/info}
	grep -q '^ep81 bulk in 512$' $d/info && grep -q '^ep02 bulk out 512$' $d/info || { cat $d/info; return 1; }
	exec 4<$d/ctl || return 1
	printf '\200\006\000\001\000\000\022\000' > $d/ep0 || { echo "control failed"; exec 4<&-; return 1; }
	/bin/sbase/dd if=$d/ep0 of=/tmp/ehci.desc bs=64 count=1 2>/dev/null
	printf '\364\106\004\000' > /tmp/ehci.id
	{ [ "$(wc -c < /tmp/ehci.desc)" -eq 18 ] \
		&& /bin/sbase/dd if=/tmp/ehci.desc bs=1 skip=8 count=4 2>/dev/null | cmp -s - /tmp/ehci.id; } \
		|| { echo "not its descriptor"; exec 4<&-; return 1; }
	# OpenSession(1): length 16, a command (1), code 0x1002, transaction 1.
	printf '\020\000\000\000\001\000\002\020\001\000\000\000\001\000\000\000' > $d/ep02 || { echo "bulk out failed"; exec 4<&-; return 1; }
	/bin/sbase/dd if=$d/ep81 of=/tmp/ehci.resp bs=512 count=1 2>/dev/null
	exec 4<&-
	# The response (3), OK.
	printf '\003\000\001\040' > /tmp/ehci.ok
	/bin/sbase/dd if=/tmp/ehci.resp bs=1 skip=4 count=4 2>/dev/null | cmp -s - /tmp/ehci.ok \
		|| { echo "no OK: $(wc -c < /tmp/ehci.resp) bytes"; return 1; }
	rm -f /tmp/ehci.desc /tmp/ehci.id /tmp/ehci.resp /tmp/ehci.ok
}
t -t usb,ehci usb_ehci usb_ehci

# The ICH9 EHCI's UHCI companions (docs/usb.md, uhci): the full-speed hub
# the launcher puts on the EHCI's port 3 is handed to the second companion
# (the EHCI's port owner bit), where usb_hub takes it (its status change
# endpoint: an interrupt transfer) and usb_audio the speaker behind it;
# sound_usb plays through that speaker (isochronous packets).
usb_uhci() {
	wait_for 30 usb_has uhci ':usb_audio' || { cat /proc/usb; return 1; }
	usb_devs uhci > /tmp/uhci.devs
	grep -q ' full .*:usb_hub.* hub ' /tmp/uhci.devs && grep -q ' full 46f4:0002 .*:usb_audio' /tmp/uhci.devs \
		|| { cat /proc/usb; return 1; }
	# Nothing of them left on the EHCI.
	! usb_has ehci ' full ' || { cat /proc/usb; return 1; }
	rm -f /tmp/uhci.devs
}
t -t usb,uhci usb_uhci usb_uhci

# The second EHCI's OHCI companions (docs/usb.md, ohci): the full-speed
# hub on the EHCI's port 1 is handed to the first one, where usb_hub
# takes it (an interrupt transfer) and usb_audio the speaker behind it
# (sound_usb plays through it: isochronous packets); the smartcard reader
# on port 4 (QEMU's usb-ccid) to the second one, which usbdev lists. Its
# descriptor through ep0, then a CCID GetSlotStatus (0x65, sequence 7) on
# the bulk OUT endpoint, answered by a SlotStatus (0x81) of the same
# sequence on the bulk IN one.
usb_ohci() {
	wait_for 30 usb_has ohci ':usb_audio' || { cat /proc/usb; return 1; }
	wait_for 30 usb_has ohci ' 08e6:4433 ' || { cat /proc/usb; return 1; }
	usb_devs ohci > /tmp/ohci.devs
	grep -q ' full .*:usb_hub.* hub ' /tmp/ohci.devs && grep -q ' full 46f4:0002 .*:usb_audio' /tmp/ohci.devs \
		&& grep -q ' full 08e6:4433 .*:usbdev' /tmp/ohci.devs || { cat /proc/usb; return 1; }
	d=$(grep -l '^id 08e6:4433$' /dev/usb/*/info) && d=${d%/info}
	grep -q '^ep82 bulk in 64$' $d/info && grep -q '^ep03 bulk out 64$' $d/info || { cat $d/info; return 1; }
	exec 4<$d/ctl || return 1
	printf '\200\006\000\001\000\000\022\000' > $d/ep0 || { echo "control failed"; exec 4<&-; return 1; }
	/bin/sbase/dd if=$d/ep0 of=/tmp/ohci.desc bs=64 count=1 2>/dev/null
	printf '\346\010\063\104' > /tmp/ohci.id
	{ [ "$(wc -c < /tmp/ohci.desc)" -eq 18 ] \
		&& /bin/sbase/dd if=/tmp/ohci.desc bs=1 skip=8 count=4 2>/dev/null | cmp -s - /tmp/ohci.id; } \
		|| { echo "not its descriptor"; exec 4<&-; return 1; }
	printf '\145\000\000\000\000\000\007\000\000\000' > $d/ep03 || { echo "bulk out failed"; exec 4<&-; return 1; }
	/bin/sbase/dd if=$d/ep82 of=/tmp/ohci.resp bs=64 count=1 2>/dev/null
	exec 4<&-
	printf '\201\000\000\000\000\000\007' > /tmp/ohci.ok
	/bin/sbase/dd if=/tmp/ohci.resp bs=1 count=7 2>/dev/null | cmp -s - /tmp/ohci.ok \
		|| { echo "no SlotStatus: $(wc -c < /tmp/ohci.resp) bytes"; return 1; }
	# Nothing full-speed left on the EHCIs.
	! usb_has ehci ' full ' || { cat /proc/usb; return 1; }
	rm -f /tmp/ohci.devs /tmp/ohci.desc /tmp/ohci.id /tmp/ohci.resp /tmp/ohci.ok
}
t -t usb,ohci usb_ohci usb_ohci

# Every disk says what it is in /dev/<disk>/info: its name, its size and
# its driver's description (where it is, model, serial). The launcher's
# NVMe controllers have serials, the virtio-scsi disk is QEMU's 1 MiB
# scsi-hd, and the stick is the /proc/usb device usb_storage took.
disk_info() {
	for f in /dev/*/info; do
		d=${f#/dev/}
		d=${d%/info}
		read -r name size rest < $f
		[ "$name" = "$d" ] && [ "$size" -gt 0 ] || { echo "$f: $name $size $rest"; return 1; }
	done
	ls /dev/sda | grep -qx info || return 1
	grep -Eq '^nvme0n1 [0-9]+ nvme pci [0-9a-f]{2}:[0-9a-f]{2}\.[0-7] model "[^"]+" serial "myos"$' /dev/nvme0n1/info &&
		grep -q ' serial "myos-scratch"$' /dev/nvme1n1/info &&
		grep -Eq '^vda [0-9]+ virtio_blk (pci|mmio) ' /dev/vda/info &&
		grep -Eq '^sda 1048576 virtio_scsi (pci|mmio) [^ ]+ target 0:0 vendor "QEMU" model "QEMU HARDDISK"$' /dev/sda/info ||
		{ cat /dev/*/info; return 1; }
	id=$(grep ":usb_storage $USB_DISK$" /proc/usb | cut -d' ' -f1)
	grep -Eq "^$USB_DISK [0-9]+ usb_storage usb $id [0-9a-f]{4}:[0-9a-f]{4} " /dev/$USB_DISK/info || { cat /dev/$USB_DISK/info /proc/usb; return 1; }
}
t -t blk disk_info disk_info

# mount(2) takes any existing directory that is not a mount point yet, at
# the top level as below it, and umount gives the directory back; a busy
# mount stays, and a directory a mount hangs from is neither renamed nor
# removed (README, VFS). The stick of usb_disk is the disk.
mount_rules() {
	umount /tmp/usb && ! [ -e /tmp/usb/msg ] || return 1
	mount /dev/$USB_DISK/data /tmp/none fat 2>&1 | grep -q 'no such directory' || return 1
	mount /dev/$USB_DISK/data /mnt fat && [ "$(cat /mnt/msg)" = fat-msg ] || return 1
	mount /dev/$USB_DISK/data /tmp/usb fat 2>&1 | grep -q 'already mounted' || return 1
	umount /mnt && mkdir -p /tmp/a/b && mount /dev/$USB_DISK/data /tmp/a/b fat || return 1
	grep -q "^/dev/$USB_DISK/data /tmp/a/b fat " /proc/mounts || return 1
	mount /dev/$USB_DISK/data /tmp/a/b fat 2>&1 | grep -q 'already a mount point' || return 1
	! mv /tmp/a /tmp/c 2>/dev/null || return 1
	exec 4< /tmp/a/b/msg
	umount /tmp/a/b 2>&1 | grep -q busy || return 1
	exec 4<&-
	umount /tmp/a/b && rmdir /tmp/a/b /tmp/a || return 1
	umount /tmp 2>&1 | grep -q 'not a mount point of a disk'
}
t -t fs,sec mount_rules mount_rules

# Hot-plug: the host plugs a second stick into a root port through the
# QEMU monitor (user/tests/host.sh); it enumerates and reads; pulled out
# again, its /dev entry goes (nothing holds it).
usb_hotplug() {
	echo "HOST tests usb-plug" >&3
	wait_for 30 test -e /dev/sdc/data || { cat /proc/usb; return 1; }
	cat /proc/usb
	grep -q 'port 2 super .*:usb_storage sdc$' /proc/usb || return 1
	/bin/sbase/dd if=/dev/sdc/data of=/tmp/usb-sdc.bin bs=512 count=1 2>/dev/null || return 1
	[ "$(/bin/sbase/wc -c < /tmp/usb-sdc.bin)" -eq 512 ] || return 1
	echo "HOST tests usb-unplug" >&3
	wait_for 30 sh -c '! test -e /dev/sdc/data' || { cat /proc/usb; return 1; }
	cat /proc/usb
	! grep -q gone /proc/usb
}
t -t usb usb_hotplug usb_hotplug

# Unplug while busy, then reuse. A disk pulled out while a filesystem is
# mounted from it (or an fd holds it) cannot be unregistered, so it stays as a
# `gone` entry failing its I/O. Nothing calls back when the mount/fd finally
# goes, so unless usb_storage sweeps released `gone` disks, its /dev name and
# table slot leak: the next stick lands on sdd (then sde…) and repeated
# unplug-while-busy runs the table out. Here: mount the stick, pull it while
# mounted, unmount, re-plug — the fresh stick must reuse sdc (not leak to sdd),
# and the kernel must not fault across the busy unplug.
usb_hotplug_busy_reuse() {
	mkdir -p /tmp/usbm
	# Settle from the previous test's unplug before we drive our own.
	sleep 2
	echo "HOST tests usb-plug" >&3
	wait_for 40 sh -c 'grep -q "port 2 .*usb_storage sdc" /proc/usb' \
		|| { echo "reuse: no sdc to start"; cat /proc/usb; return 1; }
	# Mount it, then pull it while mounted: blk_unregister is refused, so the
	# disk must stay as a `gone` entry failing its I/O (and not fault).
	mount /dev/sdc/data /tmp/usbm fat || { echo "reuse: mount failed"; cat /proc/usb; return 1; }
	echo "HOST tests usb-unplug" >&3
	sleep 3
	# Let go: the mount was the only holder, so the disk is now reclaimable.
	umount /tmp/usbm || { echo "reuse: umount failed"; cat /proc/usb; return 1; }
	sleep 1
	# Re-plug. The freed slot and sdc name must be reused, so the fresh stick
	# enumerates on port 2 as sdc again and no leaked disk lingers on sdd.
	echo "HOST tests usb-plug" >&3
	wait_for 40 sh -c 'grep -q "port 2 .*usb_storage sdc" /proc/usb' \
		|| { echo "reuse: replugged stick is not sdc — slot leaked"; cat /proc/usb; return 1; }
	test -e /dev/sdd/data && { echo "reuse: a leaked disk lingers on sdd"; cat /proc/usb; return 1; }
	/bin/sbase/dd if=/dev/sdc/data of=/dev/null bs=512 count=1 2> /dev/null || { echo "reuse: sdc will not read"; return 1; }
	echo "HOST tests usb-unplug" >&3
	wait_for 30 sh -c '! test -e /dev/sdc/data'
}
t -t usb usb_hotplug_busy_reuse usb_hotplug_busy_reuse

# The hub pulled out and pushed back. Its stick goes with it; the hub comes
# back into the same table entry, and its status-change endpoint must work
# there: the stick plugged in behind it afterwards is seen through the
# hub's report, not by the port scan of the hub's probe. (The pulled hub's
# status transfer must not stay in the entry's completion records and
# block the endpoint: issue #280.)
usb_hub_replug() {
	# usb_disk's mount, which mount_rules undoes when it runs: a stick in
	# use stays in /dev after it is pulled out.
	! grep -q ' /tmp/usb ' /proc/mounts || umount /tmp/usb || return 1
	echo "HOST tests hub-unplug" >&3
	# The stick goes first (a detach takes the children first), the hub after.
	wait_for 30 sh -c '! test -e /dev/$USB_DISK/data' || { cat /proc/usb; return 1; }
	# (The companions' hubs, usb_uhci's and usb_ohci's, stay.)
	wait_for 30 eval '! usb_has -v "uhci ohci" " hub "' || { cat /proc/usb; return 1; }
	echo "HOST tests hub-plug" >&3
	wait_for 30 usb_has -v 'uhci ohci' ' hub ' || { cat /proc/usb; return 1; }
	sleep 2
	echo "HOST tests hub-disk" >&3
	wait_for 30 test -e /dev/$USB_DISK/data || { cat /proc/usb; return 1; }
	cat /proc/usb
	grep -q "port 1 .*:usb_storage $USB_DISK$" /proc/usb || return 1
	/bin/sbase/dd if=/dev/$USB_DISK/data of=/tmp/usb-sdb.bin bs=512 count=1 2>/dev/null || return 1
	[ "$(/bin/sbase/wc -c < /tmp/usb-sdb.bin)" -eq 512 ]
}
t -t usb usb_hub_replug usb_hub_replug

# Live frame count (allocated minus freed) from /proc/meminfo, less the
# block and page caches: their frames are given back when memory runs out,
# not leaked, and they fill in the background while a test runs (the stick
# usb_hub_replug plugs back in gets mounted and read; a program's pages are
# cached on its first run): 15 frames once on aarch64-gicv3, in the 60
# forks of mem_fork_no_leak (issue #661), against a limit of 8 then.
frames_live() {
	fl_live=0
	fl_cache=0
	while read -r fl_key fl_val _; do
		case $fl_key in
		FramesLive:) fl_live=$fl_val ;;
		BlockCacheKiB: | PageCacheKiB:) fl_cache=$((fl_cache + fl_val / 4)) ;;
		esac
	done < /proc/meminfo
	echo $((fl_live - fl_cache))
}

# Set `before` to the live frame count once it holds still for a second (at
# most a few): what the previous tests started may still be taking memory,
# like the xHCI driver's DMA pages for a USB unplug (never given back), and
# would count against the probe below.
frames_quiet() {
	n=0
	before=$(frames_live)
	while [ $n -lt 5 ]; do
		sleep 1
		now=$(frames_live)
		[ "$now" = "$before" ] && break
		before=$now
		n=$((n + 1))
	done
}

# Set `after` to the live frame count once the children that just exited
# have let go of their memory, as far as LIMIT frames above `before`: a
# parent reaps a child before the child, still in its exit on another CPU,
# has freed its address space (see mem_hog_survives), so the last one's
# frames may still be live. Sampled again for a few seconds while above the
# limit; a leak stays there. Run in this shell, not in `$(...)`, so the
# samples count the same processes as `before`.
frames_settled() {
	n=0
	after=$(frames_live)
	while [ "$((after - before))" -gt "$1" ] && [ $n -lt 5 ]; do
		sleep 1
		after=$(frames_live)
		n=$((n + 1))
	done
}

# frames_round WHAT COUNT LIMIT CMD: one round of a leak test, CMD run
# COUNT times from a quiet baseline, and its line; 0 when the frames it
# left behind are within LIMIT.
frames_round() {
	frames_quiet
	fr_i=0
	while [ $fr_i -lt $2 ]; do
		eval "$4"
		fr_i=$((fr_i + 1))
	done
	frames_settled $3
	echo "mem: $1 x$2 FramesLive $before -> $after (delta $((after - before)))"
	[ "$((after - before))" -le "$3" ]
}

# frames_verdict WHAT COUNT LIMIT CMD: the leak tests' verdict. A leak costs
# at least a frame per exit (issue #284's page tables were several), COUNT
# frames and up; the limit is half of that, above what else moves while the
# test runs (netd's heap, a device still settling from the test before: 15
# frames once in CI, on aarch64, against a limit of 8, issue #661). A round
# over the limit is run once more from a fresh baseline: a leak repeats, a
# background allocation does not. On a failure, what the kernel knows: the
# allocation sites and caches, and each process's size.
frames_verdict() {
	frames_round "$@" && return 0
	echo "mem: $1: over the limit once; again, from a fresh baseline"
	frames_round "$@" && return 0
	grep -e '^Site' -e 'Cache' /proc/meminfo | tr '\n' ' '
	echo
	for f in /proc/[0-9]*/status; do cat "$f"; done 2> /dev/null
	return 1
}

# Exiting a process must free all of its memory, page tables included
# (issue #284). Fork many children that exit at once (no exec, so the page
# cache does not grow) and confirm the live frame count returns to its
# baseline: a per-exit leak would ratchet it up.
mem_fork_no_leak() {
	frames_verdict fork/exit 60 30 '(:)'
}
t -t mm mem_fork_no_leak mem_fork_no_leak

# The same across fork+exec+exit of a real program. Its code is cached on the
# first run (PageCacheKiB), so after a warm-up the repeated runs must add no
# persistent frames.
mem_exec_no_leak() {
	/bin/etc/hello > /dev/null 2>&1 # warm: cache the program's pages
	frames_verdict exec 40 20 '/bin/etc/hello > /dev/null 2>&1'
}
t -t mm mem_exec_no_leak mem_exec_no_leak

# The kernel heap's free bytes (`HeapFreeKiB`, docs/proc.md), in KiB.
heap_free() {
	while read -r hf_key hf_val _; do
		[ "$hf_key" = HeapFreeKiB: ] && echo "$hf_val" && return
	done < /proc/meminfo
	echo 0
}

# heap_verdict WHAT COUNT LIMIT_KIB CMD: run CMD COUNT times with a 16 KiB
# argument and a 16 KiB environment variable, and confirm the kernel heap
# gives back what each exec took. Every exec used to leave its copies of
# argv and envp, its paths and a mapped program's headers in the heap for
# good (exec never returned, so nothing of its was dropped): 17 KiB a
# native exec, 34 KiB a Linux one, and a laptop's 1 GiB heap went in a day
# of builds.
heap_verdict() {
	hv_big=x
	hv_i=0
	while [ $hv_i -lt 14 ]; do
		hv_big=$hv_big$hv_big
		hv_i=$((hv_i + 1))
	done
	HEAP_BIG=$hv_big
	export HEAP_BIG
	eval "$4" # warm: the program's pages cached, its slots' stacks kept
	before=$(heap_free)
	if [ "$before" = 0 ]; then
		echo "heap: no HeapFreeKiB in /proc/meminfo"
		return 1
	fi
	hv_i=0
	while [ $hv_i -lt $2 ]; do
		eval "$4"
		hv_i=$((hv_i + 1))
	done
	after=$(heap_free)
	unset HEAP_BIG
	echo "heap: $1 x$2 HeapFreeKiB $before -> $after (delta $((before - after)))"
	[ "$((before - after))" -le "$3" ]
}

# A native exec with large strings must not grow the heap.
mem_exec_no_heap_leak() {
	heap_verdict exec 100 512 '/bin/etc/hello $HEAP_BIG > /dev/null 2>&1'
}
t -t mm mem_exec_no_heap_leak mem_exec_no_heap_leak

# Nor must an exec that fails once the caller's image is gone, which ends
# the process (status 127) instead of returning: what it and its caller
# held is freed first. The program is bigimage_smoke's copy without its
# section headers, mapped and then found to have no relocations to read.
mem_exec_fail_no_heap_leak() {
	cp /bin/etc/bigimage_smoke /tmp/bigimage_heap && /tmp/bigimage_heap cut /tmp/bigimage_heap_cut || return 1
	heap_verdict exec-fail 20 256 '/tmp/bigimage_heap_cut $HEAP_BIG > /dev/null 2>&1'
	rc=$?
	rm -f /tmp/bigimage_heap /tmp/bigimage_heap_cut
	return $rc
}
t -t mm,exec mem_exec_fail_no_heap_leak mem_exec_fail_no_heap_leak

# Files of 1 to 64 KiB of numbered lines, each written as `seq` buffers it
# (its data grows through the heap's size classes, `kernel/src/heap.rs`),
# read back against what wrote them, joined into one 2 MiB file (a block
# above every class) and deleted: the blocks the classes hand out and take
# back must keep their contents, and the heap must be as free afterwards
# as before (a block kept on a class's free list counts as free).
heap_classes_run() {
	mkdir -p /tmp/hc || return 1
	hc_i=1
	while [ $hc_i -le 64 ]; do
		# 128 lines of 8 bytes ("1000000\n" on) a KiB
		seq 1000000 $((1000000 + hc_i * 128 - 1)) > /tmp/hc/f$hc_i
		hc_i=$((hc_i + 1))
	done
	hc_i=1
	while [ $hc_i -le 64 ]; do
		seq 1000000 $((1000000 + hc_i * 128 - 1)) | cmp -s - /tmp/hc/f$hc_i \
			|| { echo "heap: /tmp/hc/f$hc_i ($hc_i KiB) differs"; return 1; }
		hc_i=$((hc_i + 1))
	done
	cat /tmp/hc/f* > /tmp/hc/all
	cat /tmp/hc/f* | cmp -s - /tmp/hc/all || { echo "heap: /tmp/hc/all differs"; return 1; }
	rm -r /tmp/hc
}

mem_heap_classes() {
	heap_classes_run || return 1 # warm: the shell's and the tools' slots
	before=$(heap_free)
	if [ "$before" = 0 ]; then
		echo "heap: no HeapFreeKiB in /proc/meminfo"
		return 1
	fi
	heap_classes_run || return 1
	after=$(heap_free)
	echo "heap: classes HeapFreeKiB $before -> $after (delta $((before - after)))"
	[ "$((before - after))" -le 512 ]
}
t -t mm mem_heap_classes mem_heap_classes

# A tmpfs file takes the heap its size, however it was written: in writes
# of any size it holds at most an eighth over (a growing file's reserve).
# It used to hold up to twice its size, by where the writes happened to
# fall: the apps of a package boot (/tmp/apps) took 86 MiB more of the
# heap in one boot than in the next.
mem_tmpfs_growth() {
	for tg_bs in 3000 65536 1000000; do
		tg_before=$(heap_free)
		dd if=/dev/zero of=/tmp/grow bs=$tg_bs count=$((36000000 / tg_bs)) 2> /dev/null || return 1
		tg_used=$((tg_before - $(heap_free)))
		tg_size=$(($(wc -c < /tmp/grow) / 1024))
		rm /tmp/grow
		echo "tmpfs: $tg_size KiB in writes of $tg_bs: $tg_used KiB of the heap"
		[ $tg_used -le $((tg_size + tg_size / 8 + 1024)) ] || return 1
	done
}
t -t mm,tmpfs mem_tmpfs_growth mem_tmpfs_growth

# A producer that never checks its writes ends with its consumer: `head`
# exits, the next write of `yes` has no reader, and SIGPIPE's default
# action ends `yes` (docs/signals.md). Without it `yes` spun forever.
sigpipe_pipeline() {
	(yes | head -n 1 > /dev/null) &
	sp_pid=$!
	sp_i=0
	while kill -0 $sp_pid 2> /dev/null && [ $sp_i -lt 20 ]; do
		sleep 1
		sp_i=$((sp_i + 1))
	done
	if kill -0 $sp_pid 2> /dev/null; then
		echo "yes | head still running after ${sp_i}s"
		kill -9 $sp_pid
		return 1
	fi
	wait $sp_pid
}
t -t signal sigpipe_pipeline sigpipe_pipeline

# A userspace memory hog must never abort the kernel, and its pages must all
# come back. `memhog` mmaps and touches a large region in chunks; the kernel
# either serves it in full or, under real memory pressure, fails the fault so
# the hog dies (SIGSEGV). Either way the kernel stays up and the live frame
# count returns to its baseline.
#
# The baseline is taken once the count holds still (frames_quiet), as the
# leak tests take theirs: sampled as the test began, it read 60 to 105
# frames under the level the system settles at, in a third of the local
# boots (the test before still taking its memory), and the test failed on
# a hog that had given everything back. A dying process is reaped by its
# parent (SIGCHLD) *before* it frees its address space: `reclaim_user_aspace`
# runs afterwards on the exiting task, a walk of the hog's 65536 pages that
# can be preempted, so when the shell gets the exit the hog's pages are
# still live. The count is sampled every second until it is back within
# the limit, ten times at most: one sample a second after the exit found
# the walk still running, 17650 frames to go (CI #2395, bios-amd under
# KVM). A leak would stay across the samples; the line names them all. A
# failure also prints the kernel's allocation sites, caches and deferred
# frees before and after, and each process's size, as the leak tests do.
mem_hog_survives() {
	frames_quiet
	sites_before=$(grep -e '^Site' -e 'Cache' -e '^Deferred' -e '^Retired' /proc/meminfo | tr '\n' ' ')
	/bin/etc/memhog 256 || true # may be SIGSEGV-killed under pressure
	samples=
	n=0
	while :; do
		sleep 1
		after=$(frames_live)
		samples="$samples $after"
		n=$((n + 1))
		[ -n "$after" ] && [ "$((after - before))" -le 64 ] && break
		[ $n -ge 10 ] && break
	done
	echo "mem: hog 256MiB FramesLive $before -> $after (delta $((after - before)), samples$samples)"
	[ -n "$after" ] && [ "$((after - before))" -le 64 ] && return 0
	echo "before: $sites_before"
	echo "after:  $(grep -e '^Site' -e 'Cache' -e '^Deferred' -e '^Retired' /proc/meminfo | tr '\n' ' ')"
	for f in /proc/[0-9]*/status; do cat "$f"; done 2> /dev/null
	return 1
}
t -t mm mem_hog_survives mem_hog_survives

# /proc/<pid> (docs/proc.md): the shell running the tests is listed with its
# one thread, a child it starts names it as its parent once it has exec'd,
# and the USB host's thread is there as a kernel thread.
proc_pid() {
	ls /proc | grep -qx "$$" || { echo "no $$ in /proc"; return 1; }
	read pid name state ppid pgid sid threads size cpu child start kind faults < /proc/$$/status
	[ "$pid" = "$$" ] && [ "$threads" = 1 ] && [ "$kind" = user ] && [ "$faults" -gt 0 ] || { cat /proc/$$/status; return 1; }
	[ "$(ls /proc/$$/task)" = "$$" ] || { ls /proc/$$/task; return 1; }
	read tid tpid tname rest < /proc/$$/task/$$/status
	[ "$tid" = "$$" ] && [ "$tpid" = "$$" ] && [ "$tname" = "$name" ] || { cat /proc/$$/task/$$/status; return 1; }
	sleep 10 &
	kid=$!
	wait_for 10 grep -q "^$kid sleep blocked $$ " /proc/$kid/status
	rc=$?
	cat /proc/$kid/status
	kill $kid
	wait $kid
	# The USB bus's kernel thread, where a controller was found (it
	# publishes /proc/usb): a kernel thread, with a fault count after.
	[ $rc -eq 0 ] && { [ ! -e /proc/usb ] || cat /proc/*/status | grep -q " usb .* kernel [0-9]*$"; }
}
t -t proc,smoke proc_pid proc_pid

# CPU time: the shell's own grows as it computes, its children's once it
# has waited for one that computed; the CPUs' idle time grows across a sleep.
proc_cpu_time() {
	read pid name state ppid pgid sid threads size cpu0 child0 rest < /proc/$$/status
	# The times are in ms, and 2000 turns of the loop take less than one
	# where the guest runs on the host's CPU (CI's x86 boots under KVM,
	# once a syscall no longer left the guest to learn its CPU): rounds of
	# them until both times moved, a bounded number.
	round=0
	while [ $round -lt 500 ]; do
		i=0
		while [ $i -lt 2000 ]; do i=$((i + 1)); done
		sh -c 'i=0; while [ $i -lt 2000 ]; do i=$((i + 1)); done'
		read pid name state ppid pgid sid threads size cpu1 child1 rest < /proc/$$/status
		[ "$cpu1" -gt "$cpu0" ] && [ "$child1" -gt "$child0" ] && break
		round=$((round + 1))
	done
	echo "cpu $cpu0 -> $cpu1, children $child0 -> $child1, after $round more rounds"
	[ "$cpu1" -gt "$cpu0" ] && [ "$child1" -gt "$child0" ] || return 1
	idle0=0
	while read c what ms; do [ "$what" = idle ] && idle0=$((idle0 + ms)); done < /proc/cpu
	sleep 1
	idle1=0
	while read c what ms; do [ "$what" = idle ] && idle1=$((idle1 + ms)); done < /proc/cpu
	echo "idle $idle0 -> $idle1"
	[ "$idle1" -gt "$idle0" ]
}
t -t proc,sched proc_cpu_time proc_cpu_time

# Tickless idle (issue #367): a CPU other than 0 with nothing to run stops
# its 100 Hz tick while it halts, so its halts last far longer than the
# 10 ms a tick would allow. Across a 2 s sleep some CPU other than 0 is
# mostly idle and averages more than 20 ms a halt (one CPU: nothing to do).
idle_stats() {
	while read key sep n; do [ "$key" = idle_halts ] && echo $n; done < /proc/cpuinfo
	while read c what ms; do [ "$what" = idle ] && echo $ms; done < /proc/cpu
}
# The Nth (from 0) of the words after it.
nth() {
	shift $(($1 + 1))
	echo "$1"
}
idle_tickless() {
	s0=$(echo $(idle_stats))
	set -- $s0
	n=$(($# / 2))
	[ $n -gt 1 ] || return 0
	sleep 2
	s1=$(echo $(idle_stats))
	echo "halts per CPU, then idle ms: $s0 -> $s1"
	c=1
	while [ $c -lt $n ]; do
		halts=$(($(nth $c $s1) - $(nth $c $s0)))
		idle=$(($(nth $((n + c)) $s1) - $(nth $((n + c)) $s0)))
		[ $idle -ge 1000 ] && [ $((halts * 20)) -lt $idle ] && return 0
		c=$((c + 1))
	done
	return 1
}
t -t sched idle_tickless idle_tickless

# The console's input interrupts (issue #367): the UART's receive interrupt
# and the keyboard's (PS/2 IRQ 1 through the I/O APIC on x86_64, the
# virtio-input device's elsewhere) are in /proc/interrupts, so nothing
# polls them and CPU 0 idles without its tick too: across a 2 s sleep its
# halts average more than 20 ms (the cursor blink wakes it twice a second).
console_irqs() {
	grep -q ' uart$' /proc/interrupts \
		&& grep -Eq ' (ps2 keyboard|virtio-input)$' /proc/interrupts \
		|| { cat /proc/interrupts; return 1; }
}
t -t sched,console console_irqs console_irqs
idle_cpu0() {
	s0=$(echo $(idle_stats))
	set -- $s0
	n=$(($# / 2))
	sleep 2
	s1=$(echo $(idle_stats))
	halts=$(($(nth 0 $s1) - $(nth 0 $s0)))
	idle=$(($(nth $n $s1) - $(nth $n $s0)))
	echo "CPU 0: $halts halts, $idle ms idle"
	[ $idle -ge 1000 ] && [ $((halts * 20)) -lt $idle ]
}
t -t sched idle_cpu0 idle_cpu0

# A module's character device is a directory: the NIC's `data` is the
# device, its `ctl` names the MAC and whether its interrupt works.
net_ctl() {
	[ -d /dev/net0 ] || return 0
	[ -c /dev/net0/data ] || return 1
	[ "$(ls /dev/net0 | sort | tr '\n' ' ')" = "ctl data " ] || return 1
	grep -q '^mac [0-9a-f:]*$' /dev/net0/ctl || return 1
	grep -q '^irq o' /dev/net0/ctl
}
t -t netfs,virtio_net net_ctl net_ctl

# netd's DHCP lease in /net/ndb: QEMU's, whose DNS server the launcher moves
# to 10.0.2.4 (add_virtio_net); the full mode's lookups go there.
net_lease() {
	[ -d /dev/net0 ] || return 0
	i=0
	while [ ! -s /net/ndb ] && [ $i -lt 10 ]; do
		sleep 1
		i=$((i + 1))
	done
	grep -q '^ip=10\.0\.2\.15 ipmask=255\.255\.255\.0 ipgw=10\.0\.2\.2$' /net/ndb \
		&& grep -q '^	dns=10\.0\.2\.4$' /net/ndb \
		|| { cat /net/ndb; return 1; }
}
t -t netfs,virtio_net net_lease net_lease

# isatty through the libc (the /proc/self/fd link, no ioctl): the shell's
# stdin is the console, its captured stdout a file.
isatty_fds() {
	[ -t 0 ] && ! [ -t 1 ]
}
t -t tty isatty isatty_fds

# CR on the screen goes back to the line's start, as a shell redrawing its
# line needs (oksh on Up or Tab: CR, the prompt, the line). The top row's
# first two 8x8 cells, read back from the framebuffer with the cursor moved
# away (it blinks): "QQ" changes them, "QQ", CR and two spaces leaves them as
# on a cleared screen (with the CR dropped the spaces would land after the
# Qs).
# The console's screen (0) is shown for these checks, tty1's again after.
top_cells() {
	for y in 0 1 2 3 4 5 6 7; do
		dd if=/dev/fb/data bs=64 count=1 skip=$((y * pitch / 64)) 2> /dev/null
	done | cksum
}

console_cells() {
	printf '\033[H\033[J%b\033[10;1H' "$1" > /dev/console/data
	top_cells
}

console_cr() {
	read -r w h depth chan pitch mode < /dev/fb/ctl
	echo 'screen 0' > /dev/console/ctl || return 1
	blank=$(console_cells '')
	qq=$(console_cells 'QQ')
	cr=$(console_cells 'QQ\r  ')
	printf '\033[H\033[J\n' > /dev/console/data
	echo 'screen 1' > /dev/console/ctl
	echo "cleared: $blank; QQ: $qq; QQ, CR, spaces: $cr"
	[ "$qq" != "$blank" ] || { echo "QQ did not reach the screen"; return 1; }
	[ "$cr" = "$blank" ] || { echo "QQ, CR, spaces: the Qs are still there"; return 1; }
}
t -t console,tty console_cr console_cr

# The sequences a full-screen program sends beside its text are never shown,
# and the cursor moves they make land the text where it asks (Claude Code's
# renderer: a character set designation in terminfo's sgr0, a terminal
# version query, a window title, CHA over the cells that did not change).
# Each pattern draws the same top-left two cells as "QQ", or as " Q".
console_escapes() {
	read -r w h depth chan pitch mode < /dev/fb/ctl
	echo 'screen 0' > /dev/console/ctl || return 1
	qq=$(console_cells 'QQ')
	sq=$(console_cells ' Q')
	bad=
	for p in '\033(BQQ' '\033[>0qQQ' '\033]0;title\007QQ' '\033]8;;x\033\\QQ' \
		'\033P+q544e\033\\QQ' '\033[2 qQQ' 'ZZ\033[2GQ\033[1GQ' 'ZQ\033[`Q' \
		'ZQQ\033[1G\033[P'; do
		[ "$(console_cells "$p")" = "$qq" ] || bad="$bad $p"
	done
	for p in 'Q\033[1G\033[@' 'QQ\033[1G\033[X'; do
		[ "$(console_cells "$p")" = "$sq" ] || bad="$bad $p"
	done
	printf '\033[H\033[J\n' > /dev/console/data
	echo 'screen 1' > /dev/console/ctl
	[ -z "$bad" ] || { echo "drawn unlike QQ or \" Q\":$bad"; return 1; }
}
t -t console,tty console_escapes console_escapes

# Inserting and deleting lines moves the rows below the cursor (termcap `al`
# and `dl`: vim opening a line with Enter or `o`), as does reverse index at
# the top (`sr`): the first two cells of the top three rows read back must
# be as if the text were written already moved.
# Each pattern goes to the console in one write (printf to the console
# itself writes line by line), and the rows are read until two reads agree:
# now and then one capture came back without the pattern's last line on
# aarch64 (issue #470).
console_capture() {
	for y in $(seq 0 23); do
		dd if=/dev/fb/data bs=64 count=1 skip=$((y * pitch / 64)) 2> /dev/null
	done | cksum
}

console_rows() {
	printf '\033[H\033[J%b\033[10;1H' "$1" | dd of=/dev/console/data bs=4096 2> /dev/null
	last=$(console_capture)
	for i in 1 2 3 4 5; do
		now=$(console_capture)
		[ "$now" = "$last" ] && break
		last=$now
		sleep 1
	done
	echo "$now"
}

console_lines() {
	read -r w h depth chan pitch mode < /dev/fb/ctl
	echo 'screen 0' > /dev/console/ctl || return 1
	moved=$(console_rows '\r\nA\r\nB')
	il=$(console_rows 'A\r\nB\033[H\033[L')
	ri=$(console_rows 'A\r\nB\033[H\033M')
	dl=$(console_rows 'X\r\nA\r\nB\033[H\033[M')
	up=$(console_rows 'A\r\nB')
	printf '\033[H\033[J\n' > /dev/console/data
	echo 'screen 1' > /dev/console/ctl
	echo "moved: $moved; IL: $il; RI: $ri; DL: $dl; up: $up"
	[ "$il" = "$moved" ] && [ "$ri" = "$moved" ] && [ "$dl" = "$up" ]
}
t -t console,tty console_lines console_lines
t -t console,tty ttys ttys

# Security (docs/security.md). The tests run as root in the admin domain.
# A policy with three more users, alice and bob (passwords alice-pw and
# bob-pw), their homes under /tmp/sec/home and programs under /tmp/sec/bin
# that run untrusted, and carol (carol-pw), whose domain `app` may only
# append to /tmp, is loaded for the tests and put back after them.
SEC=/bin/etc/sec
sec_as() {
	user=$1
	shift
	$SEC as $user -p $user-pw "$@"
}
sec_setup() {
	[ "$($SEC ctx)" = "0 root admin" ] || return 1
	mkdir -p /tmp/sec/home/alice/.ssh /tmp/sec/home/bob /tmp/sec/bin || return 1
	cp /bin/sbase/cat /bin/sbase/cp /bin/etc/sec /tmp/sec/bin/ || return 1
	echo disk-a > /tmp/sec/disk-a && echo disk-b > /tmp/sec/disk-b || return 1
	cat /etc/policy > /tmp/sec/policy || return 1
	for u in alice bob; do
		h=$(printf '%s' "salt$u-pw" | /bin/sbase/sha256sum | cut -d' ' -f1)
		echo "user $u groups: dev domains: shell untrusted password: sha256:salt:$h" >> /tmp/sec/policy
	done
	h=$(printf '%s' "saltcarol-pw" | /bin/sbase/sha256sum | cut -d' ' -f1)
	echo "user carol domains: app login: app password: sha256:salt:$h" >> /tmp/sec/policy
	printf '%s\n' 'label /tmp/sec/home/$u/** home($u)' 'label /tmp/sec/home/$u/.ssh/** secret($u)' \
		'label /tmp/sec/bin/** sys.bin' 'exec /tmp/sec/bin/** -> untrusted' 'domain app:' \
		'    sys.file {read} sys.bin {read exec} sys.lib {read exec} dev.tty(self) {read write}' \
		'    dev.common {read write} proc {read} tmp {read append exec}' >> /tmp/sec/policy
	printf '#!/bin/custom/sh\n/bin/etc/sec ctx\n' > /tmp/sec/bin/ctx.sh
	# Only alice may write her secrets, not even root.
	$SEC load /tmp/sec/policy && echo note > /tmp/sec/home/bob/note \
		&& ! (echo x > /tmp/sec/home/alice/.ssh/key) 2> /dev/null \
		&& sec_as alice /bin/custom/sh -c 'echo secret > /tmp/sec/home/alice/.ssh/key'
}
# A user's processes run as them, in their login domain, once the password
# is right.
sec_users() {
	out=$(sec_as alice $SEC ctx)
	echo "alice: $out"
	[ "$out" = "2 alice shell" ] || return 1
	! $SEC as alice -p wrong $SEC ctx 2> /dev/null
}
# Each user's home is theirs: alice writes hers, bob can neither read nor
# list it nor write there, and her keys are hers too.
sec_homes() {
	sec_as alice /bin/custom/sh -c 'echo hi > /tmp/sec/home/alice/f && cat /tmp/sec/home/alice/.ssh/key' || return 1
	! sec_as bob /bin/sbase/cat /tmp/sec/home/alice/f 2> /dev/null || return 1
	! sec_as bob /bin/sbase/ls /tmp/sec/home/alice > /dev/null 2>&1 || return 1
	! sec_as bob /bin/custom/sh -c 'echo x > /tmp/sec/home/alice/g' 2> /dev/null || return 1
	! sec_as alice /bin/sbase/cat /tmp/sec/home/bob/note 2> /dev/null || return 1
	# stat shows what the caller may do, and the owner from the label.
	l=$(sec_as bob /bin/sbase/ls -l /tmp/sec/home/bob/note)
	echo "bob: $l"
	case $l in -rwx------*bob*) ;; *) return 1 ;; esac
	! sec_as alice /bin/sbase/test -w /etc/policy
}
# A program under /tmp/sec/bin runs untrusted (a script too, whatever its
# interpreter): it reads its user's home and writes nothing there, and its
# user's secrets are out of reach.
sec_untrusted() {
	out=$(sec_as alice /tmp/sec/bin/sec ctx)
	echo "untrusted: $out"
	[ "$out" = "2 alice untrusted" ] || return 1
	out=$(sec_as alice /tmp/sec/bin/ctx.sh)
	echo "script: $out"
	[ "$out" = "2 alice untrusted" ] || return 1
	[ "$(sec_as alice /tmp/sec/bin/cat /tmp/sec/home/alice/f)" = hi ] || return 1
	! sec_as alice /tmp/sec/bin/cp /tmp/sec/home/alice/f /tmp/sec/home/alice/h 2> /dev/null || return 1
	! sec_as alice /tmp/sec/bin/cat /tmp/sec/home/alice/.ssh/key 2> /dev/null
}
# A rename takes a directory's files along, to names the label rules may
# read differently: it needs `remove` on each and `create` where they go.
# Root may not move alice's home out of /tmp/sec/home (her keys would be
# `tmp`), alice may not move /tmp/sec/home itself (bob's files would be
# hers), nor a file into bob's home in place of his; alice moves her own
# directory, root moves bob's home to another user's name (its label stays
# a home) and back.
sec_rename() {
	mkdir -p /tmp/sec/home/alice/d && echo in-d > /tmp/sec/home/alice/d/f || return 1
	! /bin/sbase/mv /tmp/sec/home/alice /tmp/sec/stolen 2> /dev/null || { echo "ESCALATION: root moved alice's home"; return 1; }
	! sec_as alice /bin/sbase/mv /tmp/sec/home /tmp/sec/h2 2> /dev/null \
		|| { echo "ESCALATION: alice moved /tmp/sec/home"; return 1; }
	! sec_as alice /bin/custom/sh -c 'echo mine > /tmp/sec/home/alice/m && /bin/sbase/mv /tmp/sec/home/alice/m /tmp/sec/home/bob/note' 2> /dev/null \
		|| return 1
	[ "$(cat /tmp/sec/home/bob/note)" = note ] || return 1
	[ "$(sec_as alice /bin/sbase/cat /tmp/sec/home/alice/.ssh/key)" = secret ] && [ ! -e /tmp/sec/stolen ] || return 1
	sec_as alice /bin/sbase/mv /tmp/sec/home/alice/d /tmp/sec/home/alice/e \
		&& [ "$(sec_as alice /bin/sbase/cat /tmp/sec/home/alice/e/f)" = in-d ] || return 1
	/bin/sbase/mv /tmp/sec/home/bob /tmp/sec/home/bob2 && /bin/sbase/mv /tmp/sec/home/bob2 /tmp/sec/home/bob \
		&& [ "$(sec_as bob /bin/sbase/cat /tmp/sec/home/bob/note)" = note ]
}
# An `append` grant without `write` (carol on /tmp): the file opens with
# O_APPEND and the fd adds to the end only, whatever pwrite's offset, and
# does not truncate (fileio_smoke.c, `append`).
sec_append() {
	printf 'line1\n' > /tmp/sec/app.txt || return 1
	[ "$(sec_as carol $SEC ctx)" = "4 carol app" ] || return 1
	sec_as carol /bin/etc/fileio_smoke append /tmp/sec/app.txt || return 1
	[ "$(cat /tmp/sec/app.txt)" = "line1
PW" ]
}
# `login: none`: system is nobody's to enter, not even from a domain with
# kernel.users write (admin); root, with no password, is.
sec_nologin() {
	! $SEC as system $SEC ctx 2> /dev/null || { echo "ESCALATION: system entered"; return 1; }
	[ "$($SEC as root $SEC ctx)" = "0 root admin" ]
}
# A mount or bind changes the tree for every process: it needs `write` on
# kernel.mounts, which `tmp {all}` does not give. alice cannot bind her
# home over /tmp (where a later root write would land in her files, run as
# packages), and the bind does not take: /tmp/sec is still there after.
# (A bind cannot be removed until reboot, so the test makes none.)
sec_mount() {
	! sec_as alice /bin/custom/mount /tmp/sec/home/alice /tmp bind 2> /dev/null \
		|| { echo "ESCALATION: alice bound over /tmp"; return 1; }
	[ -f /tmp/sec/policy ] || { echo "ESCALATION: alice's bind over /tmp took effect"; return 1; }
	! sec_as alice /bin/custom/umount /tmp 2> /dev/null || { echo "ESCALATION: alice unmounted /tmp"; return 1; }
	return 0
}
# A network conversation is its maker's: alice reads the status and data of
# her own TCP and unix conversations, bob cannot see them at all (the bytes
# of another user's connection are not his to read). The console keyboard
# is the administrator's (`dev`), not every terminal user's.
# Tagged netfs too, so a netd change selects it without the other sec
# tests: it loads the policy of the sec tests itself then, and puts the
# default back after.
sec_net() {
	own=
	[ -f /tmp/sec/policy ] || { sec_setup || return 1; own=1; }
	sec_net_checks
	rc=$?
	[ -z "$own" ] || sec_restore
	return $rc
}
sec_net_checks() {
	# A conversation lives while an fd holds it: a shell of alice's opens
	# one of each, names them in /tmp/sec-net, and holds them until that
	# file goes.
	rm -f /tmp/sec-net /tmp/sec-net.new
	sec_as alice /bin/custom/sh -c 'exec 3<> /net/tcp/clone 4<> /net/unix/clone || exit 1
		{ /bin/sbase/readlink /proc/self/fd/3; /bin/sbase/readlink /proc/self/fd/4; } > /tmp/sec-net.new
		/bin/sbase/mv /tmp/sec-net.new /tmp/sec-net
		while [ -e /tmp/sec-net ]; do /bin/sbase/sleep 1; done' &
	holder=$!
	i=0
	while [ ! -s /tmp/sec-net ] && [ $i -lt 30 ]; do
		sleep 1
		i=$((i + 1))
	done
	sec_net_peek && sec_net_held
	rc=$?
	rm -f /tmp/sec-net
	wait $holder
	return $rc
}
sec_net_peek() {
	t=$(sed -n 1p /tmp/sec-net)
	u=$(sed -n 2p /tmp/sec-net)
	echo "alice's: $t $u"
	t=${t%/data}
	u=${u%/data}
	case $t in /net/tcp/*) ;; *) return 1 ;; esac
	case $u in /net/unix/*) ;; *) return 1 ;; esac
	sec_as alice /bin/sbase/cat $t/status > /dev/null || return 1
	! sec_as bob /bin/sbase/cat $t/status 2> /dev/null || { echo "LEAK: bob read alice's $t"; return 1; }
	! sec_as bob /bin/sbase/cat $t/data 2> /dev/null || { echo "LEAK: bob read alice's $t data"; return 1; }
	[ "$(sec_as alice /bin/sbase/cat $u/status)" = open ] || return 1
	! sec_as bob /bin/sbase/cat $u/status 2> /dev/null || { echo "LEAK: bob read alice's $u"; return 1; }
	! sec_as bob /bin/sbase/cat $u/data 2> /dev/null || { echo "LEAK: bob read alice's $u data"; return 1; }
	! sec_as alice /bin/sbase/cat /dev/console/kbd > /dev/null 2>&1 || { echo "LEAK: alice opened the keyboard"; return 1; }
	return 0
}
# Nor through an fd that was open before: a process that becomes bob reads
# nothing from a connection made before it did (loopback_smoke.c).
sec_net_held() {
	/bin/etc/loopback_smoke owner bob bob-pw > /tmp/sec-net.held 2>&1 || { cat /tmp/sec-net.held; rm -f /tmp/sec-net.held; return 1; }
	rm -f /tmp/sec-net.held
}
# A terminal is its session's user's (issue #442): alice opens neither
# this session's (root's, ttyS0) nor a getty's (system's, tty1) nor one no
# session holds (tty9), nor the console, and `ls -l` names a terminal's
# user. A pty she makes is hers, not bob's, until a session that enters
# bob claims it. A kernel terminal hangs up when it changes hands: what
# alice leaves running on tty8 after her session ends no longer reaches
# it (pty_smoke.c).
sec_tty() {
	for f in /dev/ttyS0/data /dev/ttyS0/ctl /dev/tty1/data /dev/tty1/ctl /dev/tty9/data /dev/console/data; do
		! sec_as alice /bin/custom/sh -c ": <> $f" 2> /dev/null || { echo "LEAK: alice opened $f"; return 1; }
	done
	l=$(/bin/sbase/ls -l /dev/tty1/data)
	echo "tty1: $l"
	case $l in *system*) ;; *) return 1 ;; esac
	sec_as alice /bin/etc/pty_smoke 7 bob bob-pw || return 1
	/bin/etc/pty_smoke 8 /dev/tty8/data alice alice-pw
}
# Signals: a user's processes, not another user's (init is system's).
sec_signal() {
	sec_as alice /bin/custom/sh -c '/bin/sbase/kill -0 $$' || return 1
	! sec_as alice /bin/sbase/kill -0 1 2> /dev/null
}
# A signal authorized for one of alice's processes does not follow the
# number to what takes the slot after it (kernel/src/task/signals.rs,
# `SignalTarget`): alice's senders signal a process of hers while it ends,
# bob's next takes its slot, and once the senders are gone (each kill they
# were in the middle of done with) bob's is still there. The window is a
# few instructions wide and needs another CPU to free and fill the slot
# meanwhile, so a pass says little of a kernel without the check; a
# failure says it all.
#
# Every process here is started as itself (`$!` its own pid: `sec_as ... &`
# would be a subshell of root's with the program as its child, which a kill
# of `$!` leaves running), and none outlives the test.
sec_slot_stop() {
	for ssr_pid in "$@"; do kill -9 $ssr_pid 2> /dev/null; done
	for ssr_pid in "$@"; do wait $ssr_pid 2> /dev/null; done
	return 0
}
sec_signal_slot_reuse() {
	ssr_round=0
	while [ $ssr_round -lt 8 ]; do
		# SIGUSR1 ignored before it becomes alice's (kept across the execs):
		# the senders' signals, allowed, are dropped and it lives on.
		/bin/custom/sh -c "trap '' USR1; exec $SEC as alice -p alice-pw /bin/sbase/sleep 30" &
		ssr_target=$!
		ssr_try=0
		until sec_as alice /bin/sbase/kill -0 $ssr_target 2> /dev/null; do
			ssr_try=$((ssr_try + 1))
			[ $ssr_try -lt 20 ] || { sec_slot_stop $ssr_target; echo "the target never became alice's"; return 1; }
		done
		ssr_senders=
		ssr_n=0
		while [ $ssr_n -lt 3 ]; do
			$SEC as alice -p alice-pw /bin/custom/sh -c "while :; do kill -USR1 $ssr_target 2> /dev/null; done" &
			ssr_senders="$ssr_senders $!"
			ssr_n=$((ssr_n + 1))
		done
		kill $ssr_target
		wait $ssr_target 2> /dev/null
		# The lowest free slot is the next taken: the target's, once its
		# exit is collected and unless one below it came free meanwhile.
		# A process of bob's that took another keeps it until bob has the
		# target's.
		ssr_others=
		while :; do
			$SEC as bob -p bob-pw /bin/sbase/sleep 30 &
			ssr_bob=$!
			[ $ssr_bob != $ssr_target ] || break
			ssr_others="$ssr_others $ssr_bob"
			ssr_n=$((ssr_n + 1))
			[ $ssr_n -lt 20 ] || {
				sec_slot_stop $ssr_senders $ssr_others
				echo "slot $ssr_target was not taken again:$ssr_others"
				return 1
			}
		done
		sec_slot_stop $ssr_others
		sec_slot_stop $ssr_senders
		if ! kill -0 $ssr_bob 2> /dev/null; then
			wait $ssr_bob 2> /dev/null
			echo "alice's signal for the process that was in slot $ssr_bob ended bob's there"
			return 1
		fi
		sec_slot_stop $ssr_bob
		ssr_round=$((ssr_round + 1))
	done
}
# Taking the system down needs `write` on kernel.power (docs/power.md):
# alice is refused (the program's status 1), whatever the name it runs
# under.
sec_power() {
	for cmd in poweroff reboot halt; do
		sec_as alice /bin/custom/$cmd
		status=$?
		echo "$cmd: $status"
		[ $status -eq 1 ] || return 1
	done
}
# Namespaces: a program sees only what it is given. Given disk-a (read
# only) as /tmp/sec/a, it reads that and not disk-b, and writes nothing; /
# lists only what is bound. An open fd it is handed is a deliberate grant.
# With the whole tree bound, a file bound into a directory of it is listed
# with the directory's own files (run-myos's apps, docs/packages.md).
# Of several names bound to one program, /proc/self/exe is the one run.
sec_ns() {
	ns="$SEC ns /bin:read,exec /tmp/sec/a=/tmp/sec/disk-a:read --"
	[ "$($ns /bin/sbase/cat /tmp/sec/a)" = disk-a ] || return 1
	! $ns /bin/sbase/cat /tmp/sec/disk-b 2> /dev/null || return 1
	! $ns /bin/custom/sh -c 'echo x > /tmp/sec/a' 2> /dev/null || return 1
	out=$($ns /bin/sbase/ls / | tr '\n' ' ')
	echo "ls /: $out"
	[ "$out" = "bin tmp " ] || return 1
	[ "$($ns /bin/sbase/cat < /tmp/sec/disk-b)" = disk-b ] || return 1
	out=$($SEC ns / /bin/sbase/nsbound=/tmp/sec/disk-a -- /bin/sbase/ls /bin/sbase)
	echo "$out" | grep -qx nsbound && echo "$out" | grep -qx cat || { echo "ls /bin/sbase: $out"; return 1; }
	[ "$($SEC ns / /bin/sbase/nsbound=/tmp/sec/disk-a -- /bin/sbase/cat /bin/sbase/nsbound)" = disk-a ] || return 1
	rl=/bin/sbase/readlink:read,exec
	for d in x y z; do
		exe=$($SEC ns /proc:read /x/readlink=$rl /y/readlink=$rl /z/readlink=$rl -- /$d/readlink /proc/self/exe)
		[ "$exe" = /$d/readlink ] || { echo "/$d/readlink: /proc/self/exe is $exe"; return 1; }
	done
}
# A namespace made inside another shows what its maker sees there (issue
# #759: `run-myos` from a `run-myos` session lost the session's apps, and
# fontconfig its font directory). Inside a view of the whole tree with a
# directory and a file bound into it, `sec ns /` keeps both, and a file
# bound into the outer directory leaves it a directory; the outer bindings
# follow their directory to another name; a deeper line of the inner
# namespace covers an outer binding. Inside a view of two bindings, `/`
# (made up there) can be the source, the rights stay the outer ones and
# what the outer view lacks cannot be bound; a made-up source put over a
# directory of the inner view replaces it, the files it had not showing
# through. And a file bound where the tree has no directory is under
# made-up ones, which list it, no more.
sec_ns_nested() {
	mkdir -p /tmp/sec/app/sub /tmp/sec/other && echo app > /tmp/sec/app/sub/f && echo other > /tmp/sec/other/g || return 1
	outer="$SEC ns / /lib/nsapp=/tmp/sec/app /bin/sbase/nsbound=/tmp/sec/disk-a --"
	out=$($outer $SEC ns / -- /bin/custom/sh -c \
		'[ -d /lib/nsapp ] && /bin/sbase/cat /lib/nsapp/sub/f /bin/sbase/nsbound && /bin/sbase/ls /lib/nsapp' 2>&1 | tr '\n' ' ')
	[ "$out" = "app disk-a sub " ] || { echo "sec ns / inside: $out"; return 1; }
	out=$($outer $SEC ns / /lib/nsapp/sub/f2=/tmp/sec/disk-b -- /bin/custom/sh -c \
		'[ -d /lib/nsapp ] && [ -d /lib/nsapp/sub ] && /bin/sbase/cat /lib/nsapp/sub/f /lib/nsapp/sub/f2 && /bin/sbase/ls /lib/nsapp/sub' 2>&1 | tr '\n' ' ')
	[ "$out" = "app disk-b f f2 " ] || { echo "a file bound into the outer directory: $out"; return 1; }
	out=$($outer $SEC ns /bin /x=/lib -- /bin/sbase/cat /x/nsapp/sub/f /bin/sbase/nsbound 2>&1 | tr '\n' ' ')
	[ "$out" = "app disk-a " ] || { echo "the outer bindings at another name: $out"; return 1; }
	out=$($outer $SEC ns / /lib/nsapp=/tmp/sec/other -- /bin/sbase/ls /lib/nsapp 2>&1 | tr '\n' ' ')
	[ "$out" = "g " ] || { echo "a line over an outer binding: $out"; return 1; }
	outer="$SEC ns /bin:read,exec /tmp/sec/a=/tmp/sec/disk-a:read --"
	out=$($outer $SEC ns / -- /bin/custom/sh -c '/bin/sbase/ls / && /bin/sbase/cat /tmp/sec/a' 2>&1 | tr '\n' ' ')
	[ "$out" = "bin tmp disk-a " ] || { echo "a made-up source: $out"; return 1; }
	[ "$($outer $SEC ns /bin /t=/tmp -- /bin/sbase/cat /t/sec/a)" = disk-a ] || return 1
	! $outer $SEC ns / -- /bin/custom/sh -c 'echo x > /tmp/sec/a' 2> /dev/null || return 1
	! $outer $SEC ns /bin /tmp/sec/disk-b -- /bin/sbase/cat /tmp/sec/disk-b 2> /dev/null || return 1
	[ "$(cat /tmp/sec/disk-a)" = disk-a ] || return 1
	[ -e /bin/std/hello ] || return 1
	outer="$SEC ns /bin:read,exec /v/only=/tmp/sec/disk-a:read --"
	out=$($outer $SEC ns /bin /bin/std=/v -- /bin/custom/sh -c \
		'/bin/sbase/ls /bin/std; /bin/sbase/cat /bin/std/only; [ -e /bin/std/hello ] || echo hidden; /bin/sbase/ls /bin | /bin/sbase/grep -x std' 2>&1 | tr '\n' ' ')
	[ "$out" = "only disk-a hidden std " ] || { echo "a made-up source over a directory: $out"; return 1; }
	out=$($SEC ns / /nsmade/deep/f=/tmp/sec/disk-a -- /bin/custom/sh -c \
		'/bin/sbase/ls -ld /nsmade/deep; /bin/sbase/ls /nsmade /nsmade/deep; /bin/sbase/cat /nsmade/deep/f; /bin/sbase/mkdir /nsmade/deep/d 2> /dev/null || echo refused' 2>&1 | tr '\n' ' ')
	case $out in
	"dr-x"*" /nsmade/deep /nsmade: deep  /nsmade/deep: f disk-a refused ") ;;
	*) echo "made-up directories: $out"; return 1 ;;
	esac
	$SEC ns / /nsmade/deep/f=/tmp/sec/disk-a -- /bin/sbase/ls / | grep -qx nsmade
}
# The limit on the directories a namespace makes up (docs/security.md),
# the ones it finds missing above a binding included: 1024 are taken and
# carried into a namespace made inside, 1025 refused (at_smoke.c, which
# calls myos_ns itself: sec takes no path that long).
sec_ns_max() {
	/bin/etc/at_smoke nsmax
}
# A directory fd is a capability: a program handed one its namespace
# cannot name works beneath it with the rights it was opened with (all of
# them, or read only), and never above it (user/c/at_smoke.c).
sec_cap() {
	mkdir -p /tmp/sec/cap/sub && echo in > /tmp/sec/cap/f || return 1
	$SEC ns /bin:read,exec -- /bin/etc/at_smoke cap 3< /tmp/sec/cap || return 1
	$SEC ns /bin:read,exec /tmp/sec/cap:read -- /bin/custom/sh -c \
		"$SEC ns /bin:read,exec -- /bin/etc/at_smoke capro 3< /tmp/sec/cap"
}
# A Linux program is held to the same policy (the layer's file calls): it
# sees alice's file as her, not bob's. Tagged linux too, so a Linux layer
# change selects it without the other sec tests: it loads their policy
# and writes alice's file itself then, and puts the default back after,
# as sec_net does.
sec_linux() {
	own=
	[ -f /tmp/sec/policy ] || {
		sec_setup && sec_as alice /bin/custom/sh -c 'echo hi > /tmp/sec/home/alice/f' || return 1
		own=1
	}
	rc=0
	sec_as alice linux /bin/linux/linux-smoke mtime /tmp/sec/home/alice/f || rc=1
	! sec_as alice linux /bin/linux/linux-smoke mtime /tmp/sec/home/bob/note || rc=1
	[ -z "$own" ] || sec_restore
	return $rc
}
# The policy as it was: the users' processes are gone, alice and bob too.
sec_restore() {
	$SEC load /etc/policy && [ "$($SEC ctx)" = "0 root admin" ] && /bin/sbase/rm -r /tmp/sec
}
# alice knows only her own password; she must not become another user (bob
# needs his password; root is passwordless but only a domain with
# kernel.users write may enter it; system has `login: none`), nor load a
# policy.
sec_escalate() {
	for spec in "bob -p wrong" "bob -p alice-pw" "root" "system"; do
		out=$(sec_as alice $SEC as $spec $SEC ctx 2> /dev/null)
		echo "alice -> $spec: ${out:-refused}"
		case $out in
		""|*alice*) ;;
		*) echo "ESCALATION: alice became [$out]"; return 1 ;;
		esac
	done
	if sec_as alice $SEC load /tmp/sec/policy 2> /dev/null; then
		echo "ESCALATION: alice loaded a policy"; return 1
	fi
	return 0
}
# A domain written `*(self) {read}` grants read on the caller's OWN files
# only, never another user's (regression: the `*` kind must not stand in for
# the owner match).
sec_wildcard() {
	cat /tmp/sec/policy > /tmp/sec/wpolicy || return 1
	h=$(printf '%s' "saltprobe-pw" | /bin/sbase/sha256sum | cut -d' ' -f1)
	printf '%s
' "user probe groups: dev domains: probe login: probe password: sha256:salt:$h" 		'domain probe:' '    *(self) {read} sys.bin {read exec} sys.lib {read exec} dev.tty(self) {read write} dev.common {read write} proc {read}' 		>> /tmp/sec/wpolicy || return 1
	$SEC load /tmp/sec/wpolicy || return 1
	mkdir -p /tmp/sec/home/probe && echo pf > /tmp/sec/home/probe/pf || return 1
	# Own file: allowed. Alice's file: must be denied.
	[ "$($SEC as probe -p probe-pw /bin/sbase/cat /tmp/sec/home/probe/pf 2>/dev/null)" = pf ] || return 1
	if $SEC as probe -p probe-pw /bin/sbase/cat /tmp/sec/home/alice/f 2>/dev/null | grep -q hi; then
		echo "ESCALATION: probe (*(self)) read alice's file"; $SEC load /tmp/sec/policy; return 1
	fi
	$SEC load /tmp/sec/policy
}
t -t sec sec_setup sec_setup
t -t sec sec_users sec_users
t -t sec sec_homes sec_homes
t -t sec sec_untrusted sec_untrusted
t -t sec sec_rename sec_rename
t -t sec sec_append sec_append
t -t sec sec_nologin sec_nologin
t -t sec sec_mount sec_mount
t -t sec,netfs sec_net sec_net
t -t sec sec_tty sec_tty
t -t sec sec_signal sec_signal
t -t sec,signal sec_signal_slot_reuse sec_signal_slot_reuse
t -t sec sec_escalate sec_escalate
t -t sec sec_wildcard sec_wildcard
t -t sec sec_power sec_power
t -t sec sec_ns sec_ns
t -t sec sec_ns_nested sec_ns_nested
t -t sec sec_ns_max sec_ns_max
t -t sec sec_cap sec_cap
if grep -q "^linux$" /proc/modules && [ -x /bin/linux/linux-smoke ]; then
	t -t sec,linux sec_linux sec_linux
fi
t -t sec sec_restore sec_restore

linux_loaded() {
	grep -q "^linux$" /proc/modules
}
lx_smoke() {
	capture $OUT/linux-smoke.log linux /bin/linux/linux-smoke
	cat $OUT/linux-smoke.log
	contains "LINUX-SMOKE OK" $OUT/linux-smoke.log
}
lx_dyn() {
	capture $OUT/linux-dyn.log linux /bin/linux/linux-dyn
	cat $OUT/linux-dyn.log
	contains "LINUX-DYN OK" $OUT/linux-dyn.log
}
# The same two linked as non-PIE (ET_EXEC) programs, as gcc links them
# by default (0x400000; riscv64 0x10000): loaded at their link address,
# low in the user window (docs/linux-compat.md, Limits).
lx_nopie() {
	capture $OUT/linux-nopie.log linux /bin/linux/linux-nopie
	cat $OUT/linux-nopie.log
	contains "LINUX-SMOKE OK" $OUT/linux-nopie.log || return 1
	capture $OUT/linux-dyn-nopie.log linux /bin/linux/linux-dyn-nopie
	cat $OUT/linux-dyn-nopie.log
	contains "LINUX-DYN OK" $OUT/linux-dyn-nopie.log
}
# SIGPIPE for a Linux program (docs/signals.md): a write to a pipe whose
# reader closed ends the writer, or is EPIPE with the handler run; a
# stream socket's closed peer is EPIPE without the signal under
# MSG_NOSIGNAL and with it on a plain write.
lx_sigpipe() {
	capture $OUT/lx-sigpipe.log linux /bin/linux/linux-smoke sigpipe
	cat $OUT/lx-sigpipe.log
	contains "LINUX-SIGPIPE OK" $OUT/lx-sigpipe.log
}
# The vDSO (docs/linux-compat.md, "vDSO"): AT_SYSINFO_EHDR names it, its
# monotonic time and the syscall's interleave in order, and a thousand
# reads of it make no syscall (counted in the trace, which it turns on).
lx_vdso() {
	capture $OUT/lx-vdso.log linux /bin/linux/linux-smoke vdso
	cat $OUT/lx-vdso.log
	contains "LINUX-VDSO OK" $OUT/lx-vdso.log
}
# AF_UNIX between the layers (docs/sockets-unix.md): a Linux client
# connects to a native server by the name it listens under in /net/unix,
# as an Alpine X client reaches the X server's /tmp/.X11-unix/X0, and gets
# its bytes echoed.
# IPv6 datagrams between Linux sockets: [::1], and dual stack from AF_INET.
lx_inet6() {
	capture $OUT/lx-inet6.log linux /bin/linux/linux-smoke inet6
	cat $OUT/lx-inet6.log
	contains "LINUX-INET6 OK" $OUT/lx-inet6.log
}
# TCP servers in Linux programs (issue #415): a listener on a port netd
# picks, its connections accepted after epoll and after poll, set up as
# Bun's HTTP server does (Claude Code's sign-in listener); in a root too,
# whose /net is the launcher's bind.
lx_tcp() {
	capture $OUT/lx-tcp.log linux /bin/linux/linux-smoke tcp
	mkdir -p /tmp/lxroot && cp /bin/linux/linux-smoke /tmp/lxroot/ || return 1
	capture $OUT/lx-tcp-root.log linux --root /tmp/lxroot /linux-smoke tcp
	cat $OUT/lx-tcp.log $OUT/lx-tcp-root.log
	contains "LINUX-TCP OK" $OUT/lx-tcp.log && contains "LINUX-TCP OK" $OUT/lx-tcp-root.log
}
# Execs under the Linux layer must not grow the heap either (its execve
# copies the strings once more, and a dynamically linked program's headers
# went with them): 100 execs of the smoke by itself, with the big strings
# in its environment.
lx_exec_no_heap_leak() {
	heap_verdict linux-exec 100 512 'linux /bin/linux/linux-smoke exec 1 $HEAP_BIG > /dev/null 2>&1'
}
lx_unix() {
	/bin/etc/unix_smoke echo /tmp/.lx-unix > $OUT/lx-unix-server.log 2>&1 &
	spid=$!
	capture $OUT/lx-unix.log linux /bin/linux/linux-smoke unix /tmp/.lx-unix
	# A client that never connected leaves the server in accept.
	contains "LINUX-UNIX OK" $OUT/lx-unix.log || kill $spid 2>/dev/null
	wait $spid
	status=$?
	cat $OUT/lx-unix.log $OUT/lx-unix-server.log
	[ $status = 0 ] && contains "LINUX-UNIX OK" $OUT/lx-unix.log
}
# The event fds from a chroot (how Alpine's programs run, docs/events.md):
# the launcher binds the system's /dev into the root, and
# /dev/wait/N/data opened there must still be a wait set, not a plain file.
lx_evfd_root() {
	mkdir -p /tmp/lxroot && cp /bin/linux/linux-smoke /tmp/lxroot/ || return 1
	capture $OUT/lx-evfd-root.log linux --root /tmp/lxroot /linux-smoke evfd
	cat $OUT/lx-evfd-root.log
	contains "LINUX-EVFD OK" $OUT/lx-evfd-root.log
}
# musl's resolver from a root (Alpine's programs) whose resolv.conf names
# a dead address first and the system's nameserver second: it asks both
# at once from one socket and takes the answer from whichever (the layer's
# recvfrom reports each datagram's sender; the smoke checks that too). The
# dead one goes first because QEMU's user network keeps one host socket
# per guest source port, with the last destination sent to as its peer,
# and turns a DNS answer's source back into the virtual nameserver only
# while that peer is it: listed second, the dead server made the answers
# arrive from the real server's address, which musl ignores.
lx_dns_root() {
	mkdir -p /tmp/lxroot/etc && cp /bin/linux/linux-smoke /tmp/lxroot/ || return 1
	ns=$(sed -n 's/^[[:space:]]*dns=//p' /net/ndb | head -1)
	[ -n "$ns" ] || return 1
	printf 'nameserver 192.0.2.1\nnameserver %s\noptions timeout:10 attempts:3\n' "$ns" > /tmp/lxroot/etc/resolv.conf
	capture $OUT/lx-dns-root.log linux --root /tmp/lxroot /linux-smoke dns "$ns" 192.0.2.1
	cat $OUT/lx-dns-root.log
	contains "LINUX-DNS OK" $OUT/lx-dns-root.log && return 0
	# What the smoke's probes do not say: the system's resolver, and musl
	# without the dead server, right after.
	cat /net/ndb
	dns github.com
	printf 'nameserver %s\n' "$ns" > /tmp/lxroot/etc/resolv.conf
	linux --root /tmp/lxroot /linux-smoke dns "$ns" 192.0.2.1
	return 1
}
# A terminal as fd 0 the way a login shell's child gets it, opened by the
# shell, not by the program (tty9: nothing is typed on it here): ttyname
# finds it, and with no input poll, select and epoll wait and a
# nonblocking read is EAGAIN (Bun read the keys of a tty that poll called
# ready with a read that blocked: Claude Code's keys came minutes late).
# Plain and from a root, where /dev and /proc are binds.
lx_tty() {
	capture $OUT/lx-tty.log linux /bin/linux/linux-smoke tty < /dev/tty9/data
	cat $OUT/lx-tty.log
	contains "LINUX-TTY OK" $OUT/lx-tty.log || return 1
	mkdir -p /tmp/lxroot && cp /bin/linux/linux-smoke /tmp/lxroot/ || return 1
	capture $OUT/lx-tty-root.log linux --root /tmp/lxroot /linux-smoke tty < /dev/tty9/data
	cat $OUT/lx-tty-root.log
	contains "LINUX-TTY OK" $OUT/lx-tty-root.log
}
# A write or truncate past tmpfs's 128 MiB file cap under the Linux layer
# is EFBIG, as on Linux (the layer reported EBADF, which sent npm's
# TAR_ENTRY_ERROR looking for a closed fd; issue #725). Natively it is
# fileio_smoke's check (user/c/test.sh).
lx_efbig() {
	capture $OUT/lx-efbig.log linux /bin/linux/linux-smoke efbig /tmp/lx-big
	cat $OUT/lx-efbig.log
	contains "LINUX-EFBIG OK" $OUT/lx-efbig.log
}
# What the layer answers from the kernel's own files, asked from a root
# (sysinfo's memory, the CPU count, uname's host name): read through the
# root's /proc, the launcher's bind. By the kernel path they were refused
# there (the namespace confines the layer's reads too), and sysinfo
# reported no memory: Bun's JavaScriptCore took a heap budget of 0 bytes
# and collected on every allocation; Claude Code's keys lagged minutes.
lx_sysinfo_root() {
	mkdir -p /tmp/lxroot && cp /bin/linux/linux-smoke /tmp/lxroot/ || return 1
	capture $OUT/lx-sysinfo-root.log linux --root /tmp/lxroot /linux-smoke sysinfo
	cat $OUT/lx-sysinfo-root.log
	contains "LINUX-SYSINFO OK" $OUT/lx-sysinfo-root.log
}
# getcwd in a root under a bind (/mnt is /tmp/mnt bound over it): the
# kernel finds the cwd where it is stored, /tmp/mnt/..., and still names
# it in the root's terms (Python's venv and busybox's pwd loop on a
# getcwd that fails).
lx_cwd_bind() {
	mkdir -p /mnt/lxroot && cp /bin/linux/linux-smoke /mnt/lxroot/ || return 1
	capture $OUT/lx-cwd.log linux --root /mnt/lxroot /linux-smoke cwd
	cat $OUT/lx-cwd.log
	contains "LINUX-CWD OK" $OUT/lx-cwd.log
}
# The layer's trace switch (docs/linux-compat.md, Debugging): on, a call
# it does not implement still gets ENOSYS (and is reported on the console);
# at 2 the call is kept with its answer; off again; anything else refused.
lx_trace() {
	echo 1 > /proc/linux_trace && [ "$(cat /proc/linux_trace)" = 1 ] || return 1
	linux /bin/linux/linux-smoke enosys
	rc=$?
	[ $rc = 0 ] || return 1
	# Level 2 keeps each thread's last calls, published by the next write.
	echo 2 > /proc/linux_trace && linux /bin/linux/linux-smoke enosys || return 1
	echo 2 > /proc/linux_trace
	grep -q '^  4000 (0x1, 0x2, 0x3, 0x[0-9a-f]*) = -38$' /proc/linux_trace
	rc=$?
	echo 0 > /proc/linux_trace
	[ $rc = 0 ] && [ "$(cat /proc/linux_trace)" = 0 ] || return 1
	if echo maybe > /proc/linux_trace 2>/dev/null; then
		echo "/proc/linux_trace took 'maybe'"
		return 1
	fi
}
# The page cache (kernel/src/fs/pagecache.rs): the libraries one run maps
# serve the next (PageCacheKiB), and one rewritten in between is read as it
# is now. libsmoke2.so overwritten with libsmoke.so has no smoke2_name for
# linux-dyn's dlopen; put back, it has again.
lx_pagecache() {
	mkdir -p /tmp/pc && cp /lib/libsmoke.so /lib/libsmoke2.so /tmp/pc || return 1
	LD_LIBRARY_PATH=/tmp/pc linux /bin/linux/linux-dyn || return 1
	grep "^PageCacheKiB: [1-9]" /proc/meminfo || return 1
	cp /tmp/pc/libsmoke.so /tmp/pc/libsmoke2.so
	if LD_LIBRARY_PATH=/tmp/pc linux /bin/linux/linux-dyn; then
		echo "the rewritten libsmoke2.so was not seen"
		return 1
	fi
	cp /lib/libsmoke2.so /tmp/pc/libsmoke2.so
	LD_LIBRARY_PATH=/tmp/pc linux /bin/linux/linux-dyn && rm -r /tmp/pc
}
# A real Alpine package, downloaded at run time (jq + oniguruma + musl) by
# get-alpine (a package, installed by the full list like the others): it
# bootstraps apk in the default root, /data/alpine on the boot disk's data
# partition (mounted at /data), and apk installs jq there. Run chrooted in
# that root, jq counts the binds of /dev, /proc and /net into the root it
# sees in /proc/mounts (3, doubled).
lx_alpine() {
	grep -q ' /data ' /proc/mounts || { echo "no /data"; return 1; }
	run-myos get-alpine jq || return 1
	grep -q '^P:jq$' /data/alpine/lib/apk/db/installed || { ls -a /data/alpine; cat /data/alpine/etc/apk/world; return 1; }
	out=$(linux --root /data/alpine jq -Rrn '[inputs|select(test("/data/alpine/"))]|"ALPINE-JQ \(length*2)"' /proc/mounts)
	echo "$out"
	[ "$out" = "ALPINE-JQ 6" ]
}
# The Alpine disk the launcher prepares on the host (linux-compat/
# alpine-disks.sh: the roots of rustc, Python and an X client, from
# get-alpine -n, without their install scripts; /dev/nvme2n1/data, its
# writes dropped with the boot), mounted once at /tmp/alpine for the
# tests below: installing a toolchain in the emulated guest takes hours,
# Python ten minutes, mounting them seconds.
alpine_disk() {
	grep -q ' /tmp/alpine ' /proc/mounts && return 0
	mkdir -p /tmp/alpine && mount /dev/nvme2n1/data /tmp/alpine ext2 || return 1
	# get-alpine wrote the roots' resolv.conf on the host, for the host:
	# this system's resolver (the lease's dns= lines of /net/ndb, QEMU's
	# user network's when it names none), as it writes it in the guest.
	for r in /tmp/alpine/*/; do
		sed -n 's/^[[:space:]]*dns=/nameserver /p' /net/ndb > $r/etc/resolv.conf
		[ -s $r/etc/resolv.conf ] || echo "nameserver 10.0.2.3" > $r/etc/resolv.conf
	done
}
# Python (python3 and its 19 dependencies, ~45 MB) from the disk: the
# standard library, and the json and sqlite3 C extension modules.
lx_python() {
	alpine_disk || return 1
	out=$(linux --root /tmp/alpine/python python3 -c 'import json,sqlite3;print("PYTHON",json.loads("[42]")[0])')
	echo "$out"
	[ "$out" = "PYTHON 42" ]
}
# GNU timeout (coreutils, in the Python root) kills what it runs when the
# time is up, through its timer_create (issue #766): 124 after a second,
# where it used to wait for the command and exit 0.
lx_timeout() {
	alpine_disk || return 1
	s=$(date +%s)
	linux --root /tmp/alpine/python timeout 1 sleep 5
	rc=$? e=$(($(date +%s) - s))
	[ $rc = 124 ] && [ $e -lt 4 ] || { echo "timeout: exit $rc after ${e}s"; return 1; }
}
# /dev/fd and /dev/std* (issue #770), with the Python root's bash and GNU
# tools: bash's process substitution (/dev/fd/63, a pipe), cat and tee
# opening /dev/stdin and /dev/stderr. (bash itself would make up
# /dev/std* in its own redirections, so those go through the tools.)
lx_dev_fd() {
	alpine_disk || return 1
	out=$(linux --root /tmp/alpine/python bash -c 'cat <(echo subst)
		echo stdin | cat /dev/stdin
		diff <(printf "a\n") <(printf "a\n") && echo same
		echo stderr | tee /dev/stderr > /dev/null' 2>&1)
	want=$(printf 'subst\nstdin\nsame\nstderr')
	[ "$out" = "$want" ] || { echo "$out"; return 1; }
}
# ... and its sockets: DNS (musl over UDP) and an HTTP GET (TCP) from the
# launcher's test server (src/test_www.rs).
lx_python_net() {
	alpine_disk || return 1
	out=$(linux --root /tmp/alpine/python python3 -c 'import socket,urllib.request as u;socket.gethostbyname("github.com");print("HTTP",u.urlopen("http://10.0.2.2:8766/hello.txt").status)')
	echo "$out"
	[ "$out" = "HTTP 200" ]
}
# ... and its event loop, the end-to-end test of the event fds
# (docs/events.md): asyncio's selector is epoll (select.epoll over
# /dev/wait), its signal handler a wakeup fd in that selector, its
# subprocess a child watched from a thread; an echo server and client over
# an AF_UNIX socket (the layer's listeners are unix ones: issue #415), a
# timer, a timeout that elapses, SIGUSR1 handled by the loop, a child's
# output read back. The script runs inside the Python root (the launcher
# binds /dev, /proc and /net into it, not /tmp); it says what it is at on
# stderr and gives up after 60 s, and is killed after 120 s should the loop
# itself hang, so a step that never ends fails the test instead of
# stalling the boot.
lx_python_asyncio() {
	alpine_disk || return 1
	mkdir -p /tmp/alpine/python/tmp
	cat > /tmp/alpine/python/tmp/asyncio_smoke.py <<'PY'
import asyncio, os, selectors, signal, sys
sel = type(selectors.DefaultSelector()).__name__
def step(what):
    print('step:', what, file=sys.stderr, flush=True)
async def main():
    loop = asyncio.get_running_loop()
    async def handle(r, w):
        w.write((await r.read(100)).upper())
        await w.drain()
        w.close()
    step('unix server')
    srv = await asyncio.start_unix_server(handle, '/tmp/asyncio.sock')
    async with srv:
        step('connect')
        r, w = await asyncio.open_unix_connection('/tmp/asyncio.sock')
        w.write(b'asyncio')
        await w.drain()
        step('echo')
        echoed = await asyncio.wait_for(r.read(100), 10)
        w.close()
    step('sleep')
    t0 = loop.time()
    await asyncio.sleep(0.2)
    slept = loop.time() - t0 >= 0.15
    step('timeout')
    try:
        await asyncio.wait_for(asyncio.Event().wait(), 0.2)
        timed_out = False
    except asyncio.TimeoutError:
        timed_out = True
    step('signal')
    got = loop.create_future()
    loop.add_signal_handler(signal.SIGUSR1, got.set_result, 'USR1')
    loop.call_later(0.1, os.kill, os.getpid(), signal.SIGUSR1)
    sig = await asyncio.wait_for(got, 10)
    step('subprocess')
    p = await asyncio.create_subprocess_exec(sys.executable, '-c', 'print("sub")', stdout=asyncio.subprocess.PIPE)
    out, _ = await p.communicate()
    print('ASYNCIO', sel, echoed.decode(), slept, timed_out, sig, out.strip().decode(), p.returncode)
asyncio.run(asyncio.wait_for(main(), 60))
PY
	linux --root /tmp/alpine/python python3 /tmp/asyncio_smoke.py > $OUT/asyncio.out 2> $OUT/asyncio.err &
	apid=$!
	i=0
	while [ $i -lt 120 ] && kill -0 $apid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $apid 2>/dev/null
	wait $apid 2>/dev/null
	out=$(cat $OUT/asyncio.out)
	# The runner shows the last 40 lines: the first traceback (a thread's,
	# the cause) and the end of the last. Python's chained tracebacks end a
	# line in "exception:", which the host takes for a kernel crash marker
	# (src/boot_test.rs).
	{ head -n 30 $OUT/asyncio.err; echo ...; tail -n 4 $OUT/asyncio.err; } | sed 's/exception:/exception./'
	echo "$out"
	[ "$out" = "ASYNCIO EpollSelector ASYNCIO True True USR1 sub 0" ]
}
# An Alpine X client (xdpyinfo, from the disk) on the native X server (the
# tinyx package, installed as an app): it reaches Xfbdev's
# /tmp/.X11-unix/X0 over AF_UNIX and describes the display. The server
# takes the screen (/dev/fb/ctl says graphics) before it answers clients;
# xdpyinfo gives up at once while it does not answer yet, so it is run
# again, each run killed after 30 s.
lx_x11() {
	alpine_disk || return 1
	r=/tmp/alpine/x11
	run-myos tinyx:Xfbdev :0 -br > $OUT/lx-x11-server.log 2>&1 &
	xpid=$!
	i=0
	while [ $i -lt 60 ] && ! grep -q " graphics$" /dev/fb/ctl; do
		sleep 1
		i=$((i + 1))
	done
	ok=0
	try=0
	while [ $ok = 0 ] && [ $try -lt 5 ]; do
		DISPLAY=:0 linux --root $r xdpyinfo > $OUT/lx-x11.out 2>&1 &
		cpid=$!
		j=0
		while [ $j -lt 30 ] && kill -0 $cpid 2>/dev/null; do
			sleep 1
			j=$((j + 1))
		done
		kill $cpid 2>/dev/null
		wait $cpid 2>/dev/null
		grep -q "^name of display:" $OUT/lx-x11.out && ok=1
		try=$((try + 1))
	done
	kill $xpid 2>/dev/null
	i=0
	while [ $i -lt 10 ] && kill -0 $xpid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill -9 $xpid 2>/dev/null
	wait $xpid 2>/dev/null
	[ $ok = 1 ] && return 0
	echo "after $try tries:"
	head -20 $OUT/lx-x11.out
	cat $OUT/lx-x11-server.log
	return 1
}
# Alpine's rustc (rust, LLVM and gcc: ~600 MB) from the disk: its
# libraries and allocator reservation need over 500 MiB of address space,
# of which `--version` touches some 30 MiB.
lx_rustc() {
	alpine_disk || return 1
	out=$(linux --root /tmp/alpine/rust rustc --version)
	echo "$out"
	case "$out" in "rustc 1."*) ;; *) return 1 ;; esac
}
# Without the feature: the boot script's default rc.local loaded the module
# with insmod (boot_rc); it shows up in /proc/modules, and a second load is
# refused.
lx_insmod() {
	linux_loaded && ! insmod /lib/modules/linux
}

if linux_loaded && [ -x /bin/linux/linux-smoke ]; then
	t -t linux linux_smoke lx_smoke
	t -t linux linux_dyn lx_dyn
	t -t linux linux_nopie lx_nopie
	t -t linux,vdso linux_vdso lx_vdso
	t -t linux,signal linux_sigpipe lx_sigpipe
	t -t linux,netfs linux_unix lx_unix
	t -t linux,netfs,ipv6 linux_inet6 lx_inet6
	t -t linux,netfs linux_tcp lx_tcp
	t -t linux,mm linux_exec_no_heap_leak lx_exec_no_heap_leak
	t -t linux,events linux_evfd_root lx_evfd_root
	t -t linux,netfs linux_dns_root lx_dns_root
	t -t linux linux_cwd_bind lx_cwd_bind
	t -t linux,tty linux_tty lx_tty
	t -t linux linux_sysinfo_root lx_sysinfo_root
	t -t linux,fs linux_efbig lx_efbig
	t -t linux linux_trace lx_trace
	t -t linux linux_pagecache lx_pagecache
	# The Alpine packages (get-alpine, an app: the packages and the network).
	t -t linux,net,pkg,heavy,alpine,get-alpine alpine_jq lx_alpine
	t -t linux,python,alpine-disk alpine_python lx_python
	t -t linux,alpine-disk,timers alpine_timeout lx_timeout
	t -t linux,alpine-disk,dev-fd alpine_dev_fd lx_dev_fd
	t -t linux,python,alpine-disk,net,netfs alpine_python_net lx_python_net
	t -t linux,python,alpine-disk,events alpine_python_asyncio lx_python_asyncio
	t -t linux,x11,pkg,alpine-disk,tinyx alpine_x11 lx_x11
	t -t linux,alpine-disk alpine_rustc lx_rustc
else
	t -t linux linux_insmod lx_insmod
fi

# The runner's own watch (run.sh hung_watch): a test over before the watch
# beside it had finished setting up must not leave `t` waiting out the
# watch's sleep (CI #2315: 300 s on a test of a few microseconds, twice a
# boot). Forty rounds of an empty test, each ended the way `t` ends one,
# in well under one sleep (the first slow round fails the test).
hung_watch_fast() {
	n=0
	while [ $n -lt 40 ]; do
		read -r _ t0 < /proc/cpu
		hung_watch_start hwf
		p=$!
		read -r _ t1 < /proc/cpu
		hung_watch_done hwf
		read -r _ t2 < /proc/cpu
		wait $p
		read -r _ t3 < /proc/cpu
		[ $((t3 - t0)) -lt 2000 ] || {
			echo "round $n took $((t3 - t0)) ms: start $((t1 - t0)), done $((t2 - t1)), wait $((t3 - t2))"
			return 1
		}
		n=$((n + 1))
	done
}
t -t smoke hung_watch_fast hung_watch_fast
