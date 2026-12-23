# Check the stages shared by the image smoke and the app integration test.
heap_smoke() {
	rm -rf /tmp/findnest /tmp/gittest
	capture $OUT/heap.log "$@"
	rc=$?
	cat $OUT/heap.log
	[ $rc -eq 0 ] || { echo "heap exit $rc"; return 1; }
	for n in std "std cat" "std echo" bigalloc c sbase sls find "sbase argv" ping socket fpu \
		avx threads smoke; do
		contains "[ OK ] $n" $OUT/heap.log || { echo "missing: [ OK ] $n"; return 1; }
	done
	contains /tmp/findnest/a/b/c $OUT/heap.log || { echo "missing: find output"; return 1; }
	# heap's own failure lines ("threads FAIL", "fpu FAIL: ...", "avx FAIL: ..."); a path
	# such as EAI_FAIL.c in a listing is not one.
	! grep -q -E "(^| )FAIL" $OUT/heap.log
}
t -t smoke heap_mini heap_smoke heap mini
