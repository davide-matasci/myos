# patch, installed as an app: a unified diff with a path to strip, applied
# in another directory (-d, -p1) with a hunk the file has a few lines
# further down, which leaves no backup (GNU's option for it is accepted);
# the same once more is seen as applied (--forward) and changes nothing; a
# hunk that fits nowhere is rejected, with the status that says so.
patch_run() {
	d=/tmp/patch-test
	rm -rf $d && mkdir -p $d/src || return 1
	printf 'top\none\ntwo\nthree\nfour\nfive\n' > $d/src/f.txt
	printf '%s\n' '--- a/f.txt' '+++ b/f.txt' '@@ -1,5 +1,5 @@' ' one' ' two' '-three' '+3' ' four' ' five' > $d/p.diff
	run-myos patch -d $d/src -p1 -s --no-backup-if-mismatch < $d/p.diff || return 1
	out=$(cat $d/src/f.txt | tr '\n' ' ')
	echo "$out"
	[ "$out" = "top one two 3 four five " ] || return 1
	[ "$(ls $d/src)" = f.txt ] || return 1
	run-myos patch -d $d/src -p1 --forward --batch < $d/p.diff > $d/again.log 2>&1
	[ "$(cat $d/src/f.txt | tr '\n' ' ')" = "$out" ] || { cat $d/again.log; return 1; }
	printf '%s\n' '--- a/f.txt' '+++ b/f.txt' '@@ -1,3 +1,3 @@' ' alpha' '-beta' '+b' ' gamma' > $d/bad.diff
	run-myos patch -d $d/src -p1 --batch < $d/bad.diff > $d/bad.log 2>&1
	rc=$?
	rm -rf $d
	[ $rc = 1 ]
}
t -t pkg,patch patch patch_run
