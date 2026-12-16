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
# pull request). The file's content, not the host's compiler, so a local
# clone on another Ubuntu still pulls what CI built (`AGENTS.md`, "Fast
# local setup").
# A key has two halves, which the requirement records tell apart
# ("Requirement records", below): the lines of the ports it is built
# against (myos_dep_hash's) and the rest, the port's own. With
# `_myos_hash_mode` set, a key function gives one of them instead of the
# key, whatever it hashes and in whatever order: `lines`, the lines
# themselves, a space after each (of the keys it holds too, a function
# that adds another port's key to its own); `own`, a hash of the rest (with
# `keys=`, without the Dockerfile: the image is the tools of the build).
myos_hash() (
  case "${_myos_hash_mode:-}" in
    lines)
      { grep -o -E '(outputs(-[a-z]+)?:[A-Za-z0-9_.+-]+(:[a-z0-9_]+)?:[0-9a-f]{64}|dep-hash-unknown:[A-Za-z0-9_.+-]+)' || true; } \
        | tr '\n' ' '
      return 0 ;;
    own)
      { echo "keys=outputs-2"; cat; } \
        | awk -v root="$MYOS_ROOT/" '{ i = index($0, root); if (i) $0 = substr($0, 1, i - 1) substr($0, i + length(root)) } 1' \
        | sha256sum | awk '{print $1}'
      return 0 ;;
  esac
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
# Of a port built an arch at a time, every piece whose outputs are known;
# one that is not known leaves the key undefined, unless the key is of a
# port built an arch at a time too, asked for other arches than that
# piece's (`_myos_hash_arches`, which the key function of such a port
# sets to its MYOS_<NAME>_ARCHES): a build of rustc for x86_64 alone, over
# an LLVM built for x86_64 alone, has a key, and takes nothing of the
# others. (The key it has with all of them known is CI's.)
myos_dep_hash() {
  # For one half of a key (myos_hash): no line in the port's own, and
  # the lines as they are in the other, each from the dependency's whole
  # key.
  case "${_myos_hash_mode:-}" in
    own) return 0 ;;
    lines)
      (_myos_hash_mode=""; myos_dep_hash "$@")
      return 0 ;;
  esac
  _dh_name="$1" _dh_flavour="${2:-}" _dh_lines=""
  _dh_fn="myos_$(printf '%s' "$_dh_name" | tr - _)_version_hash"
  if ! command -v "$_dh_fn" >/dev/null 2>&1; then
    echo "error: no function $_dh_fn (scripts/myos-c-userspace-lib.sh)" >&2
    printf 'dep-hash-unknown:%s\n' "$_dh_name"
    return 0
  fi
  # (Its key is its own: asked as the dependency itself would ask it.)
  _dh_vh="$(_myos_hash_arches=""; "$_dh_fn")"
  case "$_dh_vh" in
    ""|unknown-*)
      printf 'dep-hash-unknown:%s\n' "$_dh_name"
      return 0 ;;
  esac
  myos_ports_lib
  for _dh_piece in $(myos_port_jobs "$_dh_name"); do
    if ! _dh_h="$(myos_piece_output_hash "$_dh_piece" "$_dh_vh")" || [ -z "$_dh_h" ]; then
      case "$_dh_piece:${_myos_hash_arches:+some}" in
        *:*:some)
          case " $_myos_hash_arches " in
            *" ${_dh_piece#*:} "*) ;;
            *) continue ;;
          esac ;;
      esac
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
# every port over it, and breaks none; one with a fix in a function
# changed what the programs over it link, and nothing they were compiled
# against. So every port keeps a **requirement record** beside its
# outputs, target/.myos-<name>[-<arch>]-requires (scripts/requires.py):
# what its build took of each port its key names (the headers its
# compiles read, as their declarations, and the names their sources saw;
# the symbols its archives leave to them; their other files), how each
# of its programs was linked (the link, kept as it ran and proved by
# running it again; the objects it read in the store,
# target/.myos-<name>[-<arch>]-relink), and which of its outputs are a
# dependency's file as it is.
#
# No build script says a word of it: a port's build script sources this
# file, and that is where its build is taken in hand (myos_port_hook, the
# last line of this file), so a script reads as it did before there were
# records, and its key is the one it had. For a port that is not current,
# the hook asks the record of the
# build that is under target/ (the one before, or the registry's last
# from the same sources: scripts/ci-registry.sh) whether the ports under
# it as they are now still supply what that build required, each on its
# own. What is said is one of four, with the requirement that decides:
# `reuse` (nothing to do), `relink` (the programs that read a changed
# archive are linked again from the store), `repackage` (the copies of a
# changed file are copied again), and after any of the three the stamp is
# the key of now, which the script's own test then finds; or `recompile`,
# and the script runs as it always did, as a child of this one, watched:
# its compiles log the headers they read, its links are kept, and the
# record of what it made is written when it ends. A port without a record
# is built. docs/ports.md, "Requirement records".

# The requirement record of a piece (a port, or `<name>:<arch>`), and the
# store of the objects its links read.
myos_requires_stamp() (
  printf '%s/target/.myos-%s-requires\n' "$MYOS_ROOT" "$(printf '%s' "$1" | tr : -)"
)
myos_requires_store() (
  printf '%s/target/.myos-%s-relink\n' "$MYOS_ROOT" "$(printf '%s' "$1" | tr : -)"
)

# The lines of port NAME's key that are of the ports it builds against
# (`outputs[-<flavour>]:<piece>:<hash>`, or `dep-hash-unknown:<port>`),
# one a line, and the hash of the rest of the key: its own sources,
# wherever the checkout is and whatever the CI image (myos_hash).
myos_key_lines() (
  _myos_hash_mode=lines
  "myos_$(printf '%s' "$1" | tr - _)_version_hash" | tr ' ' '\n' \
    | awk '/^(outputs|dep-hash-unknown)/ && !seen[$0]++'
)
myos_key_own() (
  _myos_hash_mode=own
  "myos_$(printf '%s' "$1" | tr - _)_version_hash"
)

# The pieces of port NAME this run is of: the port, or one per arch of a
# port built an arch at a time, of the arches MYOS_<NAME>_ARCHES lists.
myos_port_pieces() (
  myos_ports_lib
  eval "only=\"\${MYOS_$(printf '%s' "$1" | tr '[:lower:]-' '[:upper:]_')_ARCHES:-}\""
  for piece in $(myos_port_jobs "$1"); do
    case "$piece" in
      *:*) case " ${only:-${piece#*:}} " in *" ${piece#*:} "*) ;; *) continue ;; esac ;;
    esac
    echo "$piece"
  done
)

# The outputs of port NAME (of ARCH alone when given) without its stamps.
myos_requires_outputs() (
  # shellcheck disable=SC2086
  myos_port_outputs "$1" ${2:-} \
    | grep -v -e '/\.myos-[^/]*-version$' -e '/\.myos-[^/]*-outputs$' -e '/\.myos-[^/]*-requires$' || true
)

# What is whose, for scripts/requires.py: the lines of PIECE's key and the
# outputs they are of (`root`: a flavour's files where the line is of
# one; of PIECE's arch alone for a piece that is one arch of a port), the
# CI image, PIECE's own outputs, and with a second argument every other
# port's (what a record is written from).
myos_requires_spec() (
  piece="$1" name="${1%%:*}" arch="" named=" "
  case "$piece" in *:*) arch="${piece#*:}" ;; esac
  myos_ports_lib
  printf 'image %s\n' "$(sha256sum "$MYOS_ROOT/Dockerfile" | awk '{print $1}')"
  for line in $(myos_key_lines "$name"); do
    case "$line" in
      dep-hash-unknown:*)
        echo "line $line"
        continue ;;
    esac
    of="${line#*:}" of="${of%:*}" flavour="${line%%:*}"
    dep="${of%%:*}" dep_arch=""
    case "$of" in *:*) dep_arch="${of#*:}" ;; esac
    # Of a dependency built an arch at a time, an arch of a port takes
    # its own arch's build.
    if [ -n "$arch" ] && [ -n "$dep_arch" ] && [ "$dep_arch" != "$arch" ]; then
      continue
    fi
    echo "line $line"
    named="$named$dep "
    case "$flavour" in
      outputs-mlibc) myos_requires_outputs "$dep" "${dep_arch:-$arch}" | { myos_outputs_flavour_filter mlibc || true; } ;;
      outputs-newlib) myos_requires_outputs "$dep" "${dep_arch:-$arch}" | { myos_outputs_flavour_filter newlib || true; } ;;
      *) myos_requires_outputs "$dep" "${dep_arch:-$arch}" ;;
    esac | sed "s|^|root $of |"
  done
  myos_requires_outputs "$name" "$arch" | sed 's/^/own /'
  if [ -n "${2:-}" ]; then
    for other in $(myos_port_names all); do
      case "$named" in *" $other "*) continue ;; esac
      [ "$other" = "$name" ] || myos_requires_outputs "$other" "$arch" | sed "s|^|other $other |"
    done
  fi
)

# One line of what was decided for a piece and why, to the build's output
# and to the job's summary in CI.
myos_requires_say() (
  echo "==> $1: $2: $3"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "- \`$1\`: **$2**: $3" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
)

# After the build of PIECE, watched in DIR (myos_port_hook): its record,
# and the store of what its links read.
myos_requires_record() (
  piece="$1" dir="$2" name="${1%%:*}"
  key="$("myos_$(printf '%s' "$name" | tr - _)_version_hash")"
  rec="$(myos_requires_stamp "$piece")"
  set -- --out "$rec" --piece "$piece" --own "$(myos_key_own "$name")" --key "$key" \
    --build "$dir" --store "$(myos_requires_store "$piece")"
  [ ! -f "$rec.before" ] || set -- "$@" --before "$rec.before"
  told="$(myos_requires_spec "$piece" all | python3 "$MYOS_ROOT/scripts/requires.py" record "$@")" || return 1
  rm -f "$rec.before"
  echo "==> $piece: recorded what its build required: $told"
)

# Before PIECE is built again: its record and its store go (what the
# build writes is no longer what they are of). The headers the record
# requires are kept beside it, target/.myos-<piece>-requires.before, for
# the record of the build to come: a script that builds in a tree it
# kept compiles what changed, the compilers' log is of those compiles,
# and the objects of the others are still what the build before made of
# the headers it read. A piece built before with no record (before there
# were records, or by a build nothing watched) has all the headers of
# every port required as they are, `H *`: nothing says what it read.
# (Until a build makes every directory it compiles and links in: that one
# started from nothing, and its record is of itself alone, whatever is
# kept here. requires.py, from_nothing.)
myos_requires_forget() (
  piece="$1" arch=""
  case "$piece" in *:*) arch="${piece#*:}" ;; esac
  rec="$(myos_requires_stamp "$piece")"
  if [ -f "$rec" ] && [ -e "$rec.pulled" ]; then
    # The registry's build, where the piece was never built: the build
    # to come starts from nothing, and its record is of itself alone.
    :
  elif [ -f "$rec" ]; then
    python3 "$MYOS_ROOT/scripts/requires.py" carry "$rec" "$rec.before" || echo 'H *' >>"$rec.before"
  elif [ ! -f "$rec.before" ]; then
    myos_ports_lib
    myos_port_load "${piece%%:*}"
    # shellcheck disable=SC2086
    [ ! -e "$MYOS_ROOT/$(myos_port_stamp $arch)" ] || echo 'H *' >"$rec.before"
  fi
  rm -rf "$rec" "$rec.pulled" "$(myos_requires_store "$piece")"
)

# What a watched build of port NAME that did not end with its records
# left in DIR: the headers its compiles read, to every piece's (their
# objects are in the tree the next build goes on from).
myos_requires_leftover() (
  [ -d "$2" ] || return 0
  myos_ports_lib
  for piece in $(myos_port_jobs "$1"); do
    before="$(myos_requires_stamp "$piece").before"
    python3 "$MYOS_ROOT/scripts/requires.py" carry-log "$2/headers" "$before" || echo 'H *' >>"$before"
  done
)

# What a build script asks the registry (scripts/ci-registry.sh
# pull-candidate, pull-store): 1 when it has none, and when it is not
# to be asked (MYOS_CI_REGISTRY_PULL 0 or false: a build with no
# network).
myos_requires_registry() (
  case "${MYOS_CI_REGISTRY_PULL:-}" in
    0|false|FALSE|no|NO) return 1 ;;
  esac
  "$MYOS_ROOT/scripts/ci-registry.sh" "$@" >&2
)

# Whether what is under target/ of PIECE, built for other keys of its
# dependencies than they have now, still serves: 0, and its stamp is the
# key of now (reused as it is, or with its programs linked and its
# copies made again), or 1 and the piece must be built. Either way the
# answer is printed with its reason. Never 0 for a piece without a
# record, with an output missing, or whose own sources changed; 0 when
# the key changed by the CI image alone. The store of a build the
# registry has is fetched when a link needs it (scripts/ci-registry.sh
# pull-store).
myos_requires_revalidate() (
  piece="$1" name="${1%%:*}" arch=""
  case "$piece" in *:*) arch="${piece#*:}" ;; esac
  myos_ports_lib
  rec="$(myos_requires_stamp "$piece")" store="$(myos_requires_store "$piece")"
  key="$("myos_$(printf '%s' "$name" | tr - _)_version_hash")"
  case "$key" in
    ""|unknown-*)
      myos_requires_say "$piece" recompile "the outputs of a port it builds against are not known"
      return 1 ;;
  esac
  own="$(myos_key_own "$name")"
  myos_port_load "$name"
  # shellcheck disable=SC2086
  stamp="$MYOS_ROOT/$(myos_port_stamp $arch)"
  # No build from these sources here: the registry's last, if it has one.
  if ! { [ -f "$rec" ] && grep -F -x "own $own" "$rec" >/dev/null; }; then
    why="no build from its sources as they are, here or in the registry"
    [ ! -f "$rec" ] || why="its own sources changed"
    # (Built here before: by its stamp, or by the record of a build
    # whose stamp was taken away.)
    here=""
    { [ ! -e "$stamp" ] && [ ! -f "$rec" ]; } || here=1
    if ! myos_requires_registry pull-candidate "$piece"; then
      myos_requires_say "$piece" recompile "$why"
      return 1
    fi
    # (Where the piece was never built, no tree holds objects of the
    # build this record is of: myos_requires_forget.)
    [ -n "$here" ] || : >"$rec.pulled"
  fi
  # (A stamp taken away is how a build is asked for.)
  if [ ! -e "$stamp" ]; then
    myos_requires_say "$piece" recompile "it has no stamp"
    return 1
  fi
  spec="$(myos_requires_spec "$piece")"
  set -- --record "$rec" --piece "$piece" --own "$own" --store "$store" --stamp "$(cat "$stamp")" --key "$key"
  status=0
  told="$(printf '%s\n' "$spec" | python3 "$MYOS_ROOT/scripts/requires.py" check "$@")" || status=$?
  if [ "$status" = 3 ]; then
    status=0
    if [ -n "${told#store: }" ] && myos_requires_registry pull-store "$piece" "${told#store: }"; then
      told="$(printf '%s\n' "$spec" | python3 "$MYOS_ROOT/scripts/requires.py" check "$@")" || status=$?
    else
      status=1 told="recompile: a dependency changed what its programs link, and the objects to link them again are not here"
    fi
  fi
  case "$status:$told" in
    0:reuse:*|0:relink:*|0:repackage:*) ;;
    1:recompile:*)
      myos_requires_say "$piece" recompile "${told#*: }"
      return 1 ;;
    *)
      myos_requires_say "$piece" recompile "its record could not be checked"
      return 1 ;;
  esac
  printf '%s' "$key" >"$stamp.tmp.$$"
  mv -f "$stamp.tmp.$$" "$stamp"
  if ! myos_piece_is_current "$piece"; then
    rm -f "$stamp"
    myos_requires_say "$piece" recompile "its outputs are not all here"
    return 1
  fi
  myos_requires_say "$piece" "${told%%:*}" "${told#*: }"
)

# The linkers a watched build finds first (scripts/requires.py link), in
# target/.myos-build/bin, and the compilers (scripts/requires-cc.py):
# clang by every name PATH has it under (`clang`, `clang++`, `clang-20`).
myos_requires_shims() (
  top="$MYOS_ROOT/target/.myos-build"
  bin="$top/bin"
  mkdir -p "$bin"
  for tool in ld.lld rust-lld; do
    cat >"$bin/$tool.tmp.$$" <<EOS
#!/bin/sh
MYOS_ROOT=$(myos_sh_quote "$MYOS_ROOT")
export MYOS_ROOT
exec python3 "\$MYOS_ROOT/scripts/requires.py" link "\$0" "\$@"
EOS
    chmod +x "$bin/$tool.tmp.$$"
    mv -f "$bin/$tool.tmp.$$" "$bin/$tool"
  done
  compilers="$(
    IFS=:
    for dir in $PATH; do
      [ "${dir:-.}" != "$bin" ] || continue
      for tool in "${dir:-.}"/clang "${dir:-.}"/clang++ "${dir:-.}"/clang-[0-9]* "${dir:-.}"/clang++-[0-9]*; do
        [ ! -x "$tool" ] || [ -d "$tool" ] || echo "${tool##*/}"
      done
    done | sort -u
  )"
  for name in $compilers; do
    hit="$(myos_requires_find "$name" "$bin")" && real="$(readlink -f "$hit")" || continue
    dir="${real%/*}"
    # (The name it has in that directory: /usr/bin/clang++-20 is
    # clang++ there.)
    while [ -L "$hit" ] && [ "$(cd "${hit%/*}" 2>/dev/null && pwd -P)" != "$dir" ]; do
      link="$(readlink "$hit")"
      case "$link" in
        /*) hit="$link" ;;
        *) hit="${hit%/*}/$link" ;;
      esac
    done
    mirror="$(myos_requires_mirror "$dir")" || continue
    ln -s "$mirror/${hit##*/}" "$bin/$name.tmp.$$"
    mv -f "$bin/$name.tmp.$$" "$bin/$name"
  done
)

# The first program NAME in PATH past the directory SKIP.
myos_requires_find() (
  IFS=:
  for dir in $PATH; do
    [ "${dir:-.}" != "$2" ] || continue
    if [ -x "${dir:-.}/$1" ] && [ ! -d "${dir:-.}/$1" ]; then
      printf '%s\n' "${dir:-.}/$1"
      return 0
    fi
  done
  return 1
)

# myos_requires_mirror DIR: the directory that stands for DIR, the one a
# clang is in, in a watched build, printed: every file of DIR by a link
# to it, but the compilers, which are the watch's (scripts/requires-cc.py
# runs the one it stands for), and beside it a link to everything that
# is beside DIR. So what a build finds from where its compiler is, it
# finds as it did: llvm-ar beside clang (toolchain/libcxx/build.sh, and
# CMake for a compiler it was given), ../lib. Made once, and again when
# DIR changes.
myos_requires_mirror() (
  dir="$1" top="$MYOS_ROOT/target/.myos-build/cc"
  base="${dir##*/}" up="${dir%/*}"
  [ -n "$up" ] || up=/
  [ -n "$base" ] && [ -d "$dir" ] || return 1
  place="$top/$(printf '%s' "$dir" | tr -c 'A-Za-z0-9._\n-' '_')"
  shim="#!/bin/sh
MYOS_ROOT=$(myos_sh_quote "$MYOS_ROOT")
export MYOS_ROOT
exec python3 -S \"\$MYOS_ROOT/scripts/requires-cc.py\" $(myos_sh_quote "$dir") \"\$0\" \"\$@\""
  # (-S: without the site's packages, which the start of every compile
  # would read.)
  stamp="$({ ls -la "$dir" "$up"; printf '%s\n' "$shim"; } | cksum)"
  if [ "$(cat "$place/.stamp" 2>/dev/null)" != "$stamp" ]; then
    tmp="$place.tmp.$$"
    rm -rf "$tmp"
    mkdir -p "$tmp/$base"
    for entry in "$up"/* "$up"/.[!.]*; do
      [ ! -e "$entry" ] && [ ! -L "$entry" ] || [ "${entry##*/}" = "$base" ] || ln -s "$entry" "$tmp/${entry##*/}"
    done
    for entry in "$dir"/* "$dir"/.[!.]*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      case "${entry##*/}" in
        clang | clang++ | clang-[0-9]* | clang++-[0-9]*)
          if [ -x "$entry" ] && [ ! -d "$entry" ]; then
            printf '%s\n' "$shim" >"$tmp/$base/${entry##*/}"
            chmod +x "$tmp/$base/${entry##*/}"
            continue
          fi ;;
      esac
      ln -s "$entry" "$tmp/$base/${entry##*/}"
    done
    printf '%s\n' "$stamp" >"$tmp/.stamp"
    if [ -e "$place" ]; then
      mv "$place" "$place.gone.$$"
    fi
    mv "$tmp" "$place"
    rm -rf "$place.gone.$$"
  fi
  printf '%s\n' "$place/$base"
)

# myos_watched_linker PATH: for a build script that runs a linker by its
# path (rustc's own, which is in no PATH), where a watched build's links
# would not be seen: the program to run in its place. PATH itself in a
# build nothing watches, else a linker of the watch that runs PATH and
# keeps the link.
myos_watched_linker() (
  if [ -z "${MYOS_LINK_LOG:-}" ] || [ ! -d "$MYOS_LINK_LOG" ]; then
    printf '%s\n' "$1"
    return 0
  fi
  bin="$MYOS_LINK_LOG/bin"
  mkdir -p "$bin"
  cat >"$bin/${1##*/}.tmp.$$" <<EOS
#!/bin/sh
MYOS_ROOT=$(myos_sh_quote "$MYOS_ROOT")
MYOS_LINK_REAL=$(myos_sh_quote "$1")
export MYOS_ROOT MYOS_LINK_REAL
exec python3 "\$MYOS_ROOT/scripts/requires.py" link "\$0" "\$@"
EOS
  chmod +x "$bin/${1##*/}.tmp.$$"
  mv -f "$bin/${1##*/}.tmp.$$" "$bin/${1##*/}"
  printf '%s\n' "$bin/${1##*/}"
)

# The port that script PATH is the build script of (its descriptor's
# PORT_BUILD, scripts/ports.sh); nothing, and 1, for any other file. (The
# descriptors are read only for a script one of them may name: this runs
# in everything that sources this file.)
myos_script_port() (
  case "$1" in
    */*) dir="${1%/*}" ;;
    *) dir=. ;;
  esac
  dir="$(cd -- "${dir:-/}" 2>/dev/null && pwd)" || return 1
  base="${1##*/}"
  case "$dir/" in
    "$MYOS_ROOT"/*) ;;
    *) return 1 ;;
  esac
  rel="${dir#"$MYOS_ROOT"}/$base"
  rel="${rel#/}"
  { [ -f "$dir/port.env" ] && grep -F "PORT_BUILD=" "$dir/port.env" | grep -F -e "$base" >/dev/null; } \
    || cat "$MYOS_ROOT"/*/*/port.env 2>/dev/null | grep -F "PORT_BUILD=" | grep -F -e "$rel" >/dev/null \
    || return 1
  myos_ports_lib
  for name in $(myos_port_names all); do
    myos_port_load "$name"
    if [ "$(myos_port_build_script)" = "$rel" ]; then
      echo "$name"
      return 0
    fi
  done
  return 1
)

# myos_port_hook [ARG...]: what the last line of this file runs, with the
# arguments of the script that sources it. Nothing for a script that is
# no port's build script, nor on myos, which keeps no records. For a
# port's, when the port is not current: every piece of this run is
# reused, linked again or repackaged (myos_requires_revalidate), and the
# script goes on to its own test, which finds them current; or the script
# is run to build them, as a child of this one with its compiles and
# links watched, their records are written, and the script ends there
# with the child's status. In that child the hook does nothing: the build
# goes on from the script's test.
#
# A script that a build script ends in (`exec`: user/c-mlibc/build.sh,
# into the script that is another port's too) is the same run, taken in
# hand once: MYOS_PORT_HOOKED is the process the hook ran in.
myos_port_hook() {
  if myos_self_host || [ "${MYOS_PORT_HOOKED:-}" = "$$" ]; then
    return 0
  fi
  _pr_name="$(myos_script_port "$0")" || return 0
  MYOS_PORT_HOOKED=$$
  export MYOS_PORT_HOOKED
  if [ "${MYOS_PORT_BUILDING:-}" = "$_pr_name" ]; then
    # The build itself. A record that is still here is of what the build
    # is about to replace (the script was run so by hand, nothing
    # watching): gone, whatever comes of the build, and nothing will say
    # what this one read.
    for _pr_piece in $(myos_port_pieces "$_pr_name"); do
      if [ -e "$(myos_requires_stamp "$_pr_piece")" ] && ! myos_piece_is_current "$_pr_piece"; then
        myos_requires_forget "$_pr_piece"
        echo 'H *' >>"$(myos_requires_stamp "$_pr_piece").before"
      fi
    done
    return 0
  fi
  _pr_stale=""
  for _pr_piece in $(myos_port_pieces "$_pr_name"); do
    myos_piece_is_current "$_pr_piece" || _pr_stale=1
  done
  # (Current by its stamps: the script's own test says the rest.)
  [ -n "$_pr_stale" ] || return 0
  # The ports under it first: a record is asked of them as they are now.
  # (One of them built an arch at a time, for the arches of this run.)
  (
    myos_ports_lib
    for dep in $(myos_key_lines "$_pr_name" | sed -n 's/^dep-hash-unknown://p'); do
      myos_port_load "$dep" 2>/dev/null && [ -n "$PORT_BUILD" ] || continue
      script="$MYOS_ROOT/$(myos_port_build_script)"
      if [ "$PORT_ARCH_JOBS" = 1 ]; then
        arches="$(myos_port_pieces "$_pr_name" | sed -n 's/^.*://p' | tr '\n' ' ')"
        env "MYOS_$(printf '%s' "$dep" | tr '[:lower:]-' '[:upper:]_')_ARCHES=${arches:-$MYOS_ARCHES}" "$script" || exit 1
      else
        "$script" || exit 1
      fi
    done
  ) || exit 1
  _pr_todo=""
  for _pr_piece in $(myos_port_pieces "$_pr_name"); do
    if ! myos_piece_is_current "$_pr_piece"; then
      myos_requires_revalidate "$_pr_piece" || _pr_todo="$_pr_todo $_pr_piece"
    fi
  done
  if [ -z "$_pr_todo" ]; then
    return 0
  fi
  # The build, watched. What it writes is no longer what the old records
  # are of.
  _pr_dir="$MYOS_ROOT/target/.myos-build/$_pr_name"
  myos_requires_leftover "$_pr_name" "$_pr_dir"
  rm -rf "$_pr_dir"
  mkdir -p "$_pr_dir"
  myos_requires_shims
  for _pr_piece in $_pr_todo; do
    myos_requires_forget "$_pr_piece"
  done
  # Every compile writes every header it reads to the log, the same few
  # thousand lines a few thousand times: a process beside the build keeps
  # the different ones (requires.py compact; a build without it only has
  # a larger log).
  python3 "$MYOS_ROOT/scripts/requires.py" compact "$_pr_dir/headers" $$ </dev/null >/dev/null 2>&1 &
  _pr_compactor=$!
  # The files of the ports under it that neither a compile nor a link
  # says it read (a pkg-config file, a script, their data) are watched
  # from before the build starts: the ones it opens are required as they
  # are (requires.py opens; a build without the watch requires them all).
  for _pr_piece in $_pr_todo; do
    myos_requires_spec "$_pr_piece"
  done | python3 "$MYOS_ROOT/scripts/requires.py" opens "$_pr_dir" $$ >/dev/null 2>&1 &
  _pr_watch=$!
  _pr_tries=0
  while [ ! -e "$_pr_dir/opens.ready" ] && [ "$_pr_tries" -lt 120 ] && kill -0 "$_pr_watch" 2>/dev/null; do
    sleep 1
    _pr_tries=$((_pr_tries + 1))
  done
  [ -e "$_pr_dir/opens.ready" ] || kill "$_pr_watch" 2>/dev/null || true
  # (When the build began: a directory made after it is the build's own,
  # requires.py from_nothing.)
  : >"$_pr_dir/start"
  _pr_status=0
  (
    MYOS_PORT_BUILDING="$_pr_name" MYOS_LINK_LOG="$_pr_dir"
    # The compiles: clang is found in target/.myos-build/bin first, where
    # what each reads is kept while it is there (scripts/requires-cc.py:
    # a probe a configure script writes over, a tree the script removes).
    # One run by its path, or by another clang than PATH's, logs the
    # headers it read and its own line, with the source it compiles, and
    # is read when the build has ended (requires.py, saw).
    CC_PRINT_HEADERS=1 CC_PRINT_HEADERS_FILE="$_pr_dir/headers"
    CC_PRINT_OPTIONS=1 CC_PRINT_OPTIONS_FILE="$_pr_dir/options"
    # clang looks for its linker beside itself before it looks in PATH,
    # and in COMPILER_PATH before both: a link it runs itself
    # (-fuse-ld=lld) is seen too, and made by the linker beside it
    # (requires.py, beside_caller).
    COMPILER_PATH="$MYOS_ROOT/target/.myos-build/bin${COMPILER_PATH:+:$COMPILER_PATH}"
    export COMPILER_PATH
    PATH="$MYOS_ROOT/target/.myos-build/bin:$PATH"
    export MYOS_PORT_BUILDING MYOS_LINK_LOG CC_PRINT_HEADERS CC_PRINT_HEADERS_FILE PATH
    export CC_PRINT_OPTIONS CC_PRINT_OPTIONS_FILE
    # cargo's linker of a myos target is rust-lld by name, which rustc
    # finds beside itself before any PATH: by its path here.
    for _pr_target in "$MYOS_ROOT"/targets/*.json; do
      [ -f "$_pr_target" ] || continue
      _pr_target="${_pr_target##*/}"
      export "CARGO_TARGET_$(printf '%s' "${_pr_target%.json}" | tr '[:lower:]-' '[:upper:]_')_LINKER=$MYOS_ROOT/target/.myos-build/bin/rust-lld"
    done
    case "$0" in
      */*) exec "$0" "$@" ;;
      *) exec "./$0" "$@" ;;
    esac
  ) || _pr_status=$?
  kill "$_pr_compactor" "$_pr_watch" 2>/dev/null || true
  wait "$_pr_compactor" "$_pr_watch" 2>/dev/null || true
  # (A build that fails leaves its log where the next one finds it:
  # myos_requires_leftover.)
  if [ "$_pr_status" != 0 ]; then
    exit "$_pr_status"
  fi
  _pr_whole=1
  for _pr_piece in $_pr_todo; do
    # Without a record a piece is as a port was before there were
    # records: built when its key next changes. (One that its build left
    # not current, with a port under it that is not built here for every
    # arch, is built whenever its script runs, as it always was.)
    if ! myos_piece_is_current "$_pr_piece"; then
      _pr_whole=""
      myos_requires_say "$_pr_piece" "no record" "its build ended well and left it not current"
    elif ! myos_requires_record "$_pr_piece" "$_pr_dir"; then
      _pr_whole=""
      rm -rf "$(myos_requires_stamp "$_pr_piece")" "$(myos_requires_store "$_pr_piece")"
      myos_requires_say "$_pr_piece" "no record" "what its build required could not be written down (above)"
    fi
  done
  [ -z "$_pr_whole" ] || rm -rf "$_pr_dir"
  # The child's run was this script's.
  exit 0
}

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

# The llvm port's development tree as a package: nothing but that port's
# outputs and the staging script.
myos_llvm_dev_version_hash() (
  h="$(
    {
      myos_dep_hash llvm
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
# only its programs link: issue #664), SQLite; the cross compilers and
# meson helpers. A libc fix rebuilds none of it (#773).
myos_webkitgtk_version_hash() (
  _myos_hash_arches="${MYOS_WEBKITGTK_ARCHES:-}"
  h="$(
    {
      myos_dep_hash mlibc compile
      myos_dep_hash libcxx compile
      myos_dep_hash glib compile
      myos_dep_hash image-libs compile
      myos_dep_hash cairo-pango compile
      myos_dep_hash x11-xft mlibc
      myos_dep_hash gtk3 compile
      myos_dep_hash libsoup compile
      myos_dep_hash sqlite compile
      find "$(myos_port_dir webkitgtk)" -type f -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote myos_mlibc_meson_cross myos_mlibc_meson_build
    } | myos_hash
  )"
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

# LLVM's compiler on myos (packages/llvm), against mlibc and libc++: its
# patches and scripts, the LLVM pin (toolchain/libcxx's: one version in
# the tree), and the whole of mlibc and libc++, which the program links
# and whose development files the package ships; the cross compilers its
# build writes.
myos_llvm_version_hash() (
  _myos_hash_arches="${MYOS_LLVM_ARCHES:-}"
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      sha256sum "$MYOS_ROOT/toolchain/libcxx/versions.env"
      # Not its tests nor its notes: neither is in what is built, and
      # a rebuild is hours.
      find "$(myos_port_dir llvm)" -type f ! -name test.sh ! -name README.md -print0 2>/dev/null \
        | sort -z | xargs -0 sha256sum
      myos_fn_source myos_mlibc_cflags myos_libcxx_cxxflags myos_write_cross_cc myos_write_cross_cxx \
        _myos_write_cross_driver myos_sh_quote
    } | myos_hash
  )"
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
# what the programs link: mlibc, libc++, LibreSSL and the llvm port's
# LLVM libraries; the cross compilers its build writes.
myos_rustc_version_hash() (
  _myos_hash_arches="${MYOS_RUSTC_ARCHES:-}"
  h="$(
    {
      myos_dep_hash mlibc
      myos_dep_hash libcxx
      myos_dep_hash libressl mlibc
      myos_dep_hash llvm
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

# A port's build script that sources this file is taken in hand here
# ("Requirement records" above). (`${1+"$@"}`: no argument is no word,
# for the shells that take a bare "$@" for an unset parameter under
# `set -u`.)
myos_port_hook ${1+"$@"}
