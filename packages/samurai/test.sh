# samurai, installed as an app, under the name meson looks for: a build
# file with a rule, two edges and a default; the second run finds nothing
# to do, and a touched input rebuilds what depends on it.
samurai_run() {
	rm -rf /tmp/samu-test && mkdir -p /tmp/samu-test && cd /tmp/samu-test || return 1
	printf 'rule cat\n  command = cat $in > $out\nbuild b: cat a\nbuild c: cat b a\ndefault c\n' > build.ninja
	echo one > a
	run-myos samurai:ninja || { cd /; return 1; }
	[ "$(cat c)" = "one
one" ] || { cd /; return 1; }
	run-myos samurai 2>&1 | grep -q 'nothing to do' || { cd /; return 1; }
	sleep 1
	echo two > a
	run-myos samurai:samu -j 2 || { cd /; return 1; }
	out=$(cat c)
	cd / && rm -rf /tmp/samu-test
	echo "$out"
	[ "$out" = "two
two" ]
}
t -t pkg,samurai samurai samurai_run
