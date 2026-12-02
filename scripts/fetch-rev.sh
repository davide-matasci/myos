#!/bin/sh
# fetch-rev.sh DIR REV URL... [-- PATH...]: make DIR the tree of the commit
# REV, from the first of the repositories at the URLs that gives it. What
# a fetch script takes a pinned upstream with: one commit, no history.
# With PATHs, only those directories and files of the tree (a sparse
# checkout: what a build reads of a repository such as llvm-project); a
# PATH written !PATH is left out of the ones before it.
#
# DIR/.myos-rev names the commit DIR holds: a DIR that names REV is left as
# it is, any other is replaced.
#
# With git, a fetch of the one commit (scripts/git-retry.sh). Without it,
# or on myos, whose git has no HTTP(S) (packages/git/README.md), or with
# MYOS_FETCH_NO_GIT set: scripts/git-tree.py, the same over Python's own
# HTTP, which leaves no .git.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ $# -ge 3 ] || { echo "usage: fetch-rev.sh DIR REV URL... [-- PATH...]" >&2; exit 2; }
dir="$1" rev="$2"
shift 2
# The URLs, one a line (none holds a newline), and the PATHs left as the
# arguments.
urls=""
while [ $# -gt 0 ] && [ "$1" != -- ]; do
  urls="$urls$1
"
  shift
done
[ $# -eq 0 ] || shift

if [ "$(cat "$dir/.myos-rev" 2>/dev/null)" = "$rev" ]; then
  exit 0
fi

with_git=1
if [ -n "${MYOS_SELF_HOST-}" ] || [ -n "${MYOS_FETCH_NO_GIT-}" ] || ! command -v git >/dev/null 2>&1; then
  with_git=
fi

# git_fetch URL [PATH...]: the commit, or with PATHs its trees and only
# the files a checkout of the PATHs then asks for (a partial clone).
git_fetch() (
  url="$1"
  shift
  git -C "$dir" init -q || exit 1
  if [ $# -eq 0 ]; then
    "$ROOT/scripts/git-retry.sh" -C "$dir" fetch -q --depth 1 "$url" "$rev"
    exit
  fi
  git -C "$dir" remote add origin "$url" \
    && git -C "$dir" config remote.origin.promisor true \
    && git -C "$dir" config remote.origin.partialclonefilter blob:none || exit 1
  for p; do
    case "$p" in
      !*) echo "!/${p#!}" ;;
      *) echo "/$p" ;;
    esac
  done | git -C "$dir" sparse-checkout set --no-cone --stdin || exit 1
  "$ROOT/scripts/git-retry.sh" -C "$dir" fetch -q --depth 1 --filter=blob:none origin "$rev"
)

while read -r url; do
  [ -n "$url" ] || continue
  rm -rf "$dir" "$dir.partial"
  if [ -n "$with_git" ]; then
    mkdir -p "$dir"
    if git_fetch "$url" "$@" </dev/null \
      && git -C "$dir" -c advice.detachedHead=false checkout -q FETCH_HEAD \
      && [ "$(git -C "$dir" rev-parse HEAD)" = "$rev" ]; then
      echo "$rev" >"$dir/.myos-rev"
      exit 0
    fi
  elif python3 "$ROOT/scripts/git-tree.py" "$url" "$rev" "$dir" "$@" </dev/null; then
    exit 0
  fi
  echo "warning: no $rev from $url" >&2
done <<EOF
$urls
EOF
rm -rf "$dir" "$dir.partial"
echo "error: $rev could not be fetched" >&2
exit 1
