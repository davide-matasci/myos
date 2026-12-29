# The C smokes (user/c), built against newlib: $SMOKES names their
# directory, so that user/c-mlibc/test.sh runs the same functions on the
# mlibc builds of the same programs (/bin/etc/mlibc).
SMOKES=/bin/etc
# ptys (openpty round trip through the line discipline, EIO once the slave
# closes) and /dev/urandom (non-zero, distinct, changing).
t -t tty pty $SMOKES/pty_smoke 2
# More pty pairs at once than the kernel once had (four), their names and
# inodes distinct, a closed pair's index used again (pty_smoke.c).
t -t tty ptys $SMOKES/pty_smoke 4
# Writers faster than their reader: a write into a full pty waits for room,
# also on the reader's CPU (pty_smoke.c).
t -t tty pty_flood $SMOKES/pty_smoke 5
# A session's claim on a pair ends with its leader: the next session leader
# with its pid does not hold it, the next claim goes through (pty_smoke.c).
t pty_reclaim $SMOKES/pty_smoke 6
t -t smoke urandom $SMOKES/urandom_smoke
# The tty: the line editor's keys and ^C, driven through a pty (tty_smoke.c).
t -t tty,console tty $SMOKES/tty_smoke
# AF_UNIX over /net/unix: socketpair, listen/accept/connect with a forked
# client, a transfer larger than the buffers, 60000 bytes ahead of the reader,
# 48 conversations at once, EOF, names (unix_smoke.c).
t -t netfs unix $SMOKES/unix_smoke
# Record sockets (SOCK_SEQPACKET): records read whole, sendmsg's pieces one
# record, MSG_TRUNC, EMSGSIZE, a record refused whole until it fits, fds
# with their record, a named record listener, and a record socket passed in
# SCM_RIGHTS or inherited by exec still one (unix_smoke.c).
t -t netfs,unix unix_seqpacket $SMOKES/unix_smoke seqpacket
# A duplicate (dup, F_DUPFD_CLOEXEC, dup2) of a non-blocking unix socket,
# pipe or TCP socket is non-blocking, and FIONBIO sets the flag
# (unix_smoke.c).
t -t netfs,unix unix_dup $SMOKES/unix_smoke dup
# /dev/fb: the geometry in ctl, a MAP_SHARED mapping of data that is the
# framebuffer itself (shared with read/write and a forked child), a
# MAP_PRIVATE one that is a copy, and the screen handed to a program and back
# by `text`, the last close of ctl and its holder's exit (fb_smoke.c).
t -t console,fb fb $SMOKES/fb_smoke
# The text console's UTF-8: box-drawing, block and braille characters drawn
# in one cell each, one without a glyph a single '?', a wide one two cells,
# a combining mark none; 256 colors and RGB; reverse video (fb_smoke.c).
t -t console,fb fb_text $SMOKES/fb_smoke text
# poll: timeouts, waking on pipe and unix socket events (not before),
# POLLHUP/POLLERR/POLLNVAL, EAGAIN, EINTR (poll_smoke.c).
t -t events poll $SMOKES/poll_smoke
# Event counters and timers (docs/events.md): eventfd counts, EAGAIN,
# EINVAL, the semaphore mode, a read woken by a child's write, status; a
# one-shot and a periodic timerfd, gettime, disarm, an absolute time
# (evfd_smoke.c).
t -t events evfd $SMOKES/evfd_smoke
# Wait sets (docs/events.md): epoll over pipes and an event counter, a
# timeout, a child's write ending a wait, EPOLLET, EPOLLONESHOT, the
# errors, a member gone with its fd, a set in a set, the set shared with a
# fork (epoll_smoke.c).
t -t events epoll $SMOKES/epoll_smoke
# Signal fds (docs/events.md): a blocked signal read instead of delivered,
# one outside the mask delivered, EAGAIN, a child's kill ending a read, the
# mask changed, the fd in a wait set, a pipe put over it by dup2
# (sigfd_smoke.c).
t -t events sigfd $SMOKES/sigfd_smoke
# /dev/pci: a userspace driver for QEMU's edu device: its registers mapped
# uncached, its interrupt (MSI on x86, a shared INTx line elsewhere), a DMA
# copy through a buffer of /dev/pci, and where the board has an IOMMU a DMA
# outside the buffer refused (pcidev_smoke.c). The module is not loaded at
# boot (root opts in, docs/pci.md): the test loads it.
pcidev_test() {
	{ grep -q '^pcidev$' /proc/modules || insmod /lib/modules/pcidev; } && $SMOKES/pcidev_smoke
}
t -t pcidev pcidev pcidev_test
# No interrupt storm after it: the devices' interrupts in a second stay
# few. A PCI INTx line is shared and level-triggered, and a function on
# one a driver unmasked (on a PC, the SD controller's) that does not use
# it must not hold it asserted, or CPU 0 takes its interrupt for ever: the
# kernel turns those functions' INTx off (arch/x86/intx.rs). On QEMU's PC
# with VT-d the polled virtio disk beside the edu device raises its line
# during the test above.
irq_quiet() {
	a=$(irq_total)
	sleep 1
	b=$(irq_total)
	[ $((b - a)) -lt 1000 ] || { echo "$((b - a)) interrupts in 1 s"; cat /proc/interrupts; return 1; }
}
irq_total() {
	t=0
	while read -r n count _; do
		case $n in
		[0-9]*:) t=$((t + count)) ;;
		esac
	done < /proc/interrupts
	echo $t
}
t -t pcidev irq_quiet irq_quiet
# A function's interrupt is given back when its driver lets go
# (KernelApi::pci_irq_disable, issue #577): the edu device's routed and
# its ctl closed forty times over (more than x86_64's 16 device vectors
# and the kernel's 32 handler slots), each route a new one that works,
# and none left behind: no pcidev handler in /proc/interrupts, the IOMMU's
# remapping entries in use as before.
pcidev_irq_reuse() {
	edu=
	for d in /dev/pci/*/; do
		grep -q '^id 1234:11e8$' $d/info && edu=$d
	done
	[ -n "$edu" ] || { ls /dev/pci; return 1; }
	! grep -q ' pcidev$' /proc/interrupts || { cat /proc/interrupts; return 1; }
	remap=$(grep -o 'intremap [0-9]*' /proc/iommu)
	i=0
	while [ $i -lt 40 ]; do
		exec 5<>${edu}ctl || return 1
		echo irq >&5 && grep -q '^irq ' <&5 && grep -q ' pcidev$' /proc/interrupts ||
			{ echo "route $i failed"; exec 5>&-; cat /proc/interrupts; return 1; }
		exec 5>&-
		i=$((i + 1))
	done
	! grep -q ' pcidev$' /proc/interrupts || { cat /proc/interrupts; return 1; }
	[ "$(grep -o 'intremap [0-9]*' /proc/iommu)" = "$remap" ] || { cat /proc/iommu; return 1; }
}
t -t pcidev pcidev_irq_reuse pcidev_irq_reuse
# Message-signalled interrupts: on a board with an MSI controller (x86_64's
# local APIC; elsewhere the one /proc/platform's `msi` line names: the
# GICv3's ITS, a GICv2m frame, the RISC-V IMSIC) the edu device's
# interrupt is its MSI, which the pcidev test above took through the
# controller (and the IOMMU's domain, where the board has one); on one
# without, its INTx line.
pcidev_msi() {
	edu=
	for d in /dev/pci/*/; do
		grep -q '^id 1234:11e8$' $d/info && edu=$d
	done
	[ -n "$edu" ] || { ls /dev/pci; return 1; }
	want=intx
	grep -Eq '^(msi |intc apic )' /proc/platform && want=msi
	exec 5<>${edu}ctl || return 1
	echo irq >&5 && grep -q "^irq $want\$" <&5 || { exec 5>&-; cat /proc/platform ${edu}info; return 1; }
	exec 5>&-
}
t -t pcidev pcidev_msi pcidev_msi
# /dev/tap: a virtual NIC a program drives: its address and link through
# ctl, frames both ways whole, none through a link that is down, the NIC
# gone with its program (tap_smoke.c).
t -t tap tap $SMOKES/tap_smoke
# netd's virtual NICs: a program on /dev/tap is a router 10.0.9.1 (DHCP,
# ARP, UDP echo); netd leases 10.0.9.2 on it beside net0, which keeps the
# default route, sends a socket connected there from that address, and lets
# go of the NIC with its program (multihome_smoke.c).
t -t tap,netfs multihome $SMOKES/multihome_smoke
# The same after the wall clock went years ahead and back (sbase_date
# does that): netd's timers run on the monotonic clock, so it still looks
# for virtual NICs once a second (it used to wait for the wall clock to
# catch up with the date it had seen).
multihome_clock() {
	now=$(/bin/sbase/date +%s) || return 1
	/bin/sbase/date -u 010203042030 || return 1
	# netd's idle wait is at most a second: it sees the date.
	sleep 2
	/bin/sbase/date -u $(/bin/sbase/date -u -d $((now + 60)) +%m%d%H%M%Y) || return 1
	$SMOKES/multihome_smoke
}
t -t tap,netfs multihome_clock multihome_clock
# A reload under a connection from that link: of two listeners that share a
# port (SO_REUSEPORT), one closes as the SYN arrives, and the other accepts
# the connection (`multihome_smoke reload`, issue #816).
t -t tap,netfs,reuseport reuseport_reload $SMOKES/multihome_smoke reload
# readv/writev over a pipe, a socketpair and a nonblocking socket that
# fills mid-writev (uio_smoke.c).
t -t fs uio $SMOKES/uio_smoke
# POSIX threads: the API on one thread, then threads contending for a
# mutex and a condition variable, errno, keys, stdio and malloc per thread,
# flockfile, readdir_r, 150 threads started and joined, read-write locks,
# barriers, spin locks, a CLOCK_MONOTONIC condition wait, cancellation, and
# forks while other threads keep malloc and stdio busy (pthread_smoke.c).
t -t sched pthread $SMOKES/pthread_smoke --timing pthread
# O_NONBLOCK, kept per fd by the library, while other threads change their
# own fds' and close fds whose numbers come back (issue #915,
# pthread_smoke.c).
t -t sched,events pthread_nonblock $SMOKES/pthread_smoke nonblock
# netfs conversations: a connect to 127.0.0.1 nobody listens on is refused
# at once, 200 sockets closed right after socket() leak none, and a
# connection accepted while other sockets are opened is not mixed up with
# one of them, nor a new socket with one whose fd is still open but which
# was shut down, or whose listener was. An open that fails or comes beside
# the last close ends no connection, nor does an accept late for its offer,
# and each connection of a listener two processes share is one's. An accept
# with no fd free, or whose listener another thread closes, loses none; one
# on a unix listener shut down elsewhere ends (netconv_smoke.c).
t -t netfs netconv $SMOKES/netconv_smoke
# netd's loopback interface: getifaddrs and if_nametoindex; UDP over
# 127.0.0.1 (bind, sendto/recvfrom with addresses, EADDRINUSE, connect and
# unconnect, ECONNREFUSED after a datagram to a closed port, the host's
# own address, a datagram sent right before its socket's close); TCP to a
# listener on any address (MSG_PEEK) and to one
# bound to 127.0.0.1 (not the host's address, EADDRNOTAVAIL for another's),
# and to one on port 0 (the port netd picks, getsockname's); a UDP socket
# passed by exec (bare datagrams to read(), then the socket
# calls) (loopback_smoke.c).
t -t netfs loopback $SMOKES/loopback_smoke
# 200 short connections back to back over 127.0.0.1, then one that talks:
# netd keeps the closed ones in TIME-WAIT within its heap (loopback_smoke.c).
t -t netfs,heavy loopback_burst $SMOKES/loopback_smoke burst
# A TCP sender under a stream of caught signals, resending what a write
# reported interrupted: the reader gets every byte once (loopback_smoke.c).
t -t netfs,signal loopback_signals $SMOKES/loopback_smoke signals
# Two TCP listeners on one port: EADDRINUSE unless both set SO_REUSEPORT;
# with it, they take the connections in turn (another port's between them
# or not), and once one closes, the connection it had not accepted is reset
# and the other has the port; on several addresses, the most specific one
# takes them; `announce` refuses a word that is not an option and takes its
# options after any blank (loopback_smoke.c).
t -t netfs,reuseport loopback_reuseport $SMOKES/loopback_smoke reuseport
# The library's table of sockets with several threads in it (issue #824):
# sockets made at once each have an entry, a duplicate that threads first
# use at once has a single one, gone with its close (loopback_smoke.c).
t -t netfs,sched loopback_threads $SMOKES/loopback_smoke threads
# IPv6: the interfaces' addresses (SLAAC from QEMU's router), the text
# forms and lookups, TCP and UDP over ::1, an AF_INET6 socket on :: with
# IPv4 peers and with IPV6_V6ONLY beside an AF_INET one, ICMPv6's port
# unreachable and echo (ipv6_smoke.c).
t -t netfs,ipv6 ipv6 $SMOKES/ipv6_smoke
# The same over the network: DNS over IPv6 to QEMU's resolver, an AAAA
# lookup.
t -t net,netfs,ipv6_dns ipv6_dns $SMOKES/ipv6_smoke dns
# The resolver sends the AAAA query again when it goes unanswered after the
# A answer came: a server of the test's own on the loopback interface drops
# the first one (CI #2369 had an AF_UNSPEC lookup end with IPv4 alone).
t -t netfs,ipv6,dns ipv6_dns_retry $SMOKES/ipv6_smoke dnsretry
# A SERVFAIL is the server's trouble, not the name's: the query is sent
# again (CI #2388 had one from the runner's resolver fail a lookup at once);
# so is a query refused at the port, the server not up yet.
t -t netfs,ipv6,dns ipv6_dns_servfail $SMOKES/ipv6_smoke dnsservfail
t -t netfs,ipv6,dns ipv6_dns_refused $SMOKES/ipv6_smoke dnsrefused
# kill(pid, 0); no zombies with SA_NOCLDWAIT or SIGCHLD ignored, ECHILD from
# the wait; setpgid on a child before its exec, EACCES after; a child's
# setsid: its own session, no controlling terminal; SIGINT ends a child
# spinning without syscalls; fork shares the pages copy-on-write: each
# side's stores are its own, two forks deep; the shell exec'd from a larger
# image gets an empty heap; a write to a pipe without a reader is SIGPIPE,
# and EPIPE when that is ignored or caught; a child that was waited for has
# closed its files and dropped its locks (child_smoke.c).
t -t sched,signal child $SMOKES/child_smoke
# getrandom, vfork, daemon, the netdb service lookups and the termios
# constants libgloss gained for the ports, the resolver (localhost without
# a lookup, a name no server knows failing in bounded time), and the soft
# float's double arithmetic, compares, conversions and printf, the long
# double conversions (issue #374); setitimer and alarm (SIGALRM on time, a
# blocking read cut short, the default action); CLOCK_MONOTONIC and
# CLOCK_BOOTTIME since boot, going on when the wall clock is set back
# (issue #317), clock_getres; on mlibc, getauxval over the kernel's
# auxiliary vector, getrlimit and the main thread's stack
# (pthread_attr_get_np) from /proc/self; a 64 MiB malloc, from the brk
# heap on newlib (libc_smoke.c).
t -t smoke libc $SMOKES/libc_smoke
# The *at calls: a directory fd and the cwd stand for their directory
# whatever is renamed; fstat of an unlinked file; fdopendir (on mlibc,
# readdir past the end, rewinddir, seekdir), and of a directory dup2 put
# over one being read; stat follows a symlink, lstat does not (at_smoke.c).
t -t fs at $SMOKES/at_smoke
# O_EXCL creates a name once, racers or not, and a symlink there is taken;
# ftruncate; pread/pwrite leave the position, ESPIPE on a pipe; close-on-exec
# fds are gone after exec; one read gives a file's bytes up to the count or
# its end; a rename does not wait for a process reading the console; lseek
# and ftello past 2 GiB (fileio_smoke.c; on ext2 in mkfs.ext2's test).
t -t fs,smoke fileio $SMOKES/fileio_smoke
# MAP_SHARED mappings of a file are the file: stores read back with read()
# and survive munmap, close and a child's exit, write() shows in them, a
# second mapping and a forked child share them, read() lands in them,
# msync, ftruncate, mprotect, a read-only fd; a MAP_PRIVATE mapping is
# copied at its first store (from userspace, the kernel or a forked child),
# and a fault maps the cached pages after it; madvise(MADV_DONTNEED) drops
# pages, which read as new; the main thread's stack grows to megabytes,
# under a read() and a fork too; an address past the user window is refused
# (mmap_smoke.c; on ext2 in mkfs.ext2's test).
t -t mm mmap $SMOKES/mmap_smoke
# A program too large to read whole (a 20 MiB .bss) is mapped from its
# file and relocated in place: its relocated tables, data, .bss and heap,
# a forked child's writes its own, an exec of itself; from the image and
# from /tmp, and a copy cut before its section headers exits 127 (its
# relocations unreadable after the exec went through). Malformed mapped
# segment offsets and file ranges, and a segment whose address is past the
# mmap window, are rejected before exec replaces the image
# (bigimage_smoke.c).
bigimage_run() {
	$SMOKES/bigimage_smoke || return 1
	cp $SMOKES/bigimage_smoke /tmp/bigimage_smoke && /tmp/bigimage_smoke \
		&& /tmp/bigimage_smoke cut /tmp/bigimage_cut || return 1
	cp /tmp/bigimage_smoke /tmp/bigimage_bad_offset \
		&& /tmp/bigimage_smoke malformed-offset /tmp/bigimage_bad_offset || return 1
	cp /tmp/bigimage_smoke /tmp/bigimage_bad_end \
		&& /tmp/bigimage_smoke malformed-end /tmp/bigimage_bad_end || return 1
	cp /tmp/bigimage_smoke /tmp/bigimage_far \
		&& /tmp/bigimage_smoke malformed-far /tmp/bigimage_far
	rc=$?
	rm -f /tmp/bigimage_smoke /tmp/bigimage_cut /tmp/bigimage_bad_offset /tmp/bigimage_bad_end /tmp/bigimage_far
	return $rc
}
t -t mm,exec bigimage bigimage_run
# Shared memory: shm_open segments shared by name with a forked child and
# living past shm_unlink for their holders, a memfd shared with a forked
# and an exec'd child, anonymous MAP_SHARED mappings shared with a forked
# child, System V segments by id and by key, no leftover in /dev/shm
# (shm_smoke.c).
t -t mm,fs shm $SMOKES/shm_smoke
# A write to a pty whose master is open but never read blocks, and a signal
# ends it: the writer stays killable. CPU faults raise their signals
# (SIGILL, SIGTRAP, SIGSEGV with si_code and si_addr, x86's SIGFPE), whose
# handlers leave with siglongjmp or return to the faulting store, which
# resumes with its registers (fault_smoke.c).
t -t mm fault $SMOKES/fault_smoke
# A signal reaches a process that makes no syscalls, when an interrupt
# preempts it: a caught one's handler runs from the interrupt's frame (sent
# by a kill, by the process's own interval timer), one at its default ends
# the process, each within a second (sigspin_smoke.c).
t -t signal sigspin $SMOKES/sigspin_smoke
# A signal's disposition across fork and exec: an ignored one stays ignored
# (a shell's background job ignores SIGINT: `sleep 3 & kill -INT $!` leaves
# the sleep alive), a caught one reverts to its default, and a parent's
# ignore reaches the exec'd program through the fork (sigexec_smoke.c).
t -t signal sigexec $SMOKES/sigexec_smoke
# A JIT's pattern from two threads: one makes a range of pages not touched
# yet executable with mprotect while the other reads them, then code
# written into every page runs. A page the reader faulted in while mprotect
# walked the range used to keep the old protection, and its first fetch
# killed the process (jit_smoke.c, issue #492).
t -t mm,sched jit $SMOKES/jit_smoke
# Constructors run before main, by priority, with environ set up;
# destructors at exit, after the atexit handlers (ctor_smoke.c).
t -t exec ctor $SMOKES/ctor_smoke
# Idle-pull balancing: a forked child inherits its parent's home CPU and,
# while the parent keeps that CPU busy, an idle CPU takes it: the two end
# up with different homes (sched_smoke.c; nothing to check with one CPU
# for user tasks).
t -t sched sched $SMOKES/sched_smoke
# A task whose wait cannot begin still answers a TLB shootdown: a process
# with a thread on another CPU unmaps pages beside a poller that pipe
# traffic keeps from sleeping, a few times slower than without it and not
# hundreds (sched_smoke.c shootdown; the riscv64 packages boot stood still
# on it, CI #2604).
t -t sched,mm shootdown $SMOKES/sched_smoke shootdown
# And that poller's CPU keeps its tick: its CPU time, charged tick by
# tick, moves from one reading to the next while it loops (sched_smoke.c
# spin, issue #788: the loop ran with interrupts off).
t -t sched poll_spin $SMOKES/sched_smoke spin
# A process's memory is its own: forked children and kernel copy-outs
# store at one address in eight processes at once, and the watchers' copy
# never changes (sched_smoke.c aspace).
t -t sched,mm aspace $SMOKES/sched_smoke aspace
# And stays its own across a fork: while the main thread forks children
# that store to every page of a mapping, the process's other threads,
# which store to those pages too, never read a child's value there
# (sched_smoke.c cow; issue #886: the page a thread had just copied was
# the child's to write while the other CPUs still read it).
t -t sched,mm cow $SMOKES/sched_smoke cow
# The same page for every thread after an mprotect that copied it and then
# failed on a page past the heap's break: the other CPUs' translations of
# the old frame are gone when it returns (sched_smoke.c cowprot).
t -t sched,mm cowprot $SMOKES/sched_smoke cowprot
# A page that a thread unmapped is free once no CPU reads it any more: a
# thread that reads the pages another gives back all the time, itself and
# by writing them to a pipe, finds that one's bytes or a new page's zeros,
# never those of the frame's next user (sched_smoke.c unmap, issue #907).
t -t sched,mm unmap $SMOKES/sched_smoke unmap
# /dev/console/kbd: held by one program at a time; the host types Shift+A
# through the QEMU monitor (host.sh sendkey) once the smoke holds the file,
# and the smoke checks the four press and release events (kbd_smoke.c).
kbd_events() {
	: > /tmp/kbd.out
	$SMOKES/kbd_smoke >> /tmp/kbd.out 2>&1 &
	pid=$!
	i=0
	while [ $i -lt 30 ] && ! grep -q -e ready -e "FAIL ]" /tmp/kbd.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	grep -q ready /tmp/kbd.out && echo "HOST c-smokes sendkey shift-a" >&3
	# Well inside the launcher's 180 s watchdog: a smoke that hangs fails
	# this test, not the boot.
	i=0
	while [ $i -lt 60 ] && ! grep -q -e "OK ] kbd" -e "FAIL ]" /tmp/kbd.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	cat /tmp/kbd.out
	contains "[ OK ] kbd" /tmp/kbd.out
}
t -t console kbd kbd_events
# A burst of keys while /dev/console/kbd is held: the host types `a` 200
# times, 10 ms apart, and each press and release arrives once, in order
# (400 lines, no line twice in a row). The console's input thread and the
# reader drain the keyboard together; the PS/2 controller once gave both
# the same byte, a second press.
kbd_burst() {
	: > /tmp/kb.out
	cat /dev/console/kbd > /tmp/kb.out &
	pid=$!
	sleep 1
	echo "HOST c-smokes keyburst 200 a" >&3
	i=0
	while [ $i -lt 30 ] && [ "$(wc -l < /tmp/kb.out)" -lt 400 ]; do
		sleep 1
		i=$((i + 1))
	done
	sleep 1
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	lines=$(wc -l < /tmp/kb.out)
	dups=$(uniq -d /tmp/kb.out | wc -l)
	echo "$lines events, $dups repeated"
	[ "$lines" -eq 400 ] && [ "$dups" -eq 0 ] && return 0
	# Which events are missing or doubled, and where in the burst (issue
	# #650): the counts of each kind, and each line equal to the one
	# before it with its position.
	echo "$(grep -c '^d ' /tmp/kb.out) down, $(grep -c '^u ' /tmp/kb.out) up"
	n=0
	prev=
	while read -r line; do
		n=$((n + 1))
		[ "$line" != "$prev" ] || echo "$n: $line (again)"
		prev=$line
	done < /tmp/kb.out
	grep -e ' keyboard$' -e ' virtio-input$' /proc/interrupts
	return 1
}
t -t console kbd_burst kbd_burst
# /dev/console/mouse: held by one program at a time; the host moves the
# usb-mouse and clicks through the QEMU monitor (host.sh mouse) once the
# smoke holds the file, and the smoke checks the motion and the click
# (mouse_smoke.c). /proc/usb names the driver and what it made of it.
# mouse_smoke_run REQUEST: the smoke, with `HOST c-smokes REQUEST` sent
# once it is ready.
mouse_smoke_run() {
	: > /tmp/mouse.out
	$SMOKES/mouse_smoke >> /tmp/mouse.out 2>&1 &
	pid=$!
	i=0
	while [ $i -lt 30 ] && ! grep -q -e ready -e "FAIL ]" /tmp/mouse.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	grep -q ready /tmp/mouse.out && echo "HOST c-smokes $1" >&3
	i=0
	while [ $i -lt 60 ] && ! grep -q -e "OK ] mouse" -e "FAIL ]" /tmp/mouse.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	cat /tmp/mouse.out
	contains "[ OK ] mouse" /tmp/mouse.out
}
mouse_events() {
	grep -q ':usb_hid mouse$' /proc/usb || { cat /proc/usb; return 1; }
	mouse_smoke_run mouse
}
t -t console,usb,mouse mouse mouse_events
# The console's own mice feed the same file: on x86_64 the PS/2 mouse (the
# keyboard's controller, its aux port on IRQ 12), on the virt boards a
# virtio-input mouse beside the virtio keyboard. The host moves and clicks
# that mouse instead (host.sh mouse ps2|virtio), and its interrupt's count
# says the events came that way, not from the usb-mouse.
# mouse_irqs NAME: the count of interrupt NAME in /proc/interrupts.
mouse_irqs() {
	grep " $1\$" /proc/interrupts | while read -r n count rest; do echo "$count"; done
}
# mouse_via IRQ REQUEST: the smoke through the mouse whose interrupt is IRQ.
mouse_via() {
	before=$(mouse_irqs "$1")
	[ -n "$before" ] || { cat /proc/interrupts; return 1; }
	mouse_smoke_run "$2" || return 1
	after=$(mouse_irqs "$1")
	echo "$1: $before, then $after"
	[ "$after" -gt "$before" ]
}
ps2_mouse_events() {
	grep -q ' ps2 keyboard$' /proc/interrupts || return 0
	mouse_via "ps2 mouse" "mouse ps2"
}
t -t console,mouse ps2_mouse ps2_mouse_events
virtio_mouse_events() {
	grep -q ' virtio-input$' /proc/interrupts || return 0
	mouse_via virtio-pointer "mouse virtio"
}
t -t console,mouse virtio_mouse virtio_mouse_events
# The keyboard types at the tty whose text screen is shown (docs/tty.md):
# tty9's here, which has no getty. ^C there while nothing reads it: the
# console's input thread runs the line discipline anyway and the tty's
# session (kbd_smoke intr, which reads only /dev/zero) gets SIGINT. The
# job is a background one, so the shell starts it with SIGINT ignored, as
# POSIX has it; the program puts the default back for the ^C (kbd_smoke.c).
ctrl_c() {
	echo 'screen 9' > /dev/console/ctl || return 1
	$SMOKES/kbd_smoke intr /dev/tty9/data &
	pid=$!
	sleep 1
	echo "HOST c-smokes sendkey ctrl-c" >&3
	i=0
	while [ $i -lt 30 ] && kill -0 $pid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill -9 $pid 2>/dev/null
	wait $pid
	rc=$?
	echo 'screen 1' > /dev/console/ctl
	echo "kbd_smoke intr ended with $rc"
	[ $rc -eq 130 ]
}
t -t tty,console ctrl_c ctrl_c
# Caps Lock on the keyboard: letters take the other case, Shift with it
# gives lowercase, digits stay. QEMU's VNC server types an uppercase letter
# sent without Shift (a pasted one) as Caps Lock around it. The line is read
# from tty9, its screen shown, by a job that is killed after 30 s. Alt+1
# then shows tty1's screen again.
caps_lock() {
	: > /tmp/caps.out
	echo 'screen 9' > /dev/console/ctl || return 1
	head -n 1 < /dev/tty9/data > /tmp/caps.out &
	pid=$!
	echo "HOST c-smokes sendkey caps_lock a 1 shift-b caps_lock c ret alt-1" >&3
	i=0
	while [ $i -lt 30 ] && kill -0 $pid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	echo "read: $(cat /tmp/caps.out)"
	[ "$(cat /tmp/caps.out)" = "A1bc" ] || return 1
	i=0
	while [ $i -lt 10 ] && ! grep -q '^screen 1$' /dev/console/ctl; do
		sleep 1
		i=$((i + 1))
	done
	grep '^screen' /dev/console/ctl
	grep -q '^screen 1$' /dev/console/ctl
}
t -t console caps_lock caps_lock
# Enter types CR, as a terminal's does: tty9 with ICRNL and ICANON off
# (raw, as Claude Code's Ink puts it) reads `a` and Enter as "a\r", which
# a raw-mode program takes for Return (a newline it took for something
# else: Claude's prompts ignored Enter). Its ctl is put back after.
enter_cr() {
	: > /tmp/enter.out
	cat /dev/tty9/ctl > /tmp/ctl9 || return 1
	printf 'iflag 0x0\nlflag 0x0\n' > /dev/tty9/ctl || return 1
	echo 'screen 9' > /dev/console/ctl || return 1
	dd bs=1 count=2 < /dev/tty9/data > /tmp/enter.out 2> /dev/null &
	pid=$!
	echo "HOST c-smokes sendkey a ret alt-1" >&3
	i=0
	while [ $i -lt 30 ] && kill -0 $pid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	cat /tmp/ctl9 > /dev/tty9/ctl
	grep -q '^screen 1$' /dev/console/ctl || echo 'screen 1' > /dev/console/ctl
	[ "$(cat /tmp/enter.out)" = "$(printf 'a\r')" ] && return 0
	echo "read: $(od -c /tmp/enter.out 2>/dev/null || cat /tmp/enter.out)"
	return 1
}
t -t console enter_cr enter_cr
# A USB keyboard (usb_hid's boot keyboard, into the console's keyboard
# service): the host plugs a usb-kbd in and types on it (host.sh usb-kbd).
# Shift+A reaches /dev/console/kbd as four events; then tty9 reads a line
# typed with Caps Lock (whose LED usb_hid sets) and an `x` held for two
# seconds, which the console repeats (a USB keyboard does not); Alt+1 shows
# tty1 again. The console's own keyboard took none of it (its interrupt
# count), and the keyboard is gone from /proc/usb once pulled out.
usb_keyboard() {
	# The console's own keyboard, whose interrupt count must not move (a
	# Raspberry Pi has none).
	# (sed: the image's grep is sbase's, which has no -o; issue #690.)
	native=$(sed -n 's/.* \(ps2 keyboard\|virtio-input\)$/\1/p' /proc/interrupts | head -n 1)
	[ -z "$native" ] || before=$(mouse_irqs "$native")
	echo "HOST c-smokes usb-kbd plug" >&3
	i=0
	while [ $i -lt 30 ] && ! grep -q ':usb_hid keyboard$' /proc/usb; do
		sleep 1
		i=$((i + 1))
	done
	ok=0
	grep -q ':usb_hid keyboard$' /proc/usb || { cat /proc/usb; ok=1; }
	: > /tmp/ukbd.out
	cat /dev/console/kbd > /tmp/ukbd.out &
	pid=$!
	sleep 1
	echo "HOST c-smokes sendkey shift-a" >&3
	i=0
	while [ $i -lt 30 ] && [ "$(wc -l < /tmp/ukbd.out)" -lt 4 ]; do
		sleep 1
		i=$((i + 1))
	done
	sleep 1
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	for e in 'd 42' 'd 30 A' 'u 30' 'u 42'; do
		grep -qx "$e" /tmp/ukbd.out || { echo "no \"$e\" in:"; cat /tmp/ukbd.out; ok=1; }
	done
	[ "$(wc -l < /tmp/ukbd.out)" -eq 4 ] || { echo "events:"; cat /tmp/ukbd.out; ok=1; }
	: > /tmp/ukbd.line
	echo 'screen 9' > /dev/console/ctl || return 1
	head -n 1 < /dev/tty9/data > /tmp/ukbd.line &
	pid=$!
	echo "HOST c-smokes sendkey caps_lock a shift-b caps_lock c x@2000 ret alt-1" >&3
	i=0
	while [ $i -lt 30 ] && kill -0 $pid 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	line=$(cat /tmp/ukbd.line)
	echo "read: $line"
	# The held x: its press and at least four repeats (500 ms, then one
	# every 33 ms: some 45 in the two seconds), not one every tick. Two
	# seconds, not one: on a loaded runner the press report sat in QEMU's
	# queue for half a second and the console saw one repeat (issue #690).
	echo "$line" | grep -qx 'Abcx\{5,100\}' || ok=1
	i=0
	while [ $i -lt 10 ] && ! grep -q '^screen 1$' /dev/console/ctl; do
		sleep 1
		i=$((i + 1))
	done
	grep -q '^screen 1$' /dev/console/ctl || { echo 'screen 1' > /dev/console/ctl; echo "no Alt+1"; ok=1; }
	if [ -n "$native" ]; then
		after=$(mouse_irqs "$native")
		[ "$after" = "$before" ] || { echo "$native: $before, then $after"; ok=1; }
	fi
	echo "HOST c-smokes usb-kbd unplug" >&3
	i=0
	while [ $i -lt 30 ] && grep -q ':usb_hid keyboard$' /proc/usb; do
		sleep 1
		i=$((i + 1))
	done
	! grep -q ':usb_hid keyboard$' /proc/usb || { cat /proc/usb; ok=1; }
	return $ok
}
t -t console,usb,keyboard usb_keyboard usb_keyboard
# netd listen/accept: the smoke announces TCP 2323; the host connects back
# through QEMU's port forward (the HOST request runs host.sh tcp-ping),
# sends "ping" and expects "pong", then 280 KB of numbered lines (more than
# netd queues: the smoke's writes wait for room); it connects again to say
# whether every byte arrived, then 40 times without a word (the FIN at
# varying moments after the handshake), each of which the smoke must see
# end, and the smoke reports. (Before it listens for the host, the smoke
# checks that a second listener on its port is refused.)
net_listen() {
	: > /tmp/listen.out
	$SMOKES/tcp_listen_smoke >> /tmp/listen.out 2>&1 &
	pid=$!
	# netd's table (/net/convs) names the listener while it is up: the host
	# is asked to connect once it is (asked before, its peer outlived a
	# smoke that failed at its first checks, retrying for three minutes,
	# and its connections landed on the next listen test's listener).
	i=0
	while [ $i -lt 30 ] && ! grep -q 'listen \*!2323' /net/convs 2>/dev/null \
		&& ! grep -q "FAIL ]" /tmp/listen.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	asked=
	if grep -q 'listen \*!2323' /net/convs 2>/dev/null; then
		echo "HOST c-smokes tcp-ping 2323 $pid" >&3
		asked=1
	else
		echo "no listener on 2323 in /net/convs:"
		cat /net/convs
	fi
	i=0
	while [ $i -lt 180 ] && ! grep -q -e "OK ] listen" -e "FAIL ]" /tmp/listen.out 2>/dev/null; do
		sleep 1
		i=$((i + 1))
	done
	kill $pid 2>/dev/null
	wait $pid 2>/dev/null
	cat /tmp/listen.out
	if contains "[ OK ] listen" /tmp/listen.out && ! grep -q "no listener on 2323" /tmp/listen.out; then
		return 0
	fi
	# netd's table: what became of the connections (a mute one lost on
	# the way to accept, issue #630's class, leaves a handshake or a
	# conversation nobody took); netfs's slots beside it (a socket() that
	# failed with EIO had none left, issue #574).
	cat /net/convs
	echo "netfs slots:"
	cat /net/slots
	# The smoke is gone: its peer on the host stops waiting for it.
	[ -z "$asked" ] || echo "HOST c-smokes tcp-ping-stop 2323 $pid" >&3
	return 1
}
t -t netfs listen net_listen
