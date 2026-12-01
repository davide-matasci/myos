# meson, installed as an app (the python app runs it): its version, and a
# project with no language set up and built by samurai, the ninja it
# finds: a custom target that copies a file.
meson_run() {
	run-myos meson --version | grep '^1\.' || return 1
	rm -rf /tmp/meson-test && mkdir -p /tmp/meson-test || return 1
	echo "from meson" > /tmp/meson-test/in.txt
	cat > /tmp/meson-test/meson.build <<'M'
project('t', version: '1')
custom_target('copy', input: 'in.txt', output: 'out.txt',
  command: ['cp', '@INPUT@', '@OUTPUT@'], build_by_default: true)
M
	run-myos meson setup /tmp/meson-test/b /tmp/meson-test || return 1
	run-myos meson:ninja -C /tmp/meson-test/b || return 1
	out=$(cat /tmp/meson-test/b/out.txt)
	rm -rf /tmp/meson-test
	echo "$out"
	[ "$out" = "from meson" ]
}
t -t pkg,meson meson meson_run
