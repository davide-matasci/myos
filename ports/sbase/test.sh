# sbase: one of its utilities runs and prints.
sbase_echo() {
	[ "$(/bin/sbase/echo hi)" = hi ]
}
t -t smoke sbase_echo sbase_echo

# One multicall ELF: the tool is the last component of argv[0], through a
# symlink under another directory too; a name that is no tool exits 127.
sbase_multicall() {
	rm -rf /tmp/sbm && mkdir /tmp/sbm || return 1
	ln -s /bin/sbase/echo /tmp/sbm/echo && ln -s /bin/sbase/echo /tmp/sbm/nope || return 1
	[ "$(/tmp/sbm/echo hi)" = hi ] || return 1
	out=$(/tmp/sbm/nope 2>&1)
	rc=$?
	echo "nope: $rc $out"
	[ $rc -eq 127 ] && [ "$out" = "sbase: not a tool name: nope" ] && rm -r /tmp/sbm
}
t sbase_multicall sbase_multicall

# printf's C99 length modifiers (newlib --enable-newlib-io-c99-formats):
# sbase wc counts with %zu.
sbase_wc() {
	n=$(printf abc | /bin/sbase/wc -c)
	echo "wc -c: $n"
	[ $n = 3 ]
}
t sbase_wc sbase_wc

# File times, on tmpfs: touch sets them (utimensat; 946782240 is
# 2000-01-02 03:04 UTC), creates a file at the current time (futimens) and
# copies another file's; a write moves the modification time on.
sbase_touch() {
	rm -f /tmp/tt1 /tmp/tt2
	/bin/sbase/touch -T 946782240 /tmp/tt1 && /bin/sbase/touch /tmp/tt2 || return 1
	l=$(/bin/sbase/ls -l /tmp/tt1)
	echo "ls: $l"
	case $l in *"Jan 02  2000"*) ;; *) return 1 ;; esac
	[ -n "$(/bin/sbase/find /tmp/tt2 -newer /tmp/tt1)" ] || return 1
	[ -z "$(/bin/sbase/find /tmp/tt1 -newer /tmp/tt2)" ] || return 1
	/bin/sbase/touch -r /tmp/tt1 /tmp/tt2 || return 1
	[ -z "$(/bin/sbase/find /tmp/tt2 -newer /tmp/tt1)" ] || return 1
	echo x >> /tmp/tt2
	[ -n "$(/bin/sbase/find /tmp/tt2 -newer /tmp/tt1)" ] && rm /tmp/tt1 /tmp/tt2
}
t sbase_touch sbase_touch

# The host name: hostname sets it (sethostname into the kernel's
# /proc/sys/kernel/hostname), uname -n and the file show it.
sbase_hostname() {
	old=$(/bin/sbase/hostname) || return 1
	/bin/sbase/hostname testhost || return 1
	n=$(/bin/sbase/uname -n)
	f=$(/bin/sbase/cat /proc/sys/kernel/hostname)
	/bin/sbase/hostname "$old"
	echo "uname -n: $n, file: $f, back: $(/bin/sbase/hostname)"
	[ "$n" = testhost ] && [ "$f" = testhost ] && [ "$(/bin/sbase/hostname)" = "$old" ]
}
t sbase_hostname sbase_hostname

# uname -m names the architecture (libmyos's uname), not the system.
sbase_uname_m() {
	m=$(/bin/sbase/uname -m)
	echo "uname -m: $m"
	case $m in x86_64|aarch64|riscv64) ;; *) return 1 ;; esac
}
t sbase_uname_m sbase_uname_m

# syslog: logger's message is a line on the console, and with -s on stderr.
sbase_logger() {
	out=$(/bin/sbase/logger -s -t tag hello 2>&1)
	echo "logger: $out"
	[ "$out" = "tag: hello" ]
}
t sbase_logger sbase_logger

# Setting the clock (clock_settime, kept until the next boot; the RTC keeps
# its time): date sets 2030-01-02 03:04 UTC and reads it back, then puts the
# time back a minute ahead (date sets whole minutes; ahead, so no file
# later looks older than one before).
sbase_date() {
	now=$(/bin/sbase/date +%s) || return 1
	/bin/sbase/date -u 010203042030 || return 1
	d=$(/bin/sbase/date -u +%Y%m%d%H%M)
	/bin/sbase/date -u $(/bin/sbase/date -u -d $((now + 60)) +%m%d%H%M%Y) || return 1
	echo "set: $d, back: $(/bin/sbase/date -u)"
	case $d in 20300102030[45]) ;; *) return 1 ;; esac
	[ $(/bin/sbase/date +%s) -ge $now ]
}
t sbase_date sbase_date

# The BSD forms the myos patch adds (date.myos.patch): -r SECONDS shows
# that time, -j -f FORMAT parses the operand with strptime and shows it
# (acme.sh converts its dates with both).
sbase_date_bsd() {
	s=$(/bin/sbase/date -u -r 1700000000 -j +%Y-%m-%dT%H:%M:%SZ)
	t=$(/bin/sbase/date -u -j -f "%Y-%m-%d %H:%M:%S" "2023-11-14 22:13:20" +%s)
	echo "r: $s, f: $t"
	[ "$s" = 2023-11-14T22:13:20Z ] && [ "$t" = 1700000000 ]
}
t sbase_date_bsd sbase_date_bsd

# printf with "--" before a format that starts with a dash, and an escape
# whose byte is a '%' output as that byte (the myos patch
# printf.myos.patch; acme.sh writes its PEM files with the first and
# turns hex into bytes with the second).
sbase_printf() {
	out=$(/bin/sbase/printf -- '-%s-\n' x)
	esc=$(/bin/sbase/printf 'a\x25sb\045\n')
	echo "printf: $out $esc"
	[ "$out" = -x- ] && [ "$(/bin/sbase/printf -- '--\n')" = -- ] && [ "$esc" = 'a%sb%' ]
}
t sbase_printf sbase_printf
# xargs fills a command line to what an exec takes: sysconf(_SC_ARG_MAX),
# the kernel's limit on the bytes (libgloss; with no answer xargs has no
# room for one argument), whatever the number of arguments (an exec took
# 1024 at most: issue #813). 2000 numbers are one echo, and 3000 words of
# more bytes than one takes all come out of two, the first one full (xargs
# leaves the environment 4096 bytes of the limit, whatever its size: issue
# #885); -n and -P run several at once (ports/libressl/build.sh compiles
# with them on myos).
sbase_xargs() {
	one=$(seq 2000 | xargs echo | wc -l)
	pad=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
	full=$(seq 3000 | sed "s/^/$pad/" | xargs echo | wc -w)
	many=$(seq 8 | xargs -n 2 -P 4 echo | wc -l)
	nul=$(printf 'a b\0c\0' | xargs -0 -n 1 echo | wc -l)
	echo "xargs: $one $many $nul lines, $full words"
	[ "$one" -eq 1 ] && [ "$full" -eq 3000 ] && [ "$many" -eq 4 ] && [ "$nul" -eq 2 ]
}
t -t smoke sbase_xargs sbase_xargs
