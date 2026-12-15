#!/bin/sh
# Shared version stamps for newlib + C userspace smoke ELFs (CI cache invalidation).
set -euo pipefail

# A sourced file cannot tell where it is: the script that sources this one
# says where the checkout is (ROOT, or MYOS_ROOT).
MYOS_ROOT="${ROOT:-${MYOS_ROOT:?set ROOT to the checkout before sourcing this file}}"
export MYOS_ROOT

MYOS_NEWLIB_TAG="${NEWLIB_TAG:-newlib-4.4.0}"

# A cache key from the `sha256sum` lines (and version strings) on stdin.
# The checkout path is cut from them first, so a port's key is the same
# wherever the repository is checked out and a local clone pulls what CI
# built (issue #286). A `dep-hash-unknown:` line (myos_dep_hash: the
# outputs of a port this one builds against are not known) leaves the key
# undefined: a one-off `unknown-...` value, which no stamp or registry tag
# ever matches, so the port is never current and the registry lacks it.
# `keys=` names the scheme: every key changes with it (so every artifact
# at a new key was pushed by the code that reads it). The CI image's
# Dockerfile is in every key too: the ports are built by the image's
# compiler, and a change to it (a newer clang) must rebuild them on the
# pull request that makes it, not when their own sources next change
# (issue #534: a compiler change surfaced a test's bug in an unrelated
# pull request; all but the ports with a requirement record, which a
# change to the image alone does not rebuild: myos_requires_own). The file's content, not the host's compiler, so a local
# clone on another Ubuntu still pulls what CI built (`AGENTS.md`, "Fast
# local setup").
myos_hash() (
  input="keys=outputs-2
$(sha256sum "$MYOS_ROOT/Dockerfile")
$(cat)"
  # In here-documents: the input can be longer than an argument may be
  # (printf is not a builtin of every shell).
  if grep '^dep-hash-unknown:' >/dev/null <<EOF
$input
EOF
  then
    grep '^dep-hash-unknown:' <<EOF | sort -u \
      | sed 's/^dep-hash-unknown:/myos: cache key undefined: the outputs of /; s/$/ are neither built here nor in the registry/' >&2
$input
EOF
    printf 'unknown-%s\n' "$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    return 0
  fi
  awk -v root="$MYOS_ROOT/" '{ i = index($0, root); if (i) $0 = substr($0, 1, i - 1) substr($0, i + length(root)) } 1' <<EOF \
    | sha256sum | awk '{print $1}'
$input
EOF
)

# A build on myos itself (myos_self_host, toolchain/std/lib.sh): a port is
# current there when its outputs exist, with no cache key, which is of
# the build machine's tools (awk, GNU sort and find); it is built for the
# arch myos runs on, and newlib is the system's (the tcc app's tree, which
# scripts/self-host.sh lays at target/newlib-<arch>).

# How many compilers to run at once.
myos_nproc() {
  nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1
}

# The directory of a port: under ports/ (in the image) or packages/ (a
# package, see docs/ports.md); a port moves between the two by moving it.
myos_port_dir() {
  if [ -d "$MYOS_ROOT/ports/$1" ]; then
    echo "$MYOS_ROOT/ports/$1"
  else
    echo "$MYOS_ROOT/packages/$1"
  fi
}

# ---- Output keys ------------------------------------------------------------
#
# A port's input hash (myos_<name>_version_hash: its stamp, and the
# registry's tag for it) covers its own sources and, for every port it
# builds against, that port's *output hash* (myos_dep_hash): a hash of the
# files the dependency leaves under target/ (its PORT_OUTPUTS, without the
# stamps), recorded beside its stamp in target/.myos-<name>-outputs as
# `<input hash> <output hash>` when it is built (the registry push writes
# it; a build run by hand gets it from the files the first time a dependent
# asks) and carried by the registry with the port: the file in the
# artifact, and the hash as an annotation of its manifest, which the CI
# plan and a pull read into target/.myos-dep-hash/ (what the registry says
# comes first: a dependency rebuilt here with another compiler than CI's
# keeps its dependents' keys CI's). So a change to a dependency that leaves
# its outputs the same (its README or test, a file it ships as it is, a
# rebuild from the same sources) changes nothing above it, and one that
# changes them rebuilds the dependents, as before. A dependency whose
# outputs are neither current here nor known to the registry leaves the
# key undefined (myos_hash). docs/ports.md, "Cache keys".

MYOS_DEP_HASH_CACHE="$MYOS_ROOT/target/.myos-dep-hash"

# myos_fn_source NAME...: the text of functions of this file, as it is
# written here, in a port's input hash: the flags its build takes and the
# cross compiler it writes are part of what it is built from.
# (In the file's order, whatever the arguments'; a name that is no function
# here is an error, not a hash of less.)
myos_fn_source() {
  awk -v names="$*" '
    BEGIN { n = split(names, name, " ") }
    !on { for (i = 1; i <= n; i++) if (index($0, name[i] "() ") == 1) { on = 1; seen[i] = 1 } }
    on { print }
    on && /^[})]$/ { on = 0 }
    END {
      for (i = 1; i <= n; i++) if (!seen[i]) {
        print "error: myos_fn_source: no function " name[i] > "/dev/stderr"
        status = 1
      }
      exit status
    }' "$MYOS_ROOT/scripts/myos-c-userspace-lib.sh"
}

# The port library (scripts/ports.sh: the descriptors), once, on first use.
myos_ports_lib() {
  if ! command -v myos_port_outputs >/dev/null 2>&1; then
    # shellcheck source=scripts/ports.sh
    . "$MYOS_ROOT/scripts/ports.sh"
  fi
}

# The outputs stamp of a piece (a port, or `<name>:<arch>` of a port built
# an arch at a time): target/.myos-<name>[-<arch>]-outputs.
myos_outputs_stamp() (
  name="${1%%:*}"
  case "$1" in
    *:*) echo "$MYOS_ROOT/target/.myos-${name}-${1#*:}-outputs" ;;
    *) echo "$MYOS_ROOT/target/.myos-${name}-outputs" ;;
  esac
)

# The registry's record of a piece's output hash (a pull or the CI plan
# writes it from the artifact's annotation): the same `<input hash>
# <output hash>` line as the stamp.
myos_dep_hash_cache() {
  echo "$MYOS_DEP_HASH_CACHE/$(printf '%s\n' "$1" | tr : -)"
}

# Whether a piece is current: its port's myos_<name>_is_current, for the
# one arch of `<name>:<arch>`.
myos_piece_is_current() (
  name="${1%%:*}"
  fn="myos_$(printf '%s' "$name" | tr - _)_is_current"
  case "$1" in
    *:*)
      var="MYOS_$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')_ARCHES"
      (export "$var=${1#*:}"; "$fn") ;;
    *) "$fn" ;;
  esac
)

# The hash of what a piece leaves under target/: its PORT_OUTPUTS, every
# file by relative path and content (a symbolic link by its target), the
# stamps left out. The sbase and ubase manifests name their ELFs by
# absolute path (a registry pull rewrites them): hashed with the checkout
# path cut. tcc installs libtcc1.a into newlib's tree (its own output,
# which the kernels hash covers): left out, so newlib's hash is the same
# before and after.
# The outputs of a port built for both C libraries come in two flavours: the
# mlibc one is what lies under `target/<name>-mlibc-<arch>/` (its PORT_OUTPUTS
# name the directories so), the newlib one the rest (the newlib libraries,
# the smoke binaries, a `lib<x>-<triple>.a`). An mlibc port keys itself on
# the mlibc flavour alone (`myos_dep_hash <dep> mlibc`): a libgloss change
# rebuilds the dual ports, whose newlib flavour changes, and nothing in the
# mlibc world (CI #2371 rebuilt WebKitGTK for the resolver fix of #680).
# Every piece has a **compile flavour** too, its interface: what a port over
# it compiles against. It takes a static library or an object by the names
# and kinds of the symbols it defines (scripts/outputs-hash.py), not its bytes,
# leaves out the programs among the outputs (an ELF executable, but a build
# host's tools under a `<name>-host/` tree, which the dependents' builds
# run) and what PORT_LINK_OUTPUTS names (libsoup's TLS backend: what its
# dependents link and never compile against, issue #664), and takes the
# rest (the headers, the pkg-config files, the data) by content. A library
# port (PORT_LIBRARY=1: it ships no program) keys itself on its
# dependencies' compile flavours (`myos_dep_hash <dep> compile`), a program
# on their whole hashes (what it links): a change to the libc's C that
# leaves its headers and its symbols the same rebuilds the libc and
# relinks the programs, and no library over it (CI rebuilt WebKitGTK and
# the GTK stack for a libmyos fix, #773; docs/ports.md "Cache keys").
# Args: FLAVOUR, and for `compile` the piece's NAME and ARCH.
myos_outputs_flavour_filter() {
  case "${1:-}" in
    mlibc) grep -E '^target/[^/]*-mlibc-' ;;
    newlib) grep -v -E '^target/[^/]*-mlibc-' ;;
    compile)
      # shellcheck disable=SC2086
      awk -v ex="$(myos_port_link_outputs "$2" $3)" '
        BEGIN { n = split(ex, x, "\n") }
        { for (i = 1; i <= n; i++) if (x[i] != "" && ($0 == x[i] || index($0, x[i] "/") == 1)) next; print }' ;;
    *) cat ;;
  esac
}

# The output hash of a piece: its PORT_OUTPUTS files by path and content, the
# stamps left out; of FLAVOUR's files alone (`newlib`, `mlibc`) when given,
# or of its interface (`compile`, above).
myos_outputs_hash_files() {
  _ohf_name="${1%%:*}" _ohf_arch="" _ohf_flavour="${2:-}"
  case "$1" in *:*) _ohf_arch="${1#*:}" ;; esac
  myos_ports_lib
  (
    cd "$MYOS_ROOT"
    # shellcheck disable=SC2086
    myos_port_outputs "$_ohf_name" $_ohf_arch \
      | grep -v -e '/\.myos-[^/]*-version$' -e '/\.myos-[^/]*-outputs$' -e '/\.myos-[^/]*-requires$' \
      | while IFS= read -r p; do
          [ -e "$p" ] || [ -L "$p" ] || continue
          if [ -d "$p" ] && [ ! -L "$p" ]; then
            find "$p" \( -type f -o -type l \)
          else
            echo "$p"
          fi
        done \
      | grep -v '^target/newlib-[^/]*/[^/]*/lib/libtcc1\.a$' \
      | myos_outputs_flavour_filter "$_ohf_flavour" "$_ohf_name" "$_ohf_arch" \
      | LC_ALL=C sort \
      | python3 scripts/outputs-hash.py "$_ohf_flavour"
  )
}

# Whether a piece's outputs come in both flavours (files under a `-mlibc-`
# directory and files elsewhere).
myos_outputs_dual() {
  _od_name="${1%%:*}" _od_arch=""
  case "$1" in *:*) _od_arch="${1#*:}" ;; esac
  myos_ports_lib
  # shellcheck disable=SC2086
  _od_list="$(cd "$MYOS_ROOT" && myos_port_outputs "$_od_name" $_od_arch | grep -v -e '/\.myos-[^/]*-version$' -e '/\.myos-[^/]*-outputs$' -e '/\.myos-[^/]*-requires$')"
  printf '%s\n' "$_od_list" | grep -E '^target/[^/]*-mlibc-' >/dev/null \
    && printf '%s\n' "$_od_list" | grep -v -E '^target/[^/]*-mlibc-' >/dev/null
}

# Record a current piece's output hash in its outputs stamp (the registry
# push, after a build): the hash, for a dual port each flavour's
# (`newlib=<hash> mlibc=<hash>`), and its compile flavour's
# (`compile=<hash>`): what the stamp holds after the input hash, and the
# registry's annotation.
myos_outputs_record() (
  piece="$1"
  fn="$(printf '%s' "myos_${piece%%:*}_version_hash" | tr - _)"
  if ! myos_piece_is_current "$piece"; then
    echo "error: $piece is not current: nothing to record" >&2
    return 1
  fi
  h="$(myos_outputs_hash_files "$piece")"
  if myos_outputs_dual "$piece"; then
    h="$h newlib=$(myos_outputs_hash_files "$piece" newlib) mlibc=$(myos_outputs_hash_files "$piece" mlibc)"
  fi
  h="$h compile=$(myos_outputs_hash_files "$piece" compile)"
  stamp="$(myos_outputs_stamp "$piece")"
  mkdir -p "$(dirname "$stamp")"
  printf '%s %s\n' "$("$fn")" "$h" >"$stamp.tmp.$$"
  mv -f "$stamp.tmp.$$" "$stamp"
  printf '%s\n' "$h"
)

# A piece's output record for input hash VH (the hash, then a dual port's
# flavours, as myos_outputs_record writes it): the registry's record, else
# its outputs stamp (either when it is VH's), else from its files when it
# is current here (recorded then), else what myos_dep_hash_hook (the
# registry script's, asking the registry) gives. Nothing, and 1, otherwise.
myos_piece_output_record() (
  piece="$1" vh="$2"
  for rec in "$(myos_dep_hash_cache "$piece")" "$(myos_outputs_stamp "$piece")"; do
    if [ -f "$rec" ]; then
      read -r rv rh <"$rec" || true
      if [ "$rv" = "$vh" ] && [ -n "$rh" ]; then
        printf '%s\n' "$rh"
        return 0
      fi
    fi
  done
  if myos_piece_is_current "$piece"; then
    myos_outputs_record "$piece"
    return 0
  fi
  if command -v myos_dep_hash_hook >/dev/null 2>&1; then
    # The registry's "no" is remembered where the caller gives a place for
    # it (MYOS_DEP_HASH_MISSES, the CI plan's: a directory of its own run):
    # a port near the bottom, mlibc, is asked about once for every port
    # over it, hundreds of times when the registry lacks it.
    miss="${MYOS_DEP_HASH_MISSES:+$MYOS_DEP_HASH_MISSES/$(printf '%s\n' "$piece" | tr : -)-$vh}"
    if [ -n "$miss" ] && [ -e "$miss" ]; then
      return 1
    fi
    # (Asked twice before a "no" is kept: one failed request is not one.)
    if { h="$(myos_dep_hash_hook "$piece" "$vh")" || { [ -n "$miss" ] && h="$(myos_dep_hash_hook "$piece" "$vh")"; }; } && [ -n "$h" ]; then
      rec="$(myos_dep_hash_cache "$piece")"
      mkdir -p "$(dirname "$rec")"
      printf '%s %s\n' "$vh" "$h" >"$rec.tmp.$$"
      mv -f "$rec.tmp.$$" "$rec"
      printf '%s\n' "$h"
      return 0
    fi
    [ -z "$miss" ] || : >"$miss"
  fi
  return 1
)

# A piece's output hash for input hash VH (myos_piece_output_record's first
# word). Nothing, and 1, when there is none.
myos_piece_output_hash() (
  rec="$(myos_piece_output_record "$1" "$2")" || return 1
  printf '%s\n' "${rec%% *}"
)

# The output hash of FLAVOUR (`newlib`, `mlibc`, `compile`) of a piece at
# input hash VH; nothing when its record has none (not a port with that
# flavour, or recorded before the flavours were).
myos_piece_flavour_hash() (
  piece="$1" vh="$2" flavour="$3"
  rec="$(myos_piece_output_record "$piece" "$vh")" || return 1
  for word in $rec; do
    case "$word" in
      "$flavour="*)
        printf '%s\n' "${word#*=}"
        return 0 ;;
    esac
  done
  return 1
)

# In a port's input hash: the output hash of port NAME it builds against,
# as `outputs:<piece>:<hash>` lines (one per arch for a port built an arch
# at a time), or the `dep-hash-unknown:` line myos_hash turns into an
# undefined key. With FLAVOUR (`mlibc`: an mlibc port over a port built for
# both libraries; `compile`: a library port over what it compiles against),
# that flavour's hash, `outputs-<flavour>:<piece>:<hash>`, so that the
# other files are not in the key; the whole hash while the dependency's
# record has no such flavour (one made before it was recorded).
myos_dep_hash() {
  _dh_name="$1" _dh_flavour="${2:-}" _dh_lines=""
  _dh_fn="myos_$(printf '%s' "$_dh_name" | tr - _)_version_hash"
  if ! command -v "$_dh_fn" >/dev/null 2>&1; then
    echo "error: no function $_dh_fn (scripts/myos-c-userspace-lib.sh)" >&2
    printf 'dep-hash-unknown:%s\n' "$_dh_name"
    return 0
  fi
  _dh_vh="$("$_dh_fn")"
  case "$_dh_vh" in
    ""|unknown-*)
      printf 'dep-hash-unknown:%s\n' "$_dh_name"
      return 0 ;;
  esac
  myos_ports_lib
  for _dh_piece in $(myos_port_jobs "$_dh_name"); do
    if ! _dh_h="$(myos_piece_output_hash "$_dh_piece" "$_dh_vh")" || [ -z "$_dh_h" ]; then
      printf 'dep-hash-unknown:%s\n' "$_dh_name"
      return 0
    fi
    if [ -n "$_dh_flavour" ] && _dh_fh="$(myos_piece_flavour_hash "$_dh_piece" "$_dh_vh" "$_dh_flavour")" && [ -n "$_dh_fh" ]; then
      _dh_lines="${_dh_lines}outputs-${_dh_flavour}:${_dh_piece}:${_dh_fh}
"
    else
      _dh_lines="${_dh_lines}outputs:${_dh_piece}:${_dh_h}
"
    fi
  done
  printf '%s' "$_dh_lines"
}

# ---- Requirement records ------------------------------------------------------
#
# A key says that something a port is built from changed, not that the
# port has to be built again: a libc that gained a function changed for
# every port over it, and breaks none. A port whose build is hours
# (PORT_REQUIRES=1 in its descriptor: WebKitGTK, LLVM's libraries) keeps a
# **requirement record** beside its outputs, target/.myos-<name>[-<arch>]-requires:
# what its build took of each port its key names (scripts/requires.py: the
# headers its compiles read, as their declarations; the symbols its
# archives leave to them; their other files), and the key lines of those
# ports it is good for. Its build script, finding the port not current,
# asks whether what is under target/ still has what it required
# (myos_requires_revalidate): when it does, the stamp is set to the key of
# now and nothing is built; when it does not, the requirement that fails
# is printed and the port is built. The record is made by the build and
# travels with the outputs (the registry packs it); a port without one is
# built. docs/ports.md, "Requirement records".
#
# Such a port's key is written in two functions, which its
# myos_<name>_version_hash hashes one after the other:
# myos_<name>_dep_lines, the myos_dep_hash lines of the ports it builds
# against, and myos_<name>_own_inputs, the rest. What its build reads of
# a port its PORT_DEPS lead to and its key leaves out (WebKitGTK's of
# LibreSSL, which only its programs link) is in the record too, asked for
# whenever the record is; a header read from any other port fails the
# build.

# The requirement record of a piece (a port, or `<name>:<arch>`).
myos_requires_stamp() (
  printf '%s/target/.myos-%s-requires\n' "$MYOS_ROOT" "$(printf '%s' "$1" | tr : -)"
)

# The key lines of the ports PIECE builds against, as `<port> <line>`: its
# port's myos_<name>_dep_lines, and of a dependency built an arch at a
# time the line of PIECE's arch alone.
myos_requires_lines() (
  arch=""
  case "$1" in *:*) arch="${1#*:}" ;; esac
  "myos_$(printf '%s' "${1%%:*}" | tr - _)_dep_lines" | awk -F: -v arch="$arch" '
    NF == 4 && arch != "" && $3 != arch { next }
    NF >= 2 { print $2 " " $0 }'
)

# The hash of what PIECE is built from beside the ports under it: its own
# sources, wherever the checkout is. Not what myos_hash adds to a key, the
# CI image's Dockerfile: the image is the tools of the build, and a
# change to it alone (the key's, so the port is no longer current) leaves
# what was built with the old one as good as it was. A newer compiler
# then reaches such a port when it is next built (issue #893, where the
# other ports keep the rule of issue #534).
myos_requires_own() (
  "myos_$(printf '%s' "${1%%:*}" | tr - _)_own_inputs" \
    | awk -v root="$MYOS_ROOT/" '{ i = index($0, root); if (i) $0 = substr($0, 1, i - 1) substr($0, i + length(root)) } 1' \
    | sha256sum | awk '{print $1}'
)

# One line of what was decided for a piece and why, to the build's output
# and to the job's summary in CI.
myos_requires_say() (
  echo "==> $1: $2: $3"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "- \`$1\`: **$2**: $3" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
)

# Before the build of PIECE in the build directory DIR: its old record is
# no longer of what is under target/, and every compile from here on logs
# the headers it reads (clang's CC_PRINT_HEADERS: one path a line,
# appended, whatever build system runs the compiler). The log lies in the
# build directory, so that a build which goes on in one that is there has
# what its earlier compiles read too. Every compile writes every header
# it reads, the same few thousand lines a few thousand times: a process
# beside the build keeps the different ones and drops the rest
# (requires.py compact; it ends with this script, and a build without it
# only has a larger log).
myos_requires_begin() {
  rm -f "$(myos_requires_stamp "$1")"
  if myos_self_host; then
    return 0
  fi
  mkdir -p "$2"
  CC_PRINT_HEADERS=1
  CC_PRINT_HEADERS_FILE="$2/.myos-requires-headers"
  export CC_PRINT_HEADERS CC_PRINT_HEADERS_FILE
  python3 "$MYOS_ROOT/scripts/requires.py" compact "$CC_PRINT_HEADERS_FILE" $$ </dev/null >/dev/null 2>&1 &
  _myos_requires_compactor=$!
}

# The outputs of port NAME (of ARCH alone when given) without its stamps.
myos_requires_outputs() (
  # shellcheck disable=SC2086
  myos_port_outputs "$1" ${2:-} \
    | grep -v -e '/\.myos-[^/]*-version$' -e '/\.myos-[^/]*-outputs$' -e '/\.myos-[^/]*-requires$' || true
)

# After the build of PIECE (its outputs are installed, its stamp not yet
# written): write its record from the log myos_requires_begin started in
# DIR. A program's (PORT_LIBRARY=0: it links its dependencies whole) is
# their key lines alone, and takes no DIR.
myos_requires_record() {
  # The log's keeper first, where it was started: the record reads what
  # it leaves.
  if [ -n "${_myos_requires_compactor:-}" ]; then
    kill "$_myos_requires_compactor" 2>/dev/null || true
    wait "$_myos_requires_compactor" 2>/dev/null || true
    _myos_requires_compactor=""
  fi
  _myos_requires_write "$@"
}
_myos_requires_write() (
  piece="$1" dir="${2:-}" name="${1%%:*}" arch=""
  case "$piece" in *:*) arch="${piece#*:}" ;; esac
  if myos_self_host; then
    return 0
  fi
  myos_ports_lib
  myos_port_load "$name"
  library="$PORT_LIBRARY"
  lines="$(myos_requires_lines "$piece")"
  tmp="$(mktemp "${TMPDIR:-/tmp}/myos-requires.XXXXXX")"
  {
    printf '%s\n' "$lines" | sed -n 's/^./line &/p'
    if [ "$library" = 1 ]; then
      keyed=" $(printf '%s\n' "$lines" | awk '{ print $1 }' | tr '\n' ' ')"
      closure=" $(myos_port_deps_closure "$name" | tr '\n' ' ')"
      printf '%s\n' "$lines" | while read -r dep line; do
        [ -n "$dep" ] || continue
        # What the line covers of the port: a flavour's files (a port
        # built for both C libraries), all but what is only linked (the
        # compile flavour), or everything.
        flavour=""
        case "$line" in outputs-*) flavour="${line%%:*}" flavour="${flavour#outputs-}" ;; esac
        case "$flavour" in
          mlibc|newlib) myos_requires_outputs "$dep" "$arch" | { myos_outputs_flavour_filter "$flavour" || true; } ;;
          *) myos_requires_outputs "$dep" "$arch" ;;
        esac | sed "s/^/root $dep /"
        if [ "$flavour" = compile ]; then
          # shellcheck disable=SC2086
          myos_port_link_outputs "$dep" $arch | sed "s/^/skip $dep /"
        fi
      done
      myos_requires_outputs "$name" "$arch" | sed 's/^/own /'
      for other in $(myos_port_names all); do
        [ "$other" != "$name" ] || continue
        case "$keyed" in *" $other "*) continue ;; esac
        case "$closure" in
          *" $other "*) myos_requires_outputs "$other" "$arch" | sed "s/^/root $other /" ;;
          *) myos_requires_outputs "$other" "$arch" | sed "s/^/other $other /" ;;
        esac
      done
    fi
  } >"$tmp"
  set -- --out "$(myos_requires_stamp "$piece")" --piece "$piece" --own "$(myos_requires_own "$piece")"
  if [ "$library" = 1 ]; then
    set -- "$@" --library --headers "$dir/.myos-requires-headers"
  fi
  status=0
  python3 "$MYOS_ROOT/scripts/requires.py" record "$@" <"$tmp" || status=$?
  rm -f "$tmp"
  return "$status"
)

# Whether what is under target/ of PIECE, built for other keys of its
# dependencies than they have now, still has all its build required: 0,
# and its stamp is the key of now (the build script has nothing to do), or
# 1 and the piece must be built. Either way the answer is printed with its
# reason: `reuse`, or WORK (what the build script does next: `recompile`,
# or a program's `relink`) and the requirement that fails. Never 0 for a
# piece without a record, with an output missing, or whose own sources
# changed; 0 when the key changed by the CI image alone.
myos_requires_revalidate() (
  piece="$1" work="${2:-recompile}" name="${1%%:*}" arch=""
  case "$piece" in *:*) arch="${piece#*:}" ;; esac
  if myos_self_host; then
    return 1
  fi
  myos_ports_lib
  rec="$(myos_requires_stamp "$piece")"
  if [ ! -f "$rec" ]; then
    myos_requires_say "$piece" "$work" "no record of what its build required (nothing built here, or pulled)"
    return 1
  fi
  # shellcheck disable=SC2086
  for f in $(myos_port_ready "$name" $arch); do
    if [ ! -e "$MYOS_ROOT/$f" ]; then
      myos_requires_say "$piece" "$work" "$f is missing"
      return 1
    fi
  done
  key="$("myos_$(printf '%s' "$name" | tr - _)_version_hash")"
  case "$key" in
    ""|unknown-*)
      myos_requires_say "$piece" "$work" "the outputs of a port it builds against are not known"
      return 1 ;;
  esac
  myos_port_load "$name"
  set -- --record "$rec" --piece "$piece" --own "$(myos_requires_own "$piece")" --restamp
  [ "$PORT_LIBRARY" != 1 ] || set -- "$@" --library
  status=0
  why="$(myos_requires_lines "$piece" | python3 "$MYOS_ROOT/scripts/requires.py" check "$@")" || status=$?
  if [ "$status" != 0 ]; then
    [ "$status" = 1 ] && [ -n "$why" ] || why="its record could not be checked"
    myos_requires_say "$piece" "$work" "$why"
    return 1
  fi
  # shellcheck disable=SC2086
  stamp="$MYOS_ROOT/$(myos_port_stamp $arch)"
  printf '%s' "$key" >"$stamp.tmp.$$"
  mv -f "$stamp.tmp.$$" "$stamp"
  myos_requires_say "$piece" reuse "${why:-nothing it was built from changed (the CI image, or its stamp was gone)}"
)

# riscv64 userspace is rv64gc with the lp64d ABI (hard float), as Linux's:
# clang's default for a bare riscv64 triple is rv64imac with soft float
# (lp64), which every C compile of the userspace overrides with these. The
# kernel and its modules stay rv64imac (docs/ports.md).
MYOS_RISCV64_ISA="-march=rv64gc -mabi=lp64d"

# myos_arch_cflags ARCH: the ISA flags of a C compile for ARCH's userspace
# (riscv64's MYOS_RISCV64_ISA; the other arches take clang's defaults).
myos_arch_cflags() {
  # shellcheck disable=SC2086
  [ "$1" = riscv64 ] && printf '%s ' $MYOS_RISCV64_ISA
  return 0
}

MYOS_NEWLIB_VERSION="$MYOS_ROOT/target/.myos-newlib-version"
MYOS_MLIBC_VERSION="$MYOS_ROOT/target/.myos-mlibc-version"
MYOS_LIBCXX_VERSION="$MYOS_ROOT/target/.myos-libcxx-version"
MYOS_C_HELLO_VERSION="$MYOS_ROOT/target/.myos-c-hello-version"
MYOS_C_SMOKES_VERSION="$MYOS_ROOT/target/.myos-c-smokes-version"
MYOS_C_SMOKES_MLIBC_VERSION="$MYOS_ROOT/target/.myos-c-smokes-mlibc-version"
MYOS_CURL_VERSION="$MYOS_ROOT/target/.myos-curl-version"
MYOS_SBASE_VERSION="$MYOS_ROOT/target/.myos-sbase-version"
MYOS_OKSH_VERSION="$MYOS_ROOT/target/.myos-oksh-version"
MYOS_LIMINE_VERSION="$MYOS_ROOT/target/.myos-limine-version"
MYOS_UBASE_VERSION="$MYOS_ROOT/target/.myos-ubase-version"
MYOS_COREUTILS_VERSION="$MYOS_ROOT/target/.myos-coreutils-version"
MYOS_RIPGREP_VERSION="$MYOS_ROOT/target/.myos-ripgrep-version"
MYOS_TCC_VERSION="$MYOS_ROOT/target/.myos-tcc-version"
MYOS_VIM_VERSION="$MYOS_ROOT/target/.myos-vim-version"
MYOS_NCURSES_VERSION="$MYOS_ROOT/target/.myos-ncurses-version"
MYOS_CLEAR_VERSION="$MYOS_ROOT/target/.myos-clear-version"
MYOS_X11_LIBS_VERSION="$MYOS_ROOT/target/.myos-x11-libs-version"
MYOS_TINYX_VERSION="$MYOS_ROOT/target/.myos-tinyx-version"
MYOS_DWM_VERSION="$MYOS_ROOT/target/.myos-dwm-version"
MYOS_ST_VERSION="$MYOS_ROOT/target/.myos-st-version"
MYOS_BOTTOM_VERSION="$MYOS_ROOT/target/.myos-bottom-version"
MYOS_DMENU_VERSION="$MYOS_ROOT/target/.myos-dmenu-version"
MYOS_X11_XFT_VERSION="$MYOS_ROOT/target/.myos-x11-xft-version"
MYOS_X11_APPS_VERSION="$MYOS_ROOT/target/.myos-x11-apps-version"
MYOS_X11_DEV_VERSION="$MYOS_ROOT/target/.myos-x11-dev-version"
MYOS_LLVM_DEV_VERSION="$MYOS_ROOT/target/.myos-llvm-dev-version"
MYOS_X11_FONTS_VERSION="$MYOS_ROOT/target/.myos-x11-fonts-version"
MYOS_MYOS_SRC_VERSION="$MYOS_ROOT/target/.myos-myos-src-version"
MYOS_ZLIB_VERSION="$MYOS_ROOT/target/.myos-zlib-version"
MYOS_LIBRESSL_VERSION="$MYOS_ROOT/target/.myos-libressl-version"
MYOS_PCRE2_VERSION="$MYOS_ROOT/target/.myos-pcre2-version"
MYOS_NGINX_VERSION="$MYOS_ROOT/target/.myos-nginx-version"
MYOS_GIT_VERSION="$MYOS_ROOT/target/.myos-git-version"
MYOS_LYNX_VERSION="$MYOS_ROOT/target/.myos-lynx-version"
MYOS_MAKE_VERSION="$MYOS_ROOT/target/.myos-make-version"
MYOS_LUA_VERSION="$MYOS_ROOT/target/.myos-lua-version"
MYOS_AWK_VERSION="$MYOS_ROOT/target/.myos-awk-version"
MYOS_SAMURAI_VERSION="$MYOS_ROOT/target/.myos-samurai-version"
MYOS_PATCH_VERSION="$MYOS_ROOT/target/.myos-patch-version"
MYOS_CMAKE_VERSION="$MYOS_ROOT/target/.myos-cmake-version"
MYOS_MESON_VERSION="$MYOS_ROOT/target/.myos-meson-version"
MYOS_PYTHON_VERSION="$MYOS_ROOT/target/.myos-python-version"
MYOS_SQLITE_VERSION="$MYOS_ROOT/target/.myos-sqlite-version"
MYOS_LIBEDIT_VERSION="$MYOS_ROOT/target/.myos-libedit-version"
MYOS_GLIB_VERSION="$MYOS_ROOT/target/.myos-glib-version"
MYOS_IMAGE_LIBS_VERSION="$MYOS_ROOT/target/.myos-image-libs-version"
MYOS_CAIRO_PANGO_VERSION="$MYOS_ROOT/target/.myos-cairo-pango-version"
MYOS_GTK3_VERSION="$MYOS_ROOT/target/.myos-gtk3-version"
MYOS_LIBSOUP_VERSION="$MYOS_ROOT/target/.myos-libsoup-version"
MYOS_SURF_VERSION="$MYOS_ROOT/target/.myos-surf-version"
MYOS_WEBKITGTK_SMOKE_VERSION="$MYOS_ROOT/target/.myos-webkitgtk-smoke-version"
MYOS_GLIB_TOOLS_VERSION="$MYOS_ROOT/target/.myos-glib-tools-version"
MYOS_IMAGE_LIBS_SMOKE_VERSION="$MYOS_ROOT/target/.myos-image-libs-smoke-version"
MYOS_CAIRO_PANGO_SMOKE_VERSION="$MYOS_ROOT/target/.myos-cairo-pango-smoke-version"
MYOS_GTK3_SMOKE_VERSION="$MYOS_ROOT/target/.myos-gtk3-smoke-version"
MYOS_LIBSOUP_SMOKE_VERSION="$MYOS_ROOT/target/.myos-libsoup-smoke-version"
MYOS_OPENSSL_VERSION="$MYOS_ROOT/target/.myos-openssl-version"
MYOS_ACME_VERSION="$MYOS_ROOT/target/.myos-acme-version"
MYOS_RUST_VERSION="$MYOS_ROOT/target/.myos-rust-version"
MYOS_DROPBEAR_VERSION_STAMP="$MYOS_ROOT/target/.myos-dropbear-version"
MYOS_OS_TEST_VERSION="$MYOS_ROOT/target/.myos-os-test-version"
MYOS_LINUX_COMPAT_VERSION="$MYOS_ROOT/target/.myos-linux-compat-version"
MYOS_GET_MYOS_VERSION="$MYOS_ROOT/target/.myos-get-myos-version"
MYOS_GET_ALPINE_VERSION="$MYOS_ROOT/target/.myos-get-alpine-version"

MYOS_SBASE_MANIFEST="$MYOS_ROOT/target/sbase-manifest-x86_64.txt"
MYOS_COREUTILS_MANIFEST="$MYOS_ROOT/target/coreutils-manifest-x86_64.txt"
MYOS_SBASE_MIN_BUILT=90

# Rust std is statically linked into uutils/ripgrep; include sysroot stamp.
# shellcheck source=toolchain/std/lib.sh
. "$MYOS_ROOT/toolchain/std/lib.sh"

# macOS bash 3.2 helpers live here; scripts source this file.
# Homebrew's llvm is keg-only, so ld.lld is often not on PATH. Probe the
# standard keg locations once, up front.
myos_ensure_llvm_bin() {
  if ! command -v ld.lld >/dev/null 2>&1; then
    for _elb_d in /opt/homebrew/opt/llvm/bin /usr/local/opt/llvm/bin; do
      if [ -x "$_elb_d/ld.lld" ]; then
        PATH="$_elb_d:$PATH"
        export PATH
        return 0
      fi
    done
    # Custom HOMEBREW_PREFIX or other brew location: ask brew itself.
    if command -v brew >/dev/null 2>&1; then
      _elb_d="$(brew --prefix llvm 2>/dev/null)/bin"
      if [ -x "$_elb_d/ld.lld" ]; then
        PATH="$_elb_d:$PATH"
        export PATH
        return 0
      fi
    fi
    echo 'ld.lld not found: brew install llvm, then export PATH="$(brew --prefix llvm)/bin:$PATH"' >&2
    return 1
  fi
}

myos_newlib_version_hash() (
  h="$(
    {
      echo "newlib_tag=$MYOS_NEWLIB_TAG"
      echo "riscv64_isa=$MYOS_RISCV64_ISA"
      find "$MYOS_ROOT/toolchain/newlib/libgloss/myos" "$MYOS_ROOT/toolchain/libmyos" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/toolchain/newlib/patch.sh"
      sha256sum "$MYOS_ROOT/toolchain/newlib/build.sh"
      sha256sum "$MYOS_ROOT/toolchain/newlib/build-libgloss.sh"
      sha256sum "$MYOS_ROOT/toolchain/newlib/tool-wrappers.sh"
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_newlib_prefix_ok() (
  arch="$1"
  triple="${arch}-unknown-myos"
  prefix="$MYOS_ROOT/target/newlib-${arch}/${triple}/lib"
  [ -f "$prefix/libc.a" ] && [ -f "$prefix/libgloss.a" ] && [ -f "$prefix/crt0.o" ] && [ -f "$prefix/crti.o" ] && [ -f "$prefix/crtn.o" ]
)

myos_newlib_is_current() {
  if myos_self_host; then
    myos_newlib_prefix_ok "$(uname -m)"
    return
  fi
  [ -f "$MYOS_NEWLIB_VERSION" ] \
    && [ "$(cat "$MYOS_NEWLIB_VERSION")" = "$(myos_newlib_version_hash)" ] \
    && myos_newlib_prefix_ok x86_64 \
    && myos_newlib_prefix_ok aarch64 \
    && myos_newlib_prefix_ok riscv64
}

# mlibc (toolchain/mlibc): its pins, its port files and the C both libcs
# share, all of it the input of the three sysroots.
myos_mlibc_version_hash() (
  h="$(
    {
      echo "riscv64_isa=$MYOS_RISCV64_ISA"
      find "$MYOS_ROOT/toolchain/mlibc" "$MYOS_ROOT/toolchain/libmyos" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crti-x86_64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crti-aarch64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crti-riscv64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crtn-x86_64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crtn-aarch64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/crtn-riscv64.S" \
        "$MYOS_ROOT/toolchain/newlib/libgloss/myos/sys/myos_extra.h"
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_mlibc_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_MLIBC_VERSION" ] \
      && [ "$(cat "$MYOS_MLIBC_VERSION")" = "$(myos_mlibc_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/mlibc-${arch}/lib/libc.a" ] && [ -f "$MYOS_ROOT/target/mlibc-${arch}/lib/crt0.o" ] \
      && [ -f "$MYOS_ROOT/target/mlibc-${arch}/shared/ld.so" ] && [ -f "$MYOS_ROOT/target/mlibc-${arch}/shared/libc.so" ] || return 1
  done
  return 0
)

# libc++, libc++abi and libunwind against mlibc (toolchain/libcxx): its
# pins and scripts, and mlibc's interface (a library port: what it
# compiles against, docs/ports.md "Cache keys"; its smoke is the mlibc
# smokes').
myos_libcxx_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      find "$MYOS_ROOT/toolchain/libcxx" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      # The flags the build takes (below).
      myos_fn_source myos_mlibc_hosted_cflags myos_libcxx_cxxflags
    } | myos_hash
  )"
  printf '%s' "$h"
)

# The arches it is built for: MYOS_LIBCXX_ARCHES (all by default; on
# myos, the one it runs on).
if myos_self_host; then
  MYOS_LIBCXX_ARCHES="$(uname -m)"
fi
MYOS_LIBCXX_ARCHES="${MYOS_LIBCXX_ARCHES:-x86_64 aarch64 riscv64}"
myos_libcxx_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_LIBCXX_VERSION" ] \
      && [ "$(cat "$MYOS_LIBCXX_VERSION")" = "$(myos_libcxx_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_LIBCXX_ARCHES; do
    [ -f "$MYOS_ROOT/target/libcxx-${arch}/lib/libc++.a" ] || return 1
  done
  return 0
)

# The arches the C programs (user/c) and the ports are built for: the one
# myos runs on, in a build on myos.
MYOS_ARCHES="x86_64 aarch64 riscv64"
if myos_self_host; then
  MYOS_ARCHES="$(uname -m)"
fi

myos_c_hello_version_hash() (
  h="$(
    {
      myos_newlib_version_hash
      sha256sum "$MYOS_ROOT/user/c/hello.c"
      sha256sum "$MYOS_ROOT/user/c/socket_smoke.c"
      sha256sum "$MYOS_ROOT/scripts/build-c-hello.sh"
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_c_hello_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_C_HELLO_VERSION" ] \
      && [ "$(cat "$MYOS_C_HELLO_VERSION")" = "$(myos_c_hello_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/c-hello-${arch}-unknown-none" ] \
      && [ -f "$MYOS_ROOT/target/c-socket_smoke-${arch}-unknown-none" ] || return 1
  done
  return 0
)

# get-myos (user/get-myos): its sources, the shared pkgtools, the build
# script, and what it links (newlib, zlib).
myos_get_myos_version_hash() (
  h="$(
    {
      sha256sum "$MYOS_ROOT/user/get-myos/get-myos.c" "$MYOS_ROOT/user/get-myos/pkgtools.c" \
        "$MYOS_ROOT/user/get-myos/pkgtools.h" "$MYOS_ROOT/user/get-myos/boot.c" \
        "$MYOS_ROOT/user/get-myos/boot.h" "$MYOS_ROOT/user/get-myos/build.sh"
      myos_dep_hash newlib
      myos_dep_hash zlib
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_get_myos_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_GET_MYOS_VERSION" ] \
      && [ "$(cat "$MYOS_GET_MYOS_VERSION")" = "$(myos_get_myos_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/get-myos-${arch}-unknown-none" ] || return 1
  done
  return 0
)

# get-alpine (packages/get-alpine): its source, get-myos's shared pkgtools,
# the build script, and what it links (newlib, zlib).
myos_get_alpine_version_hash() (
  h="$(
    {
      sha256sum "$MYOS_ROOT/packages/get-alpine/get-alpine.c" "$MYOS_ROOT/packages/get-alpine/build.sh" \
        "$MYOS_ROOT/user/get-myos/pkgtools.c" "$MYOS_ROOT/user/get-myos/pkgtools.h"
      myos_dep_hash newlib
      myos_dep_hash zlib
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_get_alpine_is_current() (
  [ -f "$MYOS_GET_ALPINE_VERSION" ] \
    && [ "$(cat "$MYOS_GET_ALPINE_VERSION")" = "$(myos_get_alpine_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/get-alpine-${arch}-unknown-none" ] || return 1
  done
  return 0
)

# The C smoke programs beside c-hello and socket_smoke (user/c, the
# `c-smokes` port): `name:source` words, built by scripts/build-c-smokes.sh.
MYOS_C_SMOKES="
  tcp-listen-smoke:user/c/tcp_listen_smoke.c
  pty-smoke:user/c/pty_smoke.c
  urandom-smoke:user/c/urandom_smoke.c
  tty-smoke:user/c/tty_smoke.c
  unix-smoke:user/c/unix_smoke.c
  fb-smoke:user/c/fb_smoke.c
  poll-smoke:user/c/poll_smoke.c
  kbd-smoke:user/c/kbd_smoke.c
  mouse-smoke:user/c/mouse_smoke.c
  uio-smoke:user/c/uio_smoke.c
  pthread-smoke:user/c/pthread_smoke.c
  netconv-smoke:user/c/netconv_smoke.c
  loopback-smoke:user/c/loopback_smoke.c
  child-smoke:user/c/child_smoke.c
  libc-smoke:user/c/libc_smoke.c
  sec:user/c/sec.c
  at-smoke:user/c/at_smoke.c
  fileio-smoke:user/c/fileio_smoke.c
  mmap-smoke:user/c/mmap_smoke.c
  bigimage-smoke:user/c/bigimage_smoke.c
  shm-smoke:user/c/shm_smoke.c
  fault-smoke:user/c/fault_smoke.c
  jit-smoke:user/c/jit_smoke.c
  ctor-smoke:user/c/ctor_smoke.c
  sched-smoke:user/c/sched_smoke.c
  memhog:user/c/memhog.c
  bench:user/c/bench.c
  evfd-smoke:user/c/evfd_smoke.c
  epoll-smoke:user/c/epoll_smoke.c
  sigfd-smoke:user/c/sigfd_smoke.c
  sigspin-smoke:user/c/sigspin_smoke.c
  sigexec-smoke:user/c/sigexec_smoke.c
  pcidev-smoke:user/c/pcidev_smoke.c
  tap-smoke:user/c/tap_smoke.c
  multihome-smoke:user/c/multihome_smoke.c
  ipv6-smoke:user/c/ipv6_smoke.c
  play:user/c/play.c
  battery:user/c/battery.c
"

# All the C smokes (scripts/build-c-smokes.sh): c-hello's inputs plus the
# other smoke sources and their build scripts.
myos_c_smokes_version_hash() (
  h="$(
    {
      myos_c_hello_version_hash
      for entry in $MYOS_C_SMOKES; do
        sha256sum "$MYOS_ROOT/${entry#*:}"
      done
      sha256sum "$MYOS_ROOT/scripts/build-c-smokes.sh"
    } | myos_hash
  )"
  printf '%s' "$h"
)
myos_c_smokes_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_C_SMOKES_VERSION" ] \
      && [ "$(cat "$MYOS_C_SMOKES_VERSION")" = "$(myos_c_smokes_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    # shellcheck disable=SC2086
    for bin in c-hello c-socket_smoke $(printf '%s\n' $MYOS_C_SMOKES | cut -d: -f1); do
      [ -f "$MYOS_ROOT/target/${bin}-${arch}-unknown-none" ] || return 1
    done
  done
  return 0
)

# The same programs against mlibc (user/c-mlibc, the `c-smokes-mlibc`
# port, `scripts/build-c-smokes.sh mlibc`): target/<name>-mlibc-<arch>-unknown-none,
# c-hello and socket_smoke included.
# The C smokes against mlibc and the C++ smoke against libc++
# (user/c-mlibc): programs, keyed on the whole of what they link.
myos_c_smokes_mlibc_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      sha256sum "$MYOS_ROOT/user/c/hello.c" "$MYOS_ROOT/user/c/socket_smoke.c"
      for entry in $MYOS_C_SMOKES; do
        sha256sum "$MYOS_ROOT/${entry#*:}"
      done
      sha256sum "$MYOS_ROOT/user/c-mlibc/cxx_smoke.cpp" "$MYOS_ROOT"/user/c-mlibc/dl_*.c
      sha256sum "$MYOS_ROOT/scripts/build-c-smokes.sh"
      myos_fn_source myos_libcxx_cxxflags myos_libcxx_link myos_mlibc_link myos_mlibc_link_dynamic myos_mlibc_link_shared
    } | myos_hash
  )"
  printf '%s' "$h"
)
myos_c_smokes_mlibc_is_current() (
  [ -f "$MYOS_C_SMOKES_MLIBC_VERSION" ] \
    && [ "$(cat "$MYOS_C_SMOKES_MLIBC_VERSION")" = "$(myos_c_smokes_mlibc_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    # shellcheck disable=SC2086
    for bin in cxx-smoke dl-smoke dl-smoke-lib dl-smoke-plugin c-hello c-socket_smoke $(printf '%s\n' $MYOS_C_SMOKES | cut -d: -f1); do
      [ -f "$MYOS_ROOT/target/${bin}-mlibc-${arch}-unknown-none" ] || return 1
    done
  done
  return 0
)

# The std-on-mlibc demo (user/std-mlibc): the sysroot, mlibc and its
# sources.
MYOS_STD_MLIBC_VERSION="$MYOS_ROOT/target/.myos-std-mlibc-version"
myos_std_mlibc_version_hash() (
  h="$(
    {
      # The sysroot by its sources, as every port over it: it has no output
      # hash (scripts/ci-registry.sh, has_outputs_key), and a key that
      # asked for one was undefined in every run, which built this port
      # again each time, in a second stage of its own.
      myos_sysroot_version_hash
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      find "$MYOS_ROOT/user/std-mlibc" \( -name target -o -name Cargo.lock \) -prune -o -type f -print0 \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags
    } | myos_hash
  )"
  printf '%s' "$h"
)
myos_std_mlibc_is_current() (
  [ -f "$MYOS_STD_MLIBC_VERSION" ] \
    && [ "$(cat "$MYOS_STD_MLIBC_VERSION")" = "$(myos_std_mlibc_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/std-mlibc-mix-${arch}-unknown-myos-mlibc" ] \
      && [ -f "$MYOS_ROOT/target/std-mlibc-unwind-${arch}-unknown-myos-mlibc" ] \
      && [ -f "$MYOS_ROOT/target/std-mlibc-unix-${arch}-unknown-myos-mlibc" ] \
      && [ -f "$MYOS_ROOT/target/std-mlibc-dylib-${arch}-unknown-myos-mlibc" ] \
      && [ -f "$MYOS_ROOT/target/std-mlibc-dylib-rt-${arch}-unknown-myos-mlibc" ] \
      && [ -f "$MYOS_ROOT/target/std-mlibc-dylib-plugin-${arch}-unknown-myos-mlibc" ] || return 1
  done
)

myos_sbase_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$MYOS_ROOT/ports/sbase/build.sh"
      sha256sum "$MYOS_ROOT/ports/sbase/prepare.sh"
      sha256sum "$MYOS_ROOT/ports/sbase/fetch.sh"
      sha256sum "$MYOS_ROOT/ports/sbase/bins.txt"
      find "$MYOS_ROOT/ports/sbase" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_sbase_manifest_count() (
  manifest="$1"
  [ -f "$manifest" ] || return 1
  wc -l <"$manifest" | tr -d ' '
)

# Names that land in a port manifest (skip blanks and # comments).
myos_bins_txt_count() (
  file="$1"
  [ -f "$file" ] || return 1
  grep -E -cve '^[[:space:]]*(#|$)' "$file"
)

myos_sbase_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_SBASE_VERSION" ] \
      && [ "$(cat "$MYOS_SBASE_VERSION")" = "$(myos_sbase_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    manifest="$MYOS_ROOT/target/sbase-manifest-${arch}.txt"
    count="$(myos_sbase_manifest_count "$manifest")" || return 1
    if [ "$count" -lt "$MYOS_SBASE_MIN_BUILT" ]; then
      return 1
    fi
    [ -f "$MYOS_ROOT/target/sbase-${arch}-unknown-none" ] || return 1
  done
)

myos_oksh_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$MYOS_ROOT/ports/oksh/build.sh"
      sha256sum "$MYOS_ROOT/ports/oksh/prepare.sh"
      sha256sum "$MYOS_ROOT/ports/oksh/fetch.sh"
      find "$MYOS_ROOT/ports/oksh" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_oksh_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_OKSH_VERSION" ] \
      && [ "$(cat "$MYOS_OKSH_VERSION")" = "$(myos_oksh_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/oksh-${arch}-unknown-none" ] || return 1
  done
)

myos_limine_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      find "$MYOS_ROOT/ports/limine" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_limine_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_LIMINE_VERSION" ] \
      && [ "$(cat "$MYOS_LIMINE_VERSION")" = "$(myos_limine_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/limine-${arch}-unknown-none" ] || return 1
  done
)

myos_ubase_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$MYOS_ROOT/ports/ubase/build.sh"
      sha256sum "$MYOS_ROOT/ports/ubase/prepare.sh"
      sha256sum "$MYOS_ROOT/ports/ubase/fetch.sh"
      sha256sum "$MYOS_ROOT/ports/ubase/bins.txt"
      find "$MYOS_ROOT/ports/ubase" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_ubase_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_UBASE_VERSION" ] \
      && [ "$(cat "$MYOS_UBASE_VERSION")" = "$(myos_ubase_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    manifest="$MYOS_ROOT/target/ubase-manifest-${arch}.txt"
    [ -f "$manifest" ] || return 1
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      path="${line#*:}"
      [ -f "$path" ] || return 1
    done <"$manifest"
    [ -f "$MYOS_ROOT/target/ubase-getty-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/ubase-login-${arch}-unknown-none" ] || return 1
  done
)

myos_coreutils_version_hash() (
  h="$(
    {
      # uutils links libstd from the myos sysroot: abi.rs etc. must bust this stamp
      # (d72287e a2=0 fix was skipped in CI: "uutils coreutils up to date").
      myos_sysroot_version_hash
      sha256sum "$MYOS_ROOT/packages/coreutils/build-uutils.sh"
      sha256sum "$MYOS_ROOT/packages/coreutils/build.sh"
      sha256sum "$MYOS_ROOT/packages/coreutils/prepare.sh"
      sha256sum "$MYOS_ROOT/packages/coreutils/versions.env"
      find "$MYOS_ROOT/packages/coreutils" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      find "$MYOS_ROOT/ports/crates/libc" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/packages/coreutils/bins.txt"
      sha256sum "$MYOS_ROOT/packages/coreutils/cargo-config.toml"
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_coreutils_manifest_count() (
  manifest="$1"
  [ -f "$manifest" ] || return 1
  wc -l <"$manifest" | tr -d ' '
)

myos_coreutils_is_current() (
  [ -f "$MYOS_COREUTILS_VERSION" ] \
    && [ "$(cat "$MYOS_COREUTILS_VERSION")" = "$(myos_coreutils_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    triple="${arch}-unknown-myos"
    manifest="$MYOS_ROOT/target/coreutils-manifest-${arch}.txt"
    count="$(myos_coreutils_manifest_count "$manifest")" || return 1
    expected="$(myos_bins_txt_count "$MYOS_ROOT/packages/coreutils/bins.txt")" || return 1
    if [ "$count" -lt "$expected" ]; then
      return 1
    fi
    [ -f "$MYOS_ROOT/target/coreutils-${triple}" ] || return 1
  done
)


myos_ripgrep_version_hash() (
  h="$(
    {
      sha256sum "$MYOS_ROOT/ports/ripgrep/build.sh"
      sha256sum "$MYOS_ROOT/ports/ripgrep/prepare.sh"
      sha256sum "$MYOS_ROOT/ports/ripgrep/fetch.sh"
      sha256sum "$MYOS_ROOT/ports/ripgrep/versions.env"
      sha256sum "$MYOS_ROOT/ports/ripgrep/cargo-config.toml"
      find "$MYOS_ROOT/ports/ripgrep" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_sysroot_version_hash
      myos_dep_hash newlib
      myos_dep_hash pcre2
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_ripgrep_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_RIPGREP_VERSION" ] \
      && [ "$(cat "$MYOS_RIPGREP_VERSION")" = "$(myos_ripgrep_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    triple="${arch}-unknown-myos"
    [ -f "$MYOS_ROOT/target/rg-${triple}" ] || return 1
  done
)


myos_dropbear_version_hash() {
  if [ -f "$MYOS_ROOT/ports/dropbear/versions.env" ]; then
    # shellcheck disable=SC1091
    . "$MYOS_ROOT/ports/dropbear/versions.env"
  fi
  _dvh_h="$(
    {
      echo "$MYOS_DROPBEAR_VERSION"
      sha256sum "$MYOS_ROOT/ports/dropbear/build.sh" \
        "$MYOS_ROOT/ports/dropbear/fetch.sh" \
        "$MYOS_ROOT/ports/dropbear/versions.env" \
        "$MYOS_ROOT/ports/dropbear/config-myos.h" \
        "$MYOS_ROOT/ports/dropbear/localoptions.h" \
        "$MYOS_ROOT/ports/dropbear/myos_compat.h" \
        "$MYOS_ROOT/ports/dropbear/prepare.sh" \
        "$MYOS_ROOT/ports/dropbear/myos_shims.c" \
        "$MYOS_ROOT/ports/dropbear/myos_builtins.c" \
        "$MYOS_ROOT"/ports/dropbear/*.myos.patch || true
      myos_dep_hash newlib
    } | myos_hash
  )"
  printf '%s' "$_dvh_h"
}

myos_dropbear_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_DROPBEAR_VERSION_STAMP" ] \
      && [ "$(cat "$MYOS_DROPBEAR_VERSION_STAMP")" = "$(myos_dropbear_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/dropbear-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/dbclient-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/dropbearkey-${arch}-unknown-none" ] || return 1
  done
  return 0
)

# Linux compatibility layer userspace (linux-compat/build.sh): musl and the
# Linux test binaries. Not the launcher, which has its own script and is
# part of the kernels bundle, nor get-alpine, a package.
myos_linux_compat_version_hash() (
  h="$(
    {
      sha256sum "$MYOS_ROOT/linux-compat/build.sh" || true
      find "$MYOS_ROOT/linux-compat/tests" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum 2>/dev/null || true
      myos_newlib_version_hash
      myos_zlib_version_hash
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_linux_compat_is_current() (
  [ -f "$MYOS_LINUX_COMPAT_VERSION" ] \
    && [ "$(cat "$MYOS_LINUX_COMPAT_VERSION")" = "$(myos_linux_compat_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/linux-smoke-${arch}-linux-musl" ] || return 1
    for f in "ld-musl-${arch}.so.1" libsmoke.so libsmoke2.so linux-dyn linux-nopie linux-dyn-nopie; do
      [ -f "$MYOS_ROOT/target/linux-compat/${arch}/$f" ] || return 1
    done
  done
  return 0
)

myos_curl_version_hash() {
  # curl's hash_curl() includes the CURL_VERSION value from versions.env.
  # Source it here so the registry stamp matches curl/build.sh's own gate.
  if [ -f "$MYOS_ROOT/ports/curl/versions.env" ]; then
    # shellcheck disable=SC1091
    . "$MYOS_ROOT/ports/curl/versions.env"
  fi
  _cvh_h="$(
    {
      # Mirror ports/curl/build.sh hash_curl() exactly so the registry stamp
      # matches the script own short-circuit (no apostrophes in comments:
      # macOS bash 3.2 mis-parses quotes inside command substitutions).
      echo "$CURL_VERSION"
      sha256sum "$MYOS_ROOT/ports/curl/build.sh" \
        "$MYOS_ROOT/ports/curl/fetch.sh" \
        "$MYOS_ROOT/ports/curl/versions.env" \
        "$MYOS_ROOT/ports/curl/config-myos.h" || true
      # Statically links LibreSSL: its inputs, not its build stamp (a job
      # that only pulls the artifacts lacks it).
      myos_dep_hash libressl
      myos_dep_hash newlib
    } | myos_hash
  )"
  printf '%s' "$_cvh_h"
}

# The stamp and the three ELFs: what a curl build produces.
myos_curl_elfs_current() (
  myos_self_host \
    || { [ -f "$MYOS_CURL_VERSION" ] \
      && [ "$(cat "$MYOS_CURL_VERSION")" = "$(myos_curl_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/curl-${arch}-unknown-none" ] || return 1
  done
)

# Every output of the port (PORT_OUTPUTS): the ELFs and the CA bundle the
# build fetches, which the image ships as /lib/cacert.pem. A registry
# package or a workspace without it is not current (the kernel bundle's
# check wants every port file, so a missing bundle rebuilt the kernels in
# every CI run); ports/curl/build.sh fetches it without rebuilding curl.
myos_curl_is_current() {
  myos_curl_elfs_current && [ -f "$MYOS_ROOT/target/cacert.pem" ]
}


myos_tcc_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$(myos_port_dir tcc)/build.sh"
      sha256sum "$(myos_port_dir tcc)/prepare.sh"
      sha256sum "$(myos_port_dir tcc)/fetch.sh"
      sha256sum "$(myos_port_dir tcc)/versions.env"
      find "$(myos_port_dir tcc)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/ports/sbase/trunctfdf2.c" 2>/dev/null
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_tcc_is_current() (
  [ -f "$MYOS_TCC_VERSION" ] \
    && [ "$(cat "$MYOS_TCC_VERSION")" = "$(myos_tcc_version_hash)" ] \
    && [ -f "$MYOS_ROOT/target/tcc-include/stddef.h" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    triple="${arch}-unknown-myos"
    [ -f "$MYOS_ROOT/target/tcc-${triple}" ] || return 1
    [ -f "$MYOS_ROOT/target/libtcc1-${triple}.a" ] || return 1
  done
)


myos_vim_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash ncurses
      sha256sum "$(myos_port_dir vim)/build.sh"
      sha256sum "$(myos_port_dir vim)/prepare.sh"
      sha256sum "$(myos_port_dir vim)/fetch.sh"
      sha256sum "$(myos_port_dir vim)/versions.env"
      find "$(myos_port_dir vim)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_vim_is_current() (
  [ -f "$MYOS_VIM_VERSION" ] \
    && [ "$(cat "$MYOS_VIM_VERSION")" = "$(myos_vim_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/vim-${arch}-unknown-none" ] || return 1
  done
  [ -f "$MYOS_ROOT/target/vim-runtime/defaults.vim" ] || return 1
)


myos_ncurses_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash mlibc
      sha256sum "$(myos_port_dir ncurses)/build.sh"
      sha256sum "$(myos_port_dir ncurses)/prepare.sh"
      sha256sum "$(myos_port_dir ncurses)/fetch.sh"
      sha256sum "$(myos_port_dir ncurses)/versions.env"
      find "$(myos_port_dir ncurses)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_ncurses_is_current() (
  [ -f "$MYOS_NCURSES_VERSION" ] \
    && [ "$(cat "$MYOS_NCURSES_VERSION")" = "$(myos_ncurses_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/ncurses-${arch}/lib/libncurses.a" ] || return 1
    [ -f "$MYOS_ROOT/target/ncurses-mlibc-${arch}/lib/libpanel.a" ] || return 1
  done
)

# clear: ncurses' progs/{clear,clear_cmd,tty_settings}.c linked against the
# ncurses library. No own source pin: fold in the ncurses hash, which already
# covers newlib, the ncurses source and its build.
myos_clear_version_hash() (
  h="$(
    {
      myos_dep_hash ncurses
      find "$(myos_port_dir clear)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_clear_is_current() (
  [ -f "$MYOS_CLEAR_VERSION" ] \
    && [ "$(cat "$MYOS_CLEAR_VERSION")" = "$(myos_clear_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/clear-${arch}-unknown-none" ] || return 1
  done
)


# The second C library, mlibc (toolchain/mlibc, docs/mlibc.md): a port opts
# in with PORT_LIBC=mlibc in its descriptor and is built against the
# sysroot target/mlibc-<arch> (include/, lib/) with these.
# myos_mlibc_cflags ARCH: the compiler's flags for a program against mlibc
# (clang for the bare target, as the newlib wrappers run it, with the
# arch's ISA, myos_arch_cflags).
myos_mlibc_cflags() (
  arch="$1"
  # mlibc's headers before clang's: freestanding, clang's limits.h does not
  # include the libc's after itself. Its stdc-predef.h first, as clang
  # includes glibc's on Linux (__STDC_ISO_10646__: wchar_t holds Unicode).
  printf '%s ' "--target=${arch}-unknown-none" -ffreestanding -fPIC -nostdinc \
    -isystem "$MYOS_ROOT/target/mlibc-${arch}/include" -isystem "$(clang -print-resource-dir)/include" \
    -include stdc-predef.h
  myos_arch_cflags "$arch"
  [ "$arch" = riscv64 ] && printf '%s ' -mno-relax
  return 0
)
# myos_mlibc_link ARCH OUT INPUT...: a static PIE of the INPUTs (objects,
# -L, -l) against mlibc, the way scripts/build-c-smokes.sh links against
# newlib: its crt0 first, then libc.a and the compiler builtins a program
# calls beside it (toolchain/mlibc/build.sh).
# myos_mlibc_hosted_cflags ARCH: myos_mlibc_cflags without -ffreestanding,
# for C++: a freestanding compile mangles main like any function, and
# libc++ takes it for a freestanding library (__STDC_HOSTED__ 0); mlibc is
# a hosted one.
myos_mlibc_hosted_cflags() (
  for f in $(myos_mlibc_cflags "$1"); do
    [ "$f" = -ffreestanding ] || printf '%s ' "$f"
  done
)

# myos_libcxx_cxxflags ARCH: the compiler's flags for C++ against libc++
# and mlibc (toolchain/libcxx): libc++'s headers before mlibc's and
# clang's, and _GNU_SOURCE, as g++ defines it for C++ on Linux: libc++'s
# headers call the *_l locale functions mlibc declares under it.
myos_libcxx_cxxflags() (
  arch="$1"
  printf '%s ' -nostdinc++ -isystem "$MYOS_ROOT/target/libcxx-${arch}/include/c++/v1" -D_GNU_SOURCE
  myos_mlibc_hosted_cflags "$arch"
)

# myos_libcxx_link ARCH OUT INPUT...: a static PIE of C++ INPUTs, with
# libc++ (libc++abi in it), libunwind and mlibc. With the .eh_frame index
# (PT_GNU_EH_FRAME), where libunwind finds a throw's frames through
# dl_iterate_phdr (clang's own link adds it; ld.lld alone does not).
myos_libcxx_link() (
  arch="$1" out="$2"
  shift 2
  myos_mlibc_link "$arch" "$out" --eh-frame-hdr "$@" -L"$MYOS_ROOT/target/libcxx-${arch}/lib" \
    --start-group -lc++ -lunwind --end-group
)

myos_mlibc_link() (
  arch="$1" out="$2" lib="$MYOS_ROOT/target/mlibc-$1/lib"
  shift 2
  ld.lld -pie --no-dynamic-linker --entry=_start -z max-page-size=4096 -o "$out" \
    "$lib/crt0.o" "$@" -L"$lib" -lc -lbuiltins
)

# myos_mlibc_link_dynamic ARCH OUT INPUT...: a program of the INPUTs against
# the shared mlibc (docs/mlibc.md "Shared objects"): the kernel starts it
# through /lib/ld.so, which loads libc.so and the objects it names. Its
# symbols are exported, for the objects it loads to call back into.
myos_mlibc_link_dynamic() (
  arch="$1" out="$2" root="$MYOS_ROOT/target/mlibc-$1"
  shift 2
  ld.lld -pie --dynamic-linker=/lib/ld.so --export-dynamic --entry=_start -z max-page-size=4096 \
    --hash-style=gnu -o "$out" "$root/lib/crt0.o" "$@" -L"$root/shared" -lc -L"$root/lib" -lbuiltins
)

# myos_mlibc_link_shared ARCH OUT INPUT...: a shared object of the INPUTs
# (compiled -fPIC, as everything is) against the shared mlibc.
myos_mlibc_link_shared() (
  arch="$1" out="$2" root="$MYOS_ROOT/target/mlibc-$1"
  shift 2
  ld.lld -shared -z max-page-size=4096 --hash-style=gnu -o "$out" "$@" \
    -L"$root/shared" -lc -L"$root/lib" -lbuiltins
)

# myos_write_cross_cc ARCH OUT [CFLAG...]: write OUT, a cc for autoconf
# and meson ports: clang against the port's libc's sysroot with the
# CFLAGs, and for a link ld.lld with crt0 and the libc the way
# scripts/build-c-smokes.sh links, so configure's link tests answer for
# myos (--build and --host differing keeps configure from running what it
# links). Not clang's own link: for a bare-metal target it hands it to the
# host's gcc on some triples and versions. The libc is newlib (with libgloss), or mlibc when
# PORT_LIBC is `mlibc`: the port's build script sources its port.env.
myos_write_cross_cc() {
  _myos_write_cross_driver c "$@"
}

# myos_write_cross_cxx ARCH OUT [CXXFLAG...]: the same for C++ against
# mlibc and libc++ (toolchain/libcxx): clang++ with myos_libcxx_cxxflags,
# and a link with libc++, libc++abi and libunwind as myos_libcxx_link's
# (a meson port's C++ compiler: harfbuzz).
myos_write_cross_cxx() (
  PORT_LIBC=mlibc
  _myos_write_cross_driver c++ "$@"
)

# myos_sh_quote WORD: WORD as one word of shell text (a flag in the cross
# driver below): as it is when plain, in single quotes otherwise.
myos_sh_quote() {
  case "$1" in
    ""|*[!A-Za-z0-9_./=+:,@%-]*) printf '%s\n' "$1" | sed "s/'/'\\\\''/g; 1s/^/'/; \$s/\$/'/" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

_myos_write_cross_driver() (
  lang="$1" arch="$2" out="$3"
  shift 3
  elf="${arch}-unknown-none"
  libc="${PORT_LIBC:-newlib}"
  sysroot="$MYOS_ROOT/target/newlib-${arch}/${arch}-unknown-myos"
  libs="--start-group -lc -lgloss -lg --end-group"
  compiler=clang extra="" flags=""
  base="--target=$elf $(myos_arch_cflags "$arch")-ffreestanding -fPIC -nostdinc"
  clanginc="$(clang -print-resource-dir)/include"
  incs="-isystem $clanginc -isystem $sysroot/include"
  for f in "$@"; do
    flags="$flags $(myos_sh_quote "$f")"
  done
  case "$libc" in
    newlib)
      # newlib's printf wants the long-double (binary128) conversions
      # these arches lack (the sbase port carries them).
      case "$arch" in
        aarch64|riscv64) extra="$out.helpers.o"
          # shellcheck disable=SC2046
          clang --target="$elf" $(myos_arch_cflags "$arch") -ffreestanding -fPIC -O2 \
            -isystem "$sysroot/include" -c "$MYOS_ROOT/ports/sbase/trunctfdf2.c" -o "$extra" ;;
      esac ;;
    mlibc)
      # The builtins archive of its sysroot has them (myos_mlibc_link).
      sysroot="$MYOS_ROOT/target/mlibc-${arch}"
      incs="-isystem $sysroot/include -isystem $clanginc -include stdc-predef.h" # myos_mlibc_cflags
      libs="-lc -lbuiltins"
      [ "$arch" = riscv64 ] && flags="$flags -mno-relax" ;;
    *) echo "error: PORT_LIBC=$libc: newlib or mlibc" >&2; return 1 ;;
  esac
  if [ "$lang" = c++ ]; then
    # Hosted (libc++ takes a freestanding compile for a freestanding
    # library), over libc++'s headers.
    compiler=clang++ base="" incs="$(myos_libcxx_cxxflags "$arch")"
    libs="--eh-frame-hdr -L$MYOS_ROOT/target/libcxx-${arch}/lib --start-group -lc++ -lunwind --end-group $libs"
  fi
  # No line of the driver is a lone `}`: myos_fn_source ends a function there.
  cat > "$out" <<EOC
#!/bin/sh
compiler=$compiler
sysroot=$sysroot
extra="$extra"
libs="$libs"
# The compiler with the flags of every compile.
compile() { "\$compiler" $base $incs$flags "\$@"; }
EOC
  cat >> "$out" <<'EOC'
# quote WORD: q is WORD as one word of shell text, for the lists below:
# strings of such words, which eval takes apart again.
sq() { printf '%s\n' "$1" | sed "s/'/'\\\\''/g; 1s/^/'/; \$s/\$/'/"; }
quote() { case "$1" in ""|*[!A-Za-z0-9_./=+:,@%-]*) q="$(sq "$1")" ;; *) q="$1" ;; esac; }
# Compiling, and the compiler's own queries (meson's --version).
for a in "$@"; do
  case "$a" in -c|-E|-S|-M|-MM|--version|-dumpversion|-dumpmachine) compile "$@"; exit ;; esac
done
# Linking: compile what is source here, then ld.lld, keeping the order of
# the objects, -L and -l.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
out=a.out
flags="" srcs="" inputs="" n=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -include|-isystem|-I|-D|-U|-x|-MF|-MT|-MQ) quote "$1"; flags="$flags $q"; quote "$2"; flags="$flags $q"; shift ;;
    *.c|*.cc|*.cpp|*.cxx) n=$((n + 1)); quote "$1"; srcs="$srcs $q"; quote "$tmp/$n.o"; inputs="$inputs $q" ;;
    -Wl,*) set -f; IFS=,
      for w in ${1#-Wl,}; do quote "$w"; inputs="$inputs $q"; done
      unset IFS; set +f ;;
    -Xlinker) quote "$2"; inputs="$inputs $q"; shift ;;
    -L*|-l*) quote "$1"; inputs="$inputs $q" ;;
    -pthread|-static|-rdynamic) ;;
    -*) quote "$1"; flags="$flags $q" ;;
    *) quote "$1"; inputs="$inputs $q" ;;
  esac
  shift
done
eval "set -- $srcs"
n=0
for s in "$@"; do
  n=$((n + 1))
  eval "compile $flags"' -c "$s" -o "$tmp/$n.o"' || exit 1
done
eval "set -- $inputs"
ld.lld -pie --no-dynamic-linker --entry=_start -z max-page-size=4096 -o "$out" \
  "$sysroot/lib/crt0.o" "$@" $extra \
  -L"$sysroot/lib" $libs
EOC
  chmod +x "$out"
)

# myos_mlibc_meson_cross ARCH DIR PKGCONFIG-DIR...: a meson cross build's
# files for an mlibc port in DIR: the cross compilers (DIR/cc, DIR/c++),
# x11-xft's mlibc stage's pkg-config files with /lib/x11, where an X
# package sees it, rewritten to the stage (DIR/x11-pc; empty for a build
# over no X stage, packages/libsoup's), and DIR/cross.txt,
# whose pkg-config path is the PKGCONFIG-DIRs, then DIR/x11-pc. GLib's
# tools run on the build host (packages/glib's host build): the machine
# file's binaries come first where meson's gnome module looks for them,
# before any GLib the build host has.
myos_mlibc_meson_cross() (
  arch="$1" dir="$2" cpu="$1" pc=""
  x11="$MYOS_ROOT/target/x11-xft-mlibc-${arch}/lib/x11" host="$MYOS_ROOT/target/glib-host/bin"
  shift 2
  mkdir -p "$dir/x11-pc"
  PORT_LIBC=mlibc myos_write_cross_cc "$arch" "$dir/cc" -O2
  myos_write_cross_cxx "$arch" "$dir/c++" -O2
  for f in "$x11"/lib/pkgconfig/*.pc "$x11"/share/pkgconfig/*.pc; do
    [ -f "$f" ] || continue
    sed "s#/lib/x11#$x11#g" "$f" >"$dir/x11-pc/${f##*/}"
  done
  for f in "$@" "$dir/x11-pc"; do
    pc="${pc:+$pc:}$f"
  done
  case "$arch" in aarch64) cpu=armv8-a ;; riscv64) cpu=rv64gc ;; esac
  cat >"$dir/cross.txt" <<EOC
[binaries]
c = '$dir/cc'
cpp = '$dir/c++'
ar = '${arch}-unknown-myos-ar'
strip = '${arch}-unknown-myos-strip'
pkg-config = 'pkg-config'
glib-compile-resources = '$host/glib-compile-resources'
glib-mkenums = '$host/glib-mkenums'
glib-genmarshal = '$host/glib-genmarshal'
glib-compile-schemas = '$host/glib-compile-schemas'
gdbus-codegen = '$host/gdbus-codegen'

[built-in options]
c_args = ['-D_GNU_SOURCE']
cpp_args = ['-D_GNU_SOURCE']
pkg_config_path = ''

[properties]
needs_exe_wrapper = true
pkg_config_libdir = '$pc'

[host_machine]
system = 'myos'
cpu_family = '$arch'
cpu = '$cpu'
endian = 'little'
EOC
)

# myos_mlibc_meson_build DIR SRC PREFIX [OPTION...]: SRC built with meson
# over DIR/cross.txt (myos_mlibc_meson_cross) in DIR/<SRC's name>, static
# (prefer_static: pkg-config --static, so a check links what a static
# library needs), and installed into PREFIX.
myos_mlibc_meson_build() (
  dir="$1" src="$2" prefix="$3" name="${2##*/}"
  shift 3
  meson setup "$dir/$name" "$src" --cross-file "$dir/cross.txt" \
    --prefix "$prefix" --libdir lib --includedir include --buildtype release \
    -Ddefault_library=static -Dprefer_static=true --wrap-mode=nofallback "$@" \
    >"$dir/$name-setup.log" 2>&1 || { tail -40 "$dir/$name-setup.log" >&2; return 1; }
  ninja -C "$dir/$name" install >"$dir/$name-ninja.log" 2>&1 \
    || { grep -n "error" "$dir/$name-ninja.log" | head -20 >&2; tail -20 "$dir/$name-ninja.log" >&2; return 1; }
  echo "$name -> $prefix"
)

myos_x11_libs_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash mlibc
      find "$(myos_port_dir x11-libs)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_x11_libs_is_current() (
  [ -f "$MYOS_X11_LIBS_VERSION" ] \
    && [ "$(cat "$MYOS_X11_LIBS_VERSION")" = "$(myos_x11_libs_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/x11-libs-${arch}/lib/x11/lib/libX11.a" ] || return 1
    [ -f "$MYOS_ROOT/target/x11-libs-mlibc-${arch}/lib/x11/lib/libXinerama.a" ] || return 1
    [ -f "$MYOS_ROOT/target/x11-smoke-${arch}-unknown-none" ] || return 1
  done
)

myos_tinyx_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-libs
      myos_dep_hash zlib
      find "$(myos_port_dir tinyx)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_tinyx_is_current() (
  [ -f "$MYOS_TINYX_VERSION" ] \
    && [ "$(cat "$MYOS_TINYX_VERSION")" = "$(myos_tinyx_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/xfbdev-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/tinyx-smoke-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/startx-${arch}-unknown-none" ] || return 1
  done
)

myos_x11_xft_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-libs
      find "$(myos_port_dir x11-xft)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_x11_xft_is_current() (
  [ -f "$MYOS_X11_XFT_VERSION" ] \
    && [ "$(cat "$MYOS_X11_XFT_VERSION")" = "$(myos_x11_xft_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/x11-xft-${arch}/lib/x11/lib/libXft.a" ] || return 1
    [ -f "$MYOS_ROOT/target/x11-xft-mlibc-${arch}/lib/x11/lib/libXft.a" ] || return 1
    [ -f "$MYOS_ROOT/target/xft-smoke-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/fc-match-${arch}-unknown-none" ] || return 1
  done
)

myos_x11_fonts_version_hash() (
  h="$(
    find "$(myos_port_dir x11-fonts)" -type f -print0 2>/dev/null \
      | sort -z | xargs -0 sha256sum | myos_hash
  )"
  printf '%s' "$h"
)

myos_x11_fonts_is_current() {
  [ -f "$MYOS_X11_FONTS_VERSION" ] \
    && [ "$(cat "$MYOS_X11_FONTS_VERSION")" = "$(myos_x11_fonts_version_hash)" ] \
    && [ -f "$MYOS_ROOT/target/x11-fonts/DejaVuSansMono.ttf" ]
}

# The source of the system as a package (packages/myos-src): every
# checked-in file is in it, so every one is in its key. (safe.directory:
# git refuses a checkout another user owns, CI's container.)
myos_myos_src_version_hash() (
  h="$(
    cd "$MYOS_ROOT" && git -c safe.directory="$MYOS_ROOT" ls-files -z \
      | xargs -0 sha256sum | myos_hash
  )"
  printf '%s' "$h"
)

myos_myos_src_is_current() {
  [ -f "$MYOS_MYOS_SRC_VERSION" ] \
    && [ "$(cat "$MYOS_MYOS_SRC_VERSION")" = "$(myos_myos_src_version_hash)" ] \
    && [ -f "$MYOS_ROOT/target/myos-src/Cargo.toml" ] \
    && [ -d "$MYOS_ROOT/target/myos-src/vendor" ]
}

myos_dwm_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-xft
      find "$(myos_port_dir dwm)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_dwm_is_current() (
  [ -f "$MYOS_DWM_VERSION" ] \
    && [ "$(cat "$MYOS_DWM_VERSION")" = "$(myos_dwm_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/dwm-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/dwm-smoke-${arch}-unknown-none" ] || return 1
  done
)

myos_st_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-xft
      find "$(myos_port_dir st)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_st_is_current() (
  [ -f "$MYOS_ST_VERSION" ] \
    && [ "$(cat "$MYOS_ST_VERSION")" = "$(myos_st_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/st-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/st-smoke-${arch}-unknown-none" ] || return 1
  done
)

myos_bottom_version_hash() (
  h="$(
    {
      # Rust: the std sysroot, and the myos libc/errno/rustix crates the
      # Rust ports share (packages/coreutils/prepare.sh); C: newlib (btm_smoke,
      # and libgloss behind the libc crate).
      myos_sysroot_version_hash
      myos_dep_hash newlib
      find "$(myos_port_dir bottom)" "$MYOS_ROOT/ports/crates/libc" \
        "$MYOS_ROOT/packages/coreutils/crates" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/packages/coreutils/prepare.sh" "$MYOS_ROOT/packages/coreutils/versions.env"
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_bottom_is_current() (
  [ -f "$MYOS_BOTTOM_VERSION" ] \
    && [ "$(cat "$MYOS_BOTTOM_VERSION")" = "$(myos_bottom_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/btm-${arch}-unknown-myos" ] || return 1
    [ -f "$MYOS_ROOT/target/btm-smoke-${arch}-unknown-none" ] || return 1
  done
)

myos_dmenu_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-xft
      find "$(myos_port_dir dmenu)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_dmenu_is_current() (
  [ -f "$MYOS_DMENU_VERSION" ] \
    && [ "$(cat "$MYOS_DMENU_VERSION")" = "$(myos_dmenu_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/dmenu-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/stest-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/dmenu-smoke-${arch}-unknown-none" ] || return 1
  done
  [ -f "$MYOS_ROOT/target/dmenu_run" ] && [ -f "$MYOS_ROOT/target/dmenu_path" ]
)

myos_x11_apps_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash x11-xft
      find "$(myos_port_dir x11-apps)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_x11_apps_is_current() (
  [ -f "$MYOS_X11_APPS_VERSION" ] \
    && [ "$(cat "$MYOS_X11_APPS_VERSION")" = "$(myos_x11_apps_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/xev-${arch}-unknown-none" ] || return 1
  done
)

myos_x11_dev_version_hash() (
  h="$(
    {
      myos_dep_hash x11-libs
      find "$(myos_port_dir x11-dev)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_x11_dev_is_current() (
  [ -f "$MYOS_X11_DEV_VERSION" ] \
    && [ "$(cat "$MYOS_X11_DEV_VERSION")" = "$(myos_x11_dev_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/x11-dev-${arch}/lib/x11/lib/libX11.a" ] || return 1
  done
)

# The llvm-libs port's development tree as a package: nothing but that
# port's outputs and the staging script.
myos_llvm_dev_version_hash() (
  h="$(
    {
      myos_dep_hash llvm-libs
      find "$(myos_port_dir llvm-dev)" -type f ! -name test.sh ! -name README.md -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_llvm_dev_is_current() (
  [ -f "$MYOS_LLVM_DEV_VERSION" ] \
    && [ "$(cat "$MYOS_LLVM_DEV_VERSION")" = "$(myos_llvm_dev_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/llvm-dev-${arch}/llvm-config" ] || return 1
  done
)

myos_zlib_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash mlibc
      sha256sum "$MYOS_ROOT/ports/zlib/build.sh"
      sha256sum "$MYOS_ROOT/ports/zlib/fetch.sh"
      sha256sum "$MYOS_ROOT/ports/zlib/versions.env"
      find "$MYOS_ROOT/ports/zlib" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_zlib_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_ZLIB_VERSION" ] \
      && [ "$(cat "$MYOS_ZLIB_VERSION")" = "$(myos_zlib_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/zlib-${arch}/lib/libz.a" ] || return 1
    # Against newlib alone, in a build on myos (ports/zlib/build.sh).
    myos_self_host || [ -f "$MYOS_ROOT/target/zlib-mlibc-${arch}/lib/libz.a" ] || return 1
  done
)

# LibreSSL: its pin, scripts, patch and source-list reader, and the two
# libcs it is built against.
myos_libressl_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash mlibc
      find "$MYOS_ROOT/ports/libressl" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

# What its build script builds: MYOS_LIBRESSL_ARCHES, for the libcs
# MYOS_LIBRESSL_LIBCS (all by default; on myos, what user/tls links).
if myos_self_host; then
  MYOS_LIBRESSL_ARCHES="$(uname -m)" MYOS_LIBRESSL_LIBCS=newlib
fi
: "${MYOS_LIBRESSL_ARCHES:=x86_64 aarch64 riscv64}" "${MYOS_LIBRESSL_LIBCS:=newlib mlibc}"

myos_libressl_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_LIBRESSL_VERSION" ] \
      && [ "$(cat "$MYOS_LIBRESSL_VERSION")" = "$(myos_libressl_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_LIBRESSL_ARCHES; do
    for libc in $MYOS_LIBRESSL_LIBCS; do
      dir="libressl-${arch}"
      [ "$libc" = newlib ] || dir="libressl-${libc}-${arch}"
      for lib in crypto ssl tls; do
        [ -f "$MYOS_ROOT/target/${dir}/lib/lib${lib}.a" ] || return 1
      done
      [ -f "$MYOS_ROOT/target/${dir}/include/tls.h" ] || return 1
    done
  done
)

myos_pcre2_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash mlibc
      find "$(myos_port_dir pcre2)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_pcre2_is_current() (
  myos_self_host \
    || { [ -f "$MYOS_PCRE2_VERSION" ] \
      && [ "$(cat "$MYOS_PCRE2_VERSION")" = "$(myos_pcre2_version_hash)" ]; } \
    || return 1
  for arch in $MYOS_ARCHES; do
    [ -f "$MYOS_ROOT/target/pcre2-${arch}/lib/libpcre2-8.a" ] || return 1
    myos_self_host || [ -f "$MYOS_ROOT/target/pcre2-mlibc-${arch}/lib/libpcre2-8.a" ] || return 1
  done
)

# nginx: its source pin, build script, config and patches, and what it
# links (newlib, zlib, PCRE2, LibreSSL).
myos_nginx_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash zlib
      myos_dep_hash pcre2
      myos_dep_hash libressl
      find "$(myos_port_dir nginx)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_nginx_is_current() (
  [ -f "$MYOS_NGINX_VERSION" ] \
    && [ "$(cat "$MYOS_NGINX_VERSION")" = "$(myos_nginx_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/nginx-${arch}-unknown-none" ] || return 1
  done
  [ -f "$MYOS_ROOT/target/nginx-conf/mime.types" ]
)

myos_git_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash zlib
      sha256sum "$(myos_port_dir git)/build.sh"
      sha256sum "$(myos_port_dir git)/prepare.sh"
      sha256sum "$(myos_port_dir git)/fetch.sh"
      sha256sum "$(myos_port_dir git)/versions.env"
      find "$(myos_port_dir git)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_git_elfs_present() (
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/git-${arch}-unknown-none" ] || return 1
  done
)

myos_git_is_current() {
  [ -f "$MYOS_GIT_VERSION" ] \
    && [ "$(cat "$MYOS_GIT_VERSION")" = "$(myos_git_version_hash)" ] \
    || return 1
  myos_git_elfs_present
}

myos_lynx_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash ncurses
      # versions.env content hashed below
      # shellcheck source=ports/lynx/versions.env
      # LYNX_VERSION may be unset when called from registry; hash the env file.
      sha256sum "$(myos_port_dir lynx)/versions.env"
      sha256sum "$(myos_port_dir lynx)/build.sh"
      sha256sum "$(myos_port_dir lynx)/prepare.sh"
      sha256sum "$(myos_port_dir lynx)/fetch.sh"
      # LibreSSL is a lynx build dependency: its inputs, not its build
      # stamp, which a job that only pulls the artifacts lacks.
      myos_dep_hash libressl
      find "$(myos_port_dir lynx)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_lynx_is_current() (
  [ -f "$MYOS_LYNX_VERSION" ] \
    && [ "$(cat "$MYOS_LYNX_VERSION")" = "$(myos_lynx_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/lynx-${arch}-unknown-none" ] || return 1
  done
)

myos_lua_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$(myos_port_dir lua)/versions.env"
      sha256sum "$(myos_port_dir lua)/build.sh"
      sha256sum "$(myos_port_dir lua)/fetch.sh"
      find "$(myos_port_dir lua)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_lua_is_current() (
  [ -f "$MYOS_LUA_VERSION" ] \
    && [ "$(cat "$MYOS_LUA_VERSION")" = "$(myos_lua_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/lua-${arch}-unknown-none" ] || return 1
  done
)

# awk (packages/awk): its pin and scripts, and newlib.
myos_awk_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      find "$(myos_port_dir awk)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_awk_is_current() (
  [ -f "$MYOS_AWK_VERSION" ] \
    && [ "$(cat "$MYOS_AWK_VERSION")" = "$(myos_awk_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/awk-${arch}-unknown-none" ] || return 1
  done
)

# samurai (packages/samurai), against mlibc: its pin and scripts, and mlibc.
myos_samurai_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      find "$(myos_port_dir samurai)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_samurai_is_current() (
  [ -f "$MYOS_SAMURAI_VERSION" ] \
    && [ "$(cat "$MYOS_SAMURAI_VERSION")" = "$(myos_samurai_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/samurai-${arch}-unknown-none" ] || return 1
  done
)

# patch (packages/patch), against mlibc: its pin and scripts, and mlibc.
myos_patch_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      find "$(myos_port_dir patch)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_patch_is_current() (
  [ -f "$MYOS_PATCH_VERSION" ] \
    && [ "$(cat "$MYOS_PATCH_VERSION")" = "$(myos_patch_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/patch-${arch}-unknown-none" ] || return 1
  done
)

# CMake (packages/cmake), against mlibc and libc++: its pin, patch and
# scripts, the two it links and the cross drivers it is compiled with.
myos_cmake_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      find "$(myos_port_dir cmake)" -type f ! -name test.sh ! -name README.md -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_cmake_is_current() (
  [ -f "$MYOS_CMAKE_VERSION" ] \
    && [ "$(cat "$MYOS_CMAKE_VERSION")" = "$(myos_cmake_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/cmake-${arch}/bin/cmake" ] || return 1
  done
)

# Meson (packages/meson), its source as an app: its pin and scripts.
myos_meson_version_hash() (
  h="$(
    find "$(myos_port_dir meson)" -type f -print0 2>/dev/null \
      | sort -z | xargs -0 sha256sum | myos_hash
  )"
  printf '%s' "$h"
)

myos_meson_is_current() {
  [ -f "$MYOS_MESON_VERSION" ] \
    && [ "$(cat "$MYOS_MESON_VERSION")" = "$(myos_meson_version_hash)" ] \
    && [ -f "$MYOS_ROOT/target/meson/meson.py" ]
}

# SQLite (packages/sqlite), against mlibc: its pin and scripts, and mlibc.
# SQLite (packages/sqlite), against mlibc: its pin and scripts, and
# mlibc's interface (a library port).
myos_sqlite_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      find "$(myos_port_dir sqlite)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_sqlite_is_current() (
  [ -f "$MYOS_SQLITE_VERSION" ] \
    && [ "$(cat "$MYOS_SQLITE_VERSION")" = "$(myos_sqlite_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/sqlite-mlibc-${arch}/lib/libsqlite3.a" ] || return 1
  done
)

# libedit (packages/libedit), against mlibc: its pin and scripts, mlibc's
# interface and the ncurses it compiles against (a library port).
myos_libedit_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash ncurses mlibc
      find "$(myos_port_dir libedit)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_libedit_is_current() (
  [ -f "$MYOS_LIBEDIT_VERSION" ] \
    && [ "$(cat "$MYOS_LIBEDIT_VERSION")" = "$(myos_libedit_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/libedit-mlibc-${arch}/lib/libedit.a" ] || return 1
  done
)

# GLib (packages/glib), against mlibc: its pins and scripts, mlibc's
# interface (a library port: what it compiles against, not the libc it
# never links; docs/ports.md "Cache keys"), the mlibc builds of zlib and
# PCRE2 and the compiler flags. Its programs are glib-tools' (below).
myos_glib_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash zlib mlibc
      myos_dep_hash pcre2 mlibc
      find "$(myos_port_dir glib)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      # The flags and the cc the build takes.
      myos_fn_source myos_mlibc_cflags myos_mlibc_hosted_cflags myos_write_cross_cc _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_glib_is_current() (
  [ -f "$MYOS_GLIB_VERSION" ] \
    && [ "$(cat "$MYOS_GLIB_VERSION")" = "$(myos_glib_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/glib-mlibc-${arch}/lib/libgio-2.0.a" ] || return 1
    [ -d "$MYOS_ROOT/target/glib-mlibc-${arch}/lib/gio-tool" ] || return 1
  done
  [ -x "$MYOS_ROOT/target/glib-host/bin/glib-compile-resources" ] \
    && [ -x "$MYOS_ROOT/target/glib-host/bin/glib-mkenums" ] \
    && [ -x "$MYOS_ROOT/target/glib-host/bin/gdbus-codegen" ]
)

# The image libraries (packages/image-libs), against mlibc: their pins and
# scripts, mlibc's interface (a library port), the mlibc builds of zlib and
# the X libraries and the compiler flags.
myos_image_libs_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash zlib mlibc
      myos_dep_hash x11-libs mlibc
      find "$(myos_port_dir image-libs)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_write_cross_cc _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_image_libs_is_current() (
  [ -f "$MYOS_IMAGE_LIBS_VERSION" ] \
    && [ "$(cat "$MYOS_IMAGE_LIBS_VERSION")" = "$(myos_image_libs_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/image-libs-mlibc-${arch}/lib/libpixman-1.a" ] || return 1
  done
)

# The text and drawing libraries (packages/cairo-pango), against mlibc:
# their pins and scripts, and the interfaces of what they compile against
# (a library port): mlibc, libc++, GLib, the image libraries, the X
# libraries and font stack; the compiler flags.
myos_cairo_pango_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash libcxx compile
      myos_dep_hash glib compile
      myos_dep_hash image-libs compile
      myos_dep_hash x11-xft mlibc
      find "$(myos_port_dir cairo-pango)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross myos_mlibc_meson_build
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_cairo_pango_is_current() (
  [ -f "$MYOS_CAIRO_PANGO_VERSION" ] \
    && [ "$(cat "$MYOS_CAIRO_PANGO_VERSION")" = "$(myos_cairo_pango_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/cairo-pango-mlibc-${arch}/lib/libpangocairo-1.0.a" ] || return 1
  done
)

# GTK 3 and ATK (packages/gtk3), against mlibc: their pins, patch and
# scripts, and the interfaces of what they compile against (a library
# port): mlibc, libc++, GLib, the image, text and drawing libraries, the
# X libraries and font stack.
myos_gtk3_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash libcxx compile
      myos_dep_hash glib compile
      myos_dep_hash image-libs compile
      myos_dep_hash cairo-pango compile
      myos_dep_hash x11-xft mlibc
      find "$(myos_port_dir gtk3)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_gtk3_is_current() (
  [ -f "$MYOS_GTK3_VERSION" ] \
    && [ "$(cat "$MYOS_GTK3_VERSION")" = "$(myos_gtk3_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/gtk3-mlibc-${arch}/lib/libgtk-3.a" ] || return 1
  done
)

# The network libraries (packages/libsoup), against mlibc: their pins,
# patch and scripts, and the interfaces of what they compile against (a
# library port): mlibc, libc++, GLib, LibreSSL, SQLite; the cross
# compilers and the meson helpers.
myos_libsoup_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash libcxx compile
      myos_dep_hash glib compile
      myos_dep_hash libressl mlibc
      myos_dep_hash sqlite compile
      find "$(myos_port_dir libsoup)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross myos_mlibc_meson_build
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_libsoup_is_current() (
  [ -f "$MYOS_LIBSOUP_VERSION" ] \
    && [ "$(cat "$MYOS_LIBSOUP_VERSION")" = "$(myos_libsoup_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/libsoup-mlibc-${arch}/lib/libsoup-3.0.a" ] || return 1
  done
)

# WebKitGTK (packages/webkitgtk), against mlibc: its pins, patches and
# scripts, cairo-pango's pins (its HarfBuzz is built again), and the
# interfaces of what it compiles against (a library port, docs/ports.md
# "Cache keys"): mlibc and libc++, GLib, the image, text and drawing
# libraries, the X libraries and font stack, GTK 3, libsoup (libsoup,
# libxml2, libpsl and nghttp2; not GIO's TLS backend or LibreSSL, which
# only its programs link: issue #664), SQLite, zlib; the cross compilers
# and meson helpers. A libc fix rebuilds none of it (#773), and a change
# to one of those interfaces only when it is to what the build read of it:
# the port keeps a requirement record (PORT_REQUIRES, "Requirement
# records" above), for which the key is in two halves.
myos_webkitgtk_dep_lines() {
  myos_dep_hash mlibc compile
  myos_dep_hash libcxx compile
  myos_dep_hash glib compile
  myos_dep_hash image-libs compile
  myos_dep_hash cairo-pango compile
  myos_dep_hash x11-xft mlibc
  myos_dep_hash gtk3 compile
  myos_dep_hash libsoup compile
  myos_dep_hash sqlite compile
  # (WebKit compiles against zlib itself, not only through GLib.)
  myos_dep_hash zlib mlibc
}
myos_webkitgtk_own_inputs() {
  find "$(myos_port_dir webkitgtk)" -type f -print0 2>/dev/null \
    | sort -z | xargs -0 sha256sum
  myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
    _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross myos_mlibc_meson_build
}
myos_webkitgtk_version_hash() (
  h="$({ myos_webkitgtk_dep_lines; myos_webkitgtk_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)

# Built an arch at a time (PORT_ARCH_JOBS): a stamp per arch, for the
# arches MYOS_WEBKITGTK_ARCHES lists (all by default).
myos_webkitgtk_is_current() (
  h="$(myos_webkitgtk_version_hash)"
  for arch in ${MYOS_WEBKITGTK_ARCHES:-x86_64 aarch64 riscv64}; do
    stamp="$MYOS_ROOT/target/.myos-webkitgtk-${arch}-version"
    [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$h" ] || return 1
    [ -f "$MYOS_ROOT/target/webkitgtk-mlibc-${arch}/lib/libwebkit2gtk-4.1.a" ] || return 1
  done
)

# LLVM, clang and lld compiled for myos (packages/llvm-libs), against mlibc
# and libc++: its patches and scripts, the LLVM pin (toolchain/libcxx's:
# one version in the tree) and the cross compilers its build writes; and
# what it compiles against of mlibc and libc++, their compile flavours. A
# change to those is seldom one to what the build read of them: the port
# keeps a requirement record (PORT_REQUIRES, "Requirement records" above),
# for which the key is in two halves.
myos_llvm_libs_dep_lines() {
  myos_dep_hash mlibc compile
  myos_dep_hash libcxx compile
}
myos_llvm_libs_own_inputs() {
  sha256sum "$MYOS_ROOT/toolchain/libcxx/versions.env"
  # Not its notes: they are not in what is built, and a rebuild is hours.
  find "$(myos_port_dir llvm-libs)" -type f ! -name README.md -print0 2>/dev/null \
    | sort -z | xargs -0 sha256sum
  myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
    _myos_write_cross_driver myos_sh_quote
}
myos_llvm_libs_version_hash() (
  h="$({ myos_llvm_libs_dep_lines; myos_llvm_libs_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)

# Built an arch at a time (PORT_ARCH_JOBS): a stamp per arch, for the
# arches MYOS_LLVM_LIBS_ARCHES lists (all by default).
if myos_self_host; then
  MYOS_LLVM_LIBS_ARCHES="$(uname -m)"
fi
MYOS_LLVM_LIBS_ARCHES="${MYOS_LLVM_LIBS_ARCHES:-x86_64 aarch64 riscv64}"
myos_llvm_libs_is_current() (
  h="$(myos_self_host || myos_llvm_libs_version_hash)"
  for arch in $MYOS_LLVM_LIBS_ARCHES; do
    stamp="$MYOS_ROOT/target/.myos-llvm-libs-${arch}-version"
    myos_self_host || { [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$h" ]; } || return 1
    [ -f "$MYOS_ROOT/target/llvm-libs-${arch}/link/inputs" ] || return 1
  done
)

# LLVM's compiler on myos (packages/llvm): the program linked from the
# llvm-libs port's objects and libraries, with the development tree it
# ships. Its script, and the whole of what it links and packages: mlibc,
# libc++ and that port; the cross compiler its link runs. A record of the
# lines (PORT_REQUIRES: a program's requirements are its dependencies
# whole) says which of them a relink is for.
myos_llvm_dep_lines() {
  myos_dep_hash mlibc
  myos_dep_hash libcxx
  myos_dep_hash llvm-libs
}
myos_llvm_own_inputs() {
  # Not its tests nor its notes: neither is in what is built.
  find "$(myos_port_dir llvm)" -type f ! -name test.sh ! -name README.md -print0 2>/dev/null \
    | sort -z | xargs -0 sha256sum
  myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
    _myos_write_cross_driver myos_sh_quote
}
myos_llvm_version_hash() (
  h="$({ myos_llvm_dep_lines; myos_llvm_own_inputs; } | myos_hash)"
  printf '%s' "$h"
)

# Built an arch at a time (PORT_ARCH_JOBS): a stamp per arch, for the
# arches MYOS_LLVM_ARCHES lists (all by default).
if myos_self_host; then
  MYOS_LLVM_ARCHES="$(uname -m)"
fi
MYOS_LLVM_ARCHES="${MYOS_LLVM_ARCHES:-x86_64 aarch64 riscv64}"
myos_llvm_is_current() (
  h="$(myos_self_host || myos_llvm_version_hash)"
  for arch in $MYOS_LLVM_ARCHES; do
    stamp="$MYOS_ROOT/target/.myos-llvm-${arch}-version"
    myos_self_host || { [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$h" ]; } || return 1
    [ -f "$MYOS_ROOT/target/llvm-${arch}/bin/llvm" ] || return 1
  done
)

# The Rust compiler and cargo for myos (packages/rustc): the pinned
# nightly (its source is that nightly's tarball), the port's pin, patches
# and scripts, the std's sources (its wiring is applied to the compiler's
# library/ and its libc patch to the vendored crate), and the whole of
# what the programs link: mlibc, libc++, LibreSSL and the llvm-libs
# port's LLVM libraries; the cross compilers its build writes.
myos_rustc_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash libressl mlibc
      myos_dep_hash llvm-libs
      myos_sysroot_version_hash
      sha256sum "$MYOS_ROOT/rust-toolchain.toml"
      # Not its tests nor its notes: neither is in what is built, and
      # a rebuild is hours.
      find "$(myos_port_dir rustc)" -type f ! -name test.sh ! -name README.md -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

# Built an arch at a time (PORT_ARCH_JOBS): a stamp per arch, for the
# arches MYOS_RUSTC_ARCHES lists (all by default).
if myos_self_host; then
  MYOS_RUSTC_ARCHES="$(uname -m)"
fi
MYOS_RUSTC_ARCHES="${MYOS_RUSTC_ARCHES:-x86_64 aarch64 riscv64}"
myos_rustc_is_current() (
  h="$(myos_self_host || myos_rustc_version_hash)"
  for arch in $MYOS_RUSTC_ARCHES; do
    stamp="$MYOS_ROOT/target/.myos-rustc-${arch}-version"
    myos_self_host || { [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$h" ]; } || return 1
    [ -f "$MYOS_ROOT/target/rustc-${arch}/bin/rustc" ] || return 1
    # No cargo from a build on myos yet (packages/rustc/build.sh).
    myos_self_host || [ -f "$MYOS_ROOT/target/rustc-${arch}/bin/cargo" ] || return 1
  done
)

# WebKitGTK's program (packages/webkitgtk-smoke), against mlibc: its
# sources, and the whole of what it links: mlibc and libc++, the WebKit
# archive (keyed on everything under it) and what WebKit leaves to its
# programs: libsoup whole (GIO's TLS backend) and LibreSSL.
myos_webkitgtk_smoke_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash webkitgtk
      myos_dep_hash libsoup
      myos_dep_hash libressl mlibc
      find "$(myos_port_dir webkitgtk-smoke)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_webkitgtk_smoke_is_current() (
  [ -f "$MYOS_WEBKITGTK_SMOKE_VERSION" ] \
    && [ "$(cat "$MYOS_WEBKITGTK_SMOKE_VERSION")" = "$(myos_webkitgtk_smoke_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/webkitgtk-smoke-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# surf (packages/surf), against mlibc: its pin, patch and scripts, and the
# whole of what it links: mlibc and libc++, the WebKit archive (keyed on
# everything under it) and what WebKit leaves to its programs: libsoup
# whole (GIO's TLS backend) and LibreSSL.
myos_surf_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash webkitgtk
      myos_dep_hash libsoup
      myos_dep_hash libressl mlibc
      find "$(myos_port_dir surf)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_surf_is_current() (
  [ -f "$MYOS_SURF_VERSION" ] \
    && [ "$(cat "$MYOS_SURF_VERSION")" = "$(myos_surf_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/surf-mlibc-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/surf-check-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# GLib's programs (packages/glib-tools), against mlibc: its sources, and
# the whole of what they link: mlibc, GLib's prefix (gio's objects among
# it), the mlibc builds of zlib and PCRE2; the cc.
myos_glib_tools_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash glib
      myos_dep_hash zlib mlibc
      myos_dep_hash pcre2 mlibc
      find "$(myos_port_dir glib-tools)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_write_cross_cc _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_glib_tools_is_current() (
  [ -f "$MYOS_GLIB_TOOLS_VERSION" ] \
    && [ "$(cat "$MYOS_GLIB_TOOLS_VERSION")" = "$(myos_glib_tools_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/glib-smoke-mlibc-${arch}-unknown-none" ] || return 1
    [ -f "$MYOS_ROOT/target/gio-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# The image libraries' smoke (packages/image-libs-smoke), against mlibc:
# its source, and the whole of what it links: mlibc, the image libraries,
# the mlibc builds of zlib and the X libraries; the cc.
myos_image_libs_smoke_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash image-libs
      myos_dep_hash zlib mlibc
      myos_dep_hash x11-libs mlibc
      find "$(myos_port_dir image-libs-smoke)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_write_cross_cc _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_image_libs_smoke_is_current() (
  [ -f "$MYOS_IMAGE_LIBS_SMOKE_VERSION" ] \
    && [ "$(cat "$MYOS_IMAGE_LIBS_SMOKE_VERSION")" = "$(myos_image_libs_smoke_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/image-smoke-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# The text and drawing libraries' smoke (packages/cairo-pango-smoke),
# against mlibc: its source, and the whole of what it links: mlibc and
# libc++, cairo-pango's prefix, GLib, the image libraries, the X libraries
# and font stack; the cross compilers.
myos_cairo_pango_smoke_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash cairo-pango
      myos_dep_hash glib
      myos_dep_hash image-libs
      myos_dep_hash x11-xft mlibc
      find "$(myos_port_dir cairo-pango-smoke)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_cairo_pango_smoke_is_current() (
  [ -f "$MYOS_CAIRO_PANGO_SMOKE_VERSION" ] \
    && [ "$(cat "$MYOS_CAIRO_PANGO_SMOKE_VERSION")" = "$(myos_cairo_pango_smoke_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/cairo-pango-smoke-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# GTK 3's smoke (packages/gtk3-smoke), against mlibc: its source, and the
# whole of what it links: mlibc and libc++, GTK 3's prefix, the text,
# image and X libraries, GLib; the cross compilers.
myos_gtk3_smoke_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash gtk3
      myos_dep_hash cairo-pango
      myos_dep_hash glib
      myos_dep_hash image-libs
      myos_dep_hash x11-xft mlibc
      find "$(myos_port_dir gtk3-smoke)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_gtk3_smoke_is_current() (
  [ -f "$MYOS_GTK3_SMOKE_VERSION" ] \
    && [ "$(cat "$MYOS_GTK3_SMOKE_VERSION")" = "$(myos_gtk3_smoke_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/gtk3-smoke-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# The network libraries' smoke (packages/libsoup-smoke), against mlibc:
# its source, and the whole of what it links: mlibc and libc++, libsoup's
# prefix (GIO's TLS backend among it), GLib, LibreSSL, SQLite; the cc.
myos_libsoup_smoke_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash libsoup
      myos_dep_hash glib
      myos_dep_hash libressl mlibc
      myos_dep_hash sqlite
      find "$(myos_port_dir libsoup-smoke)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_write_cross_cc _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_libsoup_smoke_is_current() (
  [ -f "$MYOS_LIBSOUP_SMOKE_VERSION" ] \
    && [ "$(cat "$MYOS_LIBSOUP_SMOKE_VERSION")" = "$(myos_libsoup_smoke_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/libsoup-smoke-mlibc-${arch}-unknown-none" ] || return 1
  done
)

# CPython (packages/python), against mlibc: its sysroot's hash, zlib's pin
# (the module's zlib is built from that source), the libraries of its other
# modules (LibreSSL, ncurses, SQLite, libedit) and the port's files.
myos_python_version_hash() (
  h="$(
    {
      myos_dep_hash mlibc
      sha256sum "$(myos_port_dir zlib)/versions.env"
      myos_dep_hash libressl mlibc
      myos_dep_hash ncurses mlibc
      myos_dep_hash sqlite
      myos_dep_hash libedit
      find "$(myos_port_dir python)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_python_outputs_present() (
  for arch in x86_64 aarch64 riscv64; do
    [ -x "$MYOS_ROOT/target/python-${arch}/usr/bin/python3.13" ] || return 1
  done
)

myos_python_is_current() {
  [ -f "$MYOS_PYTHON_VERSION" ] \
    && [ "$(cat "$MYOS_PYTHON_VERSION")" = "$(myos_python_version_hash)" ] \
    && myos_python_outputs_present
}

myos_openssl_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      myos_dep_hash libressl
      find "$(myos_port_dir openssl)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_openssl_is_current() (
  [ -f "$MYOS_OPENSSL_VERSION" ] \
    && [ "$(cat "$MYOS_OPENSSL_VERSION")" = "$(myos_openssl_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/openssl-${arch}-unknown-none" ] || return 1
  done
  [ -f "$MYOS_ROOT/target/openssl-src/openssl.cnf" ] || return 1
)

# acme is a shell script: no toolchain in its hash.
myos_acme_version_hash() (
  h="$(
    find "$(myos_port_dir acme)" -type f -print0 2>/dev/null \
      | sort -z | xargs -0 sha256sum | myos_hash
  )"
  printf '%s' "$h"
)

myos_acme_is_current() {
  [ -f "$MYOS_ACME_VERSION" ] \
    && [ "$(cat "$MYOS_ACME_VERSION")" = "$(myos_acme_version_hash)" ] \
    || return 1
  [ -f "$MYOS_ROOT/target/acme-app/lib/acme/acme.sh" ] && [ -f "$MYOS_ROOT/target/acme-app/bin/custom/acme" ]
}

# rust copies the sysroot's std and fills in its script: the sysroot and the
# package's files.
myos_rust_version_hash() (
  h="$(
    {
      myos_sysroot_version_hash
      find "$(myos_port_dir rust)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_rust_is_current() (
  [ -f "$MYOS_RUST_VERSION" ] \
    && [ "$(cat "$MYOS_RUST_VERSION")" = "$(myos_rust_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/rust-$arch/bin/custom/rust" ] || return 1
  done
)

myos_make_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      find "$(myos_port_dir make)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/ports/sbase/trunctfdf2.c" 2>/dev/null
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_make_is_current() (
  [ -f "$MYOS_MAKE_VERSION" ] \
    && [ "$(cat "$MYOS_MAKE_VERSION")" = "$(myos_make_version_hash)" ] \
    || return 1
  for arch in x86_64 aarch64 riscv64; do
    [ -f "$MYOS_ROOT/target/make-${arch}-unknown-none" ] || return 1
  done
)

myos_os_test_version_hash() (
  h="$(
    {
      myos_dep_hash newlib
      sha256sum "$(myos_port_dir os-test)/versions.env"
      sha256sum "$(myos_port_dir os-test)/build.sh"
      sha256sum "$(myos_port_dir os-test)/fetch.sh"
      sha256sum "$(myos_port_dir os-test)/prebuild-basic-smoke.sh"
      find "$(myos_port_dir os-test)/overlay" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      sha256sum "$MYOS_ROOT/ports/sbase/trunctfdf2.c" 2>/dev/null
    } | myos_hash
  )"
  printf '%s' "$h"
)

myos_os_test_is_current() (
  [ -f "$MYOS_OS_TEST_VERSION" ] \
    && [ "$(cat "$MYOS_OS_TEST_VERSION")" = "$(myos_os_test_version_hash)" ] \
    || return 1
  [ -f "$MYOS_ROOT/target/os-test-embed/basic/ctype/isalnum.c" ] || return 1
  for arch in x86_64 aarch64 riscv64; do
    marker="$MYOS_ROOT/target/os-test-prebuilt/${arch}/basic/arpa_inet/htons"
    [ -f "$marker" ] || return 1
  done
)
