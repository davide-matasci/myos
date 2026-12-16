#!/bin/sh
# Pull/push myos userspace *outputs* as GHCR OCI artifacts (oras).
#
# Tags are the stamp hashes from myos-c-userspace-lib.sh / toolchain/std/lib.sh:
# a port's input hash, which covers the *output hashes* of the ports it
# builds against (myos_dep_hash, docs/ports.md "Cache keys"). A push
# records a port's output hash in its outputs stamp (packed with it) and as
# an annotation of the artifact's manifest; a pull and the plan read the
# annotation into target/.myos-dep-hash/, where the dependents' hashes find
# it without a download.
# Cache ELFs, newlib prefixes, stamps — never *-src or *-myos-build trees.
# skip-if-fresh (myos_*_is_current) stays the local truth after a pull.
# A port's requirement record (docs/ports.md "Requirement records") is
# packed with its outputs, and a push leaves two more things for it: the
# tag `req-<hash of the port's own inputs>` on the artifact (the last
# build from these sources, whatever its dependencies were: what a build
# script takes with `pull-candidate` where there is nothing at the key,
# and asks the record of before it builds anything), and the store of
# the objects its links read, an artifact of its own, `relink-<the key
# it was built at>` (large, and only read to link a program again:
# `pull-store`).
#
# Usage:
#   ./scripts/ci-registry.sh pull PORT
#   ./scripts/ci-registry.sh push PORT
#   ./scripts/ci-registry.sh current PORT   exit 0 when PORT's outputs are current
#   ./scripts/ci-registry.sh exists PORT    exit 0 when the registry has PORT at its hash
#   ./scripts/ci-registry.sh plan PORT...   the ports the registry lacks, in order, each with `missing` or `undefined` (the CI plan)
#   ./scripts/ci-registry.sh outputs PORT   PORT's output hash (recorded from its files when current)
#   ./scripts/ci-registry.sh pull-candidate PIECE   the last build of PIECE from its own sources as they are; 1 when there is none
#   ./scripts/ci-registry.sh pull-store PIECE KEY   the objects the links of PIECE's build at KEY read; 1 when there are none
# PORT is a port with a descriptor and a build script (`scripts/ports.sh
# --list`: its stamp and PORT_OUTPUTS are cached, keyed by its
# myos_<name>_version_hash), or one of the pieces cached the same way:
# sysroot newlib linux-compat kernels. "all" does sysroot + newlib first.
# A port built an arch at a time (PORT_ARCH_JOBS, docs/ports.md) is cached
# as a piece per arch, `<name>:<arch>`; the port's name means all three.
#
# Env:
#   GITHUB_TOKEN              required for private GHCR; pull is anonymous only when unset
#   GITHUB_ACTOR              oras login user (fallback: GITHUB_REPOSITORY_OWNER)
#   GITHUB_REPOSITORY         owner/repo (default davide-matasci/myos)
#   MYOS_CI_REGISTRY_PUSH     false/0 skips push (pull requests: their jobs
#                             have no token that writes to the registry)
#   MYOS_CI_REGISTRY_PULL     false/0: a build script asks the registry nothing
#                             (pull-candidate, pull-store: a port that is
#                             not current is built from what is here; for
#                             a build with no network, docs/ports.md)
#   MYOS_CI_STORE             a directory of pieces the earlier jobs of the
#                             same run built (relative to the checkout):
#                             asked where the registry has nothing
#   MYOS_CI_STORE_OUT         where a push goes instead when the registry
#                             takes none: the job hands the directory to
#                             the run's later jobs, in whose MYOS_CI_STORE
#                             it lands (workflow artifacts, ci-ports.yml)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=toolchain/std/lib.sh
. "$ROOT/toolchain/std/lib.sh"
# shellcheck source=scripts/ports.sh
. "$ROOT/scripts/ports.sh"

ORAS_VERSION="1.3.3"
ORAS_LINUX_AMD64_SHA256="9ce999f8d2de03fc03968b29d743077a58783e545e5eaa53917ca177352d0e59"
ORAS_LINUX_ARM64_SHA256="ac7156f93a21e903f7ad606c792f3560f17e0cd0e36365634701b1e7cc4e4eca"
ORAS_ARTIFACT_TYPE="application/vnd.myos.ci.port.v1"
ORAS_LAYER_TYPE="application/vnd.myos.ci.port.layer.v1.tar+zst"
# The manifest annotation carrying a port's output hash.
ORAS_OUTPUTS_ANNOTATION="org.myos.ci.outputs"

# Every port with a build script in build order (the toolchains first:
# sysroot and newlib, which the others pull; image and package ports), then
# the Linux layer's musl pieces and the kernels.
ALL_PORTS="$(myos_port_build_order all | tr '\n' ' ')linux-compat kernels"

usage() {
  echo "usage: $0 pull|push|current|exists|outputs|pull-candidate PORT | pull-store PORT KEY | plan PORT... | login" >&2
  echo "  PORT: $ALL_PORTS all" >&2
  exit 2
}

# Dispatch to the hash / freshness functions of myos-c-userspace-lib.sh and
# toolchain/std/lib.sh: a port NAME has myos_<name>_version_hash and
# myos_<name>_is_current (dashes as underscores; the sysroot's are in
# toolchain/std/lib.sh).
port_fn() (
  fn="myos_$(printf '%s' "$1" | tr - _)_$2"
  if ! command -v "$fn" >/dev/null 2>&1; then
    echo "error: no function $fn for port $1 (scripts/myos-c-userspace-lib.sh)" >&2
    return 2
  fi
  echo "$fn"
)

# The pieces PORT stands for: itself, or `PORT:<arch>` per arch for a port
# built an arch at a time (a piece stands for itself).
port_pieces() {
  case "$1" in
    *:*|sysroot|newlib|linux-compat|kernels) echo "$1" ;;
    *) myos_port_jobs "$1" ;;
  esac
}

# A piece's port and arch: `NAME:ARCH` sets MYOS_<NAME>_ARCHES=ARCH for the
# port's functions (its build script and is_current read it).
piece_env() (
  name="${1%%:*}"
  name="$(printf '%s' "$name" | tr '[:lower:]-' '[:upper:]_')"
  printf 'MYOS_%s_ARCHES=%s' "$name" "${1#*:}"
)

# A piece's input hash; 1 (nothing printed) when it is undefined: the
# outputs of a port it builds against are neither built here nor in the
# registry (myos_hash's `unknown-...`).
port_hash() (
  case "$1" in
    *:*) port_hash "${1%%:*}" ;;
    kernels) "$ROOT/scripts/ci-build-kernels.sh" --print-hash | tr -d '
' ;;
    *)
      fn="$(port_fn "$1" version_hash)" || return 2
      h="$("$fn")"
      case "$h" in
        ''|unknown-*) return 1 ;;
      esac
      printf '%s' "$h"
      ;;
  esac
)

# The pieces with an output hash: the ports (the sysroot, the kernels and
# the Linux layer are keyed by their sources alone; nothing builds against
# them through myos_dep_hash).
has_outputs_key() {
  case "$1" in
    sysroot|kernels|linux-compat) return 1 ;;
    *) return 0 ;;
  esac
}

# The output hash annotated on the manifest JSON on stdin, or 1 (an
# artifact without one, or no manifest at all).
annotation_outputs() {
  python3 -c 'import json, sys
try:
    h = json.load(sys.stdin).get("annotations", {}).get(sys.argv[1], "")
except ValueError:
    h = ""
if not h: sys.exit(1)
print(h)' "$ORAS_OUTPUTS_ANNOTATION"
}

# Keep the registry's output hash of PIECE at input hash HASH where the
# dependents' hashes look first (myos_piece_output_hash).
cache_outputs() (
  rec="$(myos_dep_hash_cache "$1")"
  mkdir -p "$(dirname "$rec")"
  printf '%s %s\n' "$2" "$3" >"$rec.tmp.$$"
  mv -f "$rec.tmp.$$" "$rec"
)

# myos_dep_hash's way to the registry (scripts/myos-c-userspace-lib.sh):
# the output hash of PIECE at input hash HASH, from the annotation of its
# manifest (no download), else from the run's store; nothing, and 1, when
# neither has it.
myos_dep_hash_hook() (
  has_outputs_key "$1" || return 1
  ref="$(registry_ref "$1" "$2")"
  ensure_oras >&2
  if [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]; then
    oras_login >/dev/null 2>&1 || true
  fi
  if json="$(oras manifest fetch "$ref" 2>/dev/null)"; then
    printf '%s\n' "$json" | annotation_outputs
    return
  fi
  # Built by an earlier job of this run, which could not push it.
  file="$(store_find "$1" "$2")" || return 1
  store_outputs "$file"
)

port_is_current() (
  case "$1" in
    *:*) (export "$(piece_env "$1")"; port_is_current "${1%%:*}") ;;
    kernels) "$ROOT/scripts/ci-build-kernels.sh" --is-current ;;
    *) fn="$(port_fn "$1" is_current)" || return 2; "$fn" ;;
  esac
)

# Print repo-relative paths to pack. Directories are included recursively.
# Never lists *-src / *-myos-build / object trees: a port's descriptor names
# its outputs (PORT_OUTPUTS, scripts/ports.sh --outputs; the sysroot's is
# the slim pack: stamp, manifest, precompiled rlibs and target specs, never
# the patched library/ source tree under rustlib/src).
port_members() (
  port="$1"
  case "$port" in
    linux-compat)
      # The per-arch output dirs only: never the musl prefixes / sources /
      # compiler-rt tree next to them under target/linux-compat.
      echo target/.myos-linux-compat-version
      for arch in x86_64 aarch64 riscv64; do
        echo "target/linux-smoke-${arch}-linux-musl"
        echo "target/linux-compat/${arch}"
      done
      ;;
    kernels)
      "$ROOT/scripts/ci-build-kernels.sh" --print-members
      ;;
    *:*) myos_port_outputs "${port%%:*}" "${port#*:}" ;;
    *) myos_port_outputs "$port" ;;
  esac
)

# Whether PIECE keeps a requirement record: a port's piece (the sysroot,
# the kernels and the Linux layer are keyed by their sources alone).
requires_piece() (
  case "$1" in
    sysroot|linux-compat|kernels) return 1 ;;
  esac
  myos_port_load "${1%%:*}" 2>/dev/null
)

# The artifact at REF, unpacked into the checkout: 0; 2 when the registry
# has none, and nothing here was touched; 1 when it could not be
# unpacked whole. With PIECE, in the place of what is here of that
# piece, not over it: the files of a build from other sources that it
# does not have are no part of it.
pull_ref() (
  ref="$1" piece="${2:-}"
  ensure_oras || return 2
  if [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ] && ! oras_login; then
    return 2
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-ci-reg.XXXXXX")"
  status=2
  if oras pull "$ref" -o "$tmp" >/dev/null 2>&1; then
    for f in "$tmp"/*.tar.zst "$tmp"/*.tar.zstd; do
      [ -f "$f" ] || continue
      status=1
      unpack "$f" "$piece" && status=0
      break
    done
  fi
  rm -rf "$tmp"
  return "$status"
)

# Unpack the tarball FILE in the checkout; PIECE named, in place of what
# is here of its outputs.
unpack() (
  mkdir -p "$ROOT/target"
  if [ -n "${2:-}" ]; then
    for member in $(port_members "$2"); do
      case "$member" in
        target/?*) rm -rf "${ROOT:?}/$member" ;;
      esac
    done
  fi
  tar -C "$ROOT" --zstd --no-same-owner -xf "$1" 2>/dev/null
)

# A build of PIECE from its own sources as they are now, for its build
# script to ask the record of (myos_requires_revalidate): one a job of
# this run left in the run's store under another key (built over a
# dependency that came out otherwise there: the nearest to what is here),
# else the registry's last (its `req-` tag). 1 when there is none. What
# it leaves under target/ is not current, and nothing but that script
# should take it for more.
cmd_candidate() (
  port="$1"
  requires_piece "$port" || return 1
  own="$(myos_key_own "${port%%:*}")"
  rec="$(myos_requires_stamp "$port")"
  status=2 from=""
  if stored="$(store_candidate "$port" "$own")"; then
    status=1 from=" (from the store of this run)"
    unpack "$stored" "$port" && status=0
  fi
  if [ "$status" != 0 ] || [ ! -f "$rec" ]; then
    # (Nothing in the registry leaves what the store's left.)
    asked=0
    pull_ref "$(registry_ref "$port" "req-$own")" "$port" || asked=$?
    if [ "$asked" != 2 ]; then
      status="$asked" from=""
    fi
  fi
  if [ "$status" = 0 ] && [ -f "$rec" ]; then
    rewrite_manifest_paths "$port"
    echo "registry candidate ${port}: a build from the same sources, for other dependencies${from}"
    return 0
  fi
  # (Unpacked and not whole: nothing a record could speak for.)
  [ "$status" = 2 ] || rm -f "$rec"
  echo "registry candidate ${port}: none"
  return 1
)

# The objects the links of PIECE's build at KEY read (its record's `store`
# line), into target/.myos-<piece>-relink: 1 when the registry has none.
cmd_store() (
  port="$1" key="$2"
  requires_piece "$port" || return 1
  if pull_ref "$(registry_ref "$port" "relink-$key")"; then
    echo "registry store ${port} ${key}"
    return 0
  fi
  echo "registry store ${port}: none at ${key}"
  return 1
)

# After a push of PIECE to REF: its `req-` tag, and the store of its
# links when it was built here (a build that was reused has none: its
# record names the store of the build it is).
push_requires() (
  port="$1" ref="$2"
  requires_piece "$port" || return 0
  rec="$(myos_requires_stamp "$port")" store="$(myos_requires_store "$port")"
  [ -f "$rec" ] || return 0
  oras tag "$ref" "req-$(myos_key_own "${port%%:*}")" >/dev/null 2>&1 \
    || echo "registry push ${port}: its req- tag was not set"
  key="$(sed -n 's/^store //p' "$rec" | head -n 1)"
  if [ -z "$key" ] || [ ! -d "$store" ]; then
    return 0
  fi
  sref="$(registry_ref "$port" "relink-$key")"
  if oras manifest fetch "$sref" >/dev/null 2>&1; then
    return 0
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-ci-reg.XXXXXX")"
  if tar -C "$ROOT" -I 'zstd -T0' -cf "$tmp/store.tar.zst" "${store#"$ROOT"/}" \
    && (cd "$tmp" && oras push "$sref" --artifact-type "$ORAS_ARTIFACT_TYPE" \
      "store.tar.zst:${ORAS_LAYER_TYPE}" >/dev/null 2>&1); then
    echo "registry push ${port}: the store of its links, relink-${key}"
  else
    echo "registry push ${port}: the store of its links was not pushed"
  fi
  rm -rf "$tmp"
)

# POSIX sh has no ${var,,}; use tr.
lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

repo_lower() {
  lower "${GITHUB_REPOSITORY:-davide-matasci/myos}"
}

registry_ref() {
  # GHCR repository names must be lowercase; stamp hashes may contain hex.
  # A piece's `:` is a `-` (ci-webkitgtk-x86_64).
  printf 'ghcr.io/%s/ci-%s:%s' "$(repo_lower)" "$(lower "$1" | tr : -)" "$2"
}

package_name() (
  repo="$(repo_lower)"
  printf '%s/ci-%s' "${repo#*/}" "$(lower "$1" | tr : -)"
)

# The run's store: what the jobs of one workflow run hand each other when
# none of them may push to the registry (a pull request's). A piece is the
# tarball a push would have sent, `ci-<piece>-<input hash>.tar.zst`; one
# with an output hash is `ci-<piece>-<input hash>.<id>.tar.zst` beside
# `....<id>.outputs`, the annotation, `<id>` being a hash of it: two jobs
# that built the same piece (a dependency each lacked) then cannot leave
# the tarball of one beside the output hash of the other, and every later
# job takes the same one of the two, the first by name. A piece with a
# requirement record has `....own` beside it, what the port is built from
# beside the ports under it (the record's `own`): a later job that needs
# the piece at another key finds it by that (store_candidate).
store_dir() (
  [ -n "$1" ] || return 1
  case "$1" in
    /*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$ROOT" "$1" ;;
  esac
)

# The store's tarball of PIECE at input hash HASH; 1 when it has none.
store_find() (
  base="ci-$(lower "$1" | tr : -)-$2"
  for dir in "${MYOS_CI_STORE_OUT:-}" "${MYOS_CI_STORE:-}"; do
    dir="$(store_dir "$dir")" || continue
    for f in "$dir/$base.tar.zst" "$dir/$base".*.tar.zst; do
      [ -f "$f" ] || continue
      printf '%s' "$f"
      return 0
    done
  done
  return 1
)

# The store's tarball of a build of PIECE from its own sources OWN
# (myos_key_own), whatever its key; 1 when it has none.
store_candidate() (
  base="ci-$(lower "$1" | tr : -)-"
  for dir in "${MYOS_CI_STORE_OUT:-}" "${MYOS_CI_STORE:-}"; do
    dir="$(store_dir "$dir")" || continue
    for f in "$dir/$base"*.own; do
      [ -f "$f" ] && [ -f "${f%.own}.tar.zst" ] || continue
      # (`ci-glib-` starts `ci-glib-tools-` too: the key comes next.)
      key="${f##*/}"
      key="${key#"$base"}"
      key="${key%%.*}"
      case "$key" in
        *[!0-9a-f]*) continue ;;
      esac
      [ "${#key}" = 64 ] && [ "$(cat "$f")" = "$2" ] || continue
      printf '%s' "${f%.own}.tar.zst"
      return 0
    done
  done
  return 1
)

# The output hash that goes with the store's tarball FILE; 1 when it has
# none (a piece without one, or a file whose record did not arrive).
store_outputs() (
  rec="${1%.tar.zst}.outputs"
  [ -s "$rec" ] || return 1
  cat "$rec"
)

# A push to the run's store, for a job that may not push to the registry.
store_push() (
  port="$1"
  dir="$(store_dir "${MYOS_CI_STORE_OUT:-}")"
  if ! port_is_current "$port"; then
    echo "registry skip push ${port}: not current"
    return 0
  fi
  if ! hash="$(port_hash "$port")"; then
    echo "registry skip push ${port}: its key is undefined"
    return 0
  fi
  if store_find "$port" "$hash" >/dev/null; then
    echo "registry skip push ${port}: already in the run's store ${hash}"
    return 0
  fi
  name="ci-$(lower "$port" | tr : -)-$hash"
  outputs=""
  if has_outputs_key "$port"; then
    outputs="$(myos_outputs_record "$port")"
    cache_outputs "$port" "$hash" "$outputs"
    name="$name.$(printf '%s' "$outputs" | sha256sum | cut -c1-16)"
  fi
  list="$(mktemp "${TMPDIR:-/tmp}/myos-ci-store.XXXXXX")"
  existing_members "$port" >"$list"
  if [ ! -s "$list" ]; then
    rm -f "$list"
    echo "registry skip push ${port}: nothing to pack"
    return 0
  fi
  mkdir -p "$dir"
  # The record first: a tarball is not found before it is whole and named.
  if [ -n "$outputs" ]; then
    printf '%s\n' "$outputs" >"$dir/$name.outputs"
  fi
  if requires_piece "$port" && [ -f "$(myos_requires_stamp "$port")" ]; then
    sed -n 's/^own //p' "$(myos_requires_stamp "$port")" | head -n 1 >"$dir/$name.own"
  fi
  if ! tar -C "$ROOT" --sparse -I 'zstd -T0' -cf "$dir/$name.tar.zst.tmp" -T "$list" \
    || ! mv -f "$dir/$name.tar.zst.tmp" "$dir/$name.tar.zst"; then
    rm -f "$list" "$dir/$name.tar.zst.tmp" "$dir/$name.outputs" "$dir/$name.own"
    echo "registry push failed ${port}: the run's store"
    echo "registry push failed ${port}: the run's store" >&2
    return 1
  fi
  rm -f "$list"
  echo "registry push ${port} ${hash} (to the run's store)"
)

ensure_oras() {
  _eo_bindir="${MYOS_ORAS_BINDIR:-$ROOT/target/.oras-bin}"
  export PATH="$_eo_bindir:$PATH"
  if [ -x "$_eo_bindir/oras" ]; then
    return 0
  fi
  _eo_uname_s="$(uname -s)"
  _eo_uname_m="$(uname -m)"
  case "$_eo_uname_s" in
    Linux) _eo_os=linux ;;
    *) echo "error: install oras (https://github.com/oras-project/oras/releases)" >&2; return 1 ;;
  esac
  case "$_eo_uname_m" in
    x86_64|amd64) _eo_arch=amd64; _eo_sha="$ORAS_LINUX_AMD64_SHA256" ;;
    aarch64|arm64) _eo_arch=arm64; _eo_sha="$ORAS_LINUX_ARM64_SHA256" ;;
    *) echo "error: unsupported arch $_eo_uname_m for pinned oras" >&2; return 1 ;;
  esac
  _eo_url="https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}/oras_${ORAS_VERSION}_${_eo_os}_${_eo_arch}.tar.gz"
  mkdir -p "$_eo_bindir"
  # Each step is tested here, not left to `set -e`: called as a test
  # (`ensure_oras || ...`, pull_ref) the shell would go on past a step
  # that failed. And the program is put in place only once it is the
  # file the pin names: nothing that was fetched and is not that file is
  # ever where it could be run.
  _eo_tmp="$(mktemp -d "$_eo_bindir/.fetch.XXXXXX")" || return 1
  # Retried on any error, backing off for about a minute: GitHub's release
  # host answered 504 for over 20 s and left a job without oras for its
  # first pull (newlib's), which no later pull redid.
  if curl -fsSL --retry 6 --retry-all-errors "$_eo_url" -o "$_eo_tmp/oras.tar.gz" \
    && echo "${_eo_sha}  $_eo_tmp/oras.tar.gz" | sha256sum -c - >/dev/null 2>&1 \
    && tar -xzf "$_eo_tmp/oras.tar.gz" -C "$_eo_tmp" oras \
    && chmod +x "$_eo_tmp/oras" \
    && mv -f "$_eo_tmp/oras" "$_eo_bindir/oras"; then
    rm -rf "$_eo_tmp"
    return 0
  fi
  rm -rf "$_eo_tmp"
  echo "error: oras ${ORAS_VERSION} was not fetched, or is not the file its pin names (sha256 ${_eo_sha})" >&2
  return 1
}

# One oras login per job: `login` writes the marker, the pulls and pushes
# that follow (in parallel, from ci-build-pull-and-kernels.sh) skip theirs.
login_marker() (
  base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  printf '%s' "${base%/}/myos-ci-registry-login-ok"
)

oras_login() (
  if [ -f "$(login_marker)" ]; then
    return 0
  fi
  token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  user="${GITHUB_ACTOR:-${GITHUB_REPOSITORY_OWNER:-${GITHUB_REPOSITORY:-davide-matasci/myos}}}"
  user="${user%%/*}"
  user="$(lower "$user")"
  if [ -z "$token" ] || [ -z "$user" ]; then
    echo "registry login failed: missing GITHUB_TOKEN or username"
    echo "registry login failed: missing GITHUB_TOKEN or username" >&2
    return 1
  fi
  err="$(mktemp "${TMPDIR:-/tmp}/oras-login.XXXXXX")"
  # stdin password (oras login -u USER --password-stdin); do not hide failures.
  if ! printf '%s' "$token" | oras login ghcr.io -u "$user" --password-stdin >"$err" 2>&1; then
    echo "registry login failed (user=${user})"
    echo "registry login failed (user=${user})" >&2
    cat "$err"
    cat "$err" >&2
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  touch "$(login_marker)"
)

can_push() {
  case "${MYOS_CI_REGISTRY_PUSH:-}" in
    0|false|FALSE|no|NO) return 1 ;;
  esac
  [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]
}

# Manifests record absolute ELF paths; rewrite to this checkout so is_current holds.
rewrite_manifest_paths() (
  port="$1"
  case "$port" in
    sbase|ubase) ;;
    *) return 0 ;;
  esac
  for f in "$ROOT/target/${port}-manifest-"*.txt; do
    [ -e "$f" ] || continue
    tmp="$(mktemp)"
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      case "$line" in
        *:*) ;;
        *)
          printf '%s\n' "$line"
          continue
          ;;
      esac
      name="${line%%:*}"
      path="${line#*:}"
      case "$path" in
        *"/target/"*)
          rel="target/${path#*/target/}"
          path="$ROOT/$rel"
          ;;
        target/*)
          path="$ROOT/$path"
          ;;
        /*)
          if [ ! -f "$path" ]; then
            path="$ROOT/target/$(basename "$path")"
          fi
          ;;
      esac
      printf '%s:%s\n' "$name" "$path"
    done <"$f" >"$tmp"
    mv "$tmp" "$f"
  done
)

existing_members() (
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    if [ -e "$ROOT/$rel" ]; then
      printf '%s\n' "$rel"
    fi
  done <<EOF
$(port_members "$1" | awk 'NF && !seen[$0]++')
EOF
)

try_public_package() (
  port="$1"
  token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  [ -n "$token" ] || return 0
  owner="${GITHUB_REPOSITORY_OWNER:-${GITHUB_REPOSITORY:-davide-matasci/myos}}"; owner="${owner%%/*}"
  pkg="$(package_name "$port")"
  enc="$(printf '%s\n' "$pkg" | sed 's|/|%2F|g')"
  for url in \
    "https://api.github.com/user/packages/container/${enc}/visibility" \
    "https://api.github.com/orgs/${owner}/packages/container/${enc}/visibility"
  do
    curl -fsS -o /dev/null -X PUT \
      -H "Authorization: Bearer ${token}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      "$url" \
      -d '{"visibility":"public"}' >/dev/null 2>&1 || true
  done
)

force_replace_marker() (
  # Prefer runner temp /tmp — never under target/ (builds may wipe it).
  base="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  printf '%s' "${base%/}/myos-ci-registry-replace-$1"
)

mark_force_replace() {
  printf '%s\n' "$2" >"$(force_replace_marker "$1")"
}

clear_force_replace() {
  rm -f "$(force_replace_marker "$1")"
}

needs_force_replace() {
  # Presence alone: pull may have stored a different hash if stamps used to be
  # non-deterministic across the same job.
  [ -f "$(force_replace_marker "$1")" ]
}

# 0 when the registry has PORT at its current input hash (manifest only, no
# download): what the CI plan asks before running a toolchain job.
cmd_exists() (
  port="$1"
  if ! hash="$(port_hash "$port")"; then
    echo "registry lacks ${port}: its key is undefined (a dependency's outputs are not in the registry)"
    return 1
  fi
  ref="$(registry_ref "$port" "$hash")"
  ensure_oras
  if [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]; then
    oras_login || true
  fi
  if oras manifest fetch "$ref" >/dev/null 2>&1; then
    echo "registry has ${port} ${hash}"
    return 0
  fi
  if store_find "$port" "$hash" >/dev/null; then
    echo "registry has ${port} ${hash} (in the run's store)"
    return 0
  fi
  echo "registry lacks ${port} ${hash}"
  return 1
)

cmd_login() {
  ensure_oras
  oras_login
}

cmd_pull() (
  port="$1"
  if ! hash="$(port_hash "$port")"; then
    echo "registry miss ${port}: its key is undefined (a dependency's outputs are not built here nor in the registry)"
    return 0
  fi
  ref="$(registry_ref "$port" "$hash")"
  clear_force_replace "$port"
  ensure_oras
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-ci-reg.XXXXXX")"
  tarball=""
  miss=""
  # Token present: require login so private GHCR packages are visible.
  # Anonymous fetch only when no token (public packages / empty GHCR).
  if [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ] && ! oras_login; then
    miss="login failed"
  elif ! oras manifest fetch "$ref" >/dev/null 2>&1; then
    miss="no manifest"
  elif ! oras pull "$ref" -o "$tmp" >/dev/null 2>&1; then
    miss="pull failed"
  else
    for f in "$tmp"/*.tar.zst "$tmp"/*.tar.zstd; do
      [ -f "$f" ] || continue
      tarball="$f"
      break
    done
    [ -n "$tarball" ] || miss="no tarball"
  fi
  # What the registry lacks, an earlier job of this run may have built.
  stored=""
  if [ -n "$miss" ] && stored="$(store_find "$port" "$hash")"; then
    tarball="$stored"
    miss=""
  fi
  if [ -n "$miss" ]; then
    rm -rf "$tmp"
    mark_force_replace "$port" "$hash"
    echo "registry miss ${port}: ${miss} ${hash}"
    return 0
  fi
  mkdir -p "$ROOT/target"
  # (A record that is here is of the build that is here: the artifact
  # brings its own, or was packed without one.)
  if requires_piece "$port"; then
    rm -f "$(myos_requires_stamp "$port")"
  fi
  if ! tar -C "$ROOT" --zstd --no-same-owner -xf "$tarball" 2>/dev/null; then
    rm -rf "$tmp"
    mark_force_replace "$port" "$hash"
    echo "registry miss ${port}: extract failed ${hash}"
    return 0
  fi
  rewrite_manifest_paths "$port"
  rm -rf "$tmp"
  if port_is_current "$port"; then
    clear_force_replace "$port"
    # The output hash, as the registry has it (the artifact's own stamp
    # says the same; one without is recorded from its files).
    if has_outputs_key "$port"; then
      if [ -n "$stored" ]; then
        outputs="$(store_outputs "$stored")" || outputs=""
      else
        outputs="$(oras manifest fetch "$ref" 2>/dev/null | annotation_outputs)" || outputs=""
      fi
      if [ -n "$outputs" ]; then
        cache_outputs "$port" "$hash" "$outputs"
      fi
      [ -f "$(myos_outputs_stamp "$port")" ] || myos_outputs_record "$port" >/dev/null
    fi
    echo "registry hit ${port} ${hash}${stored:+ (from the store of this run)}"
  else
    mark_force_replace "$port" "$hash"
    echo "registry miss ${port}: not current after extract ${hash}"
    # Name what the package lacks: the port is rebuilt (or completed) and
    # pushed in its place, and the log says why.
    while IFS= read -r f; do
      { [ -z "$f" ] || [ -e "$ROOT/$f" ]; } || echo "registry pull ${port}: missing member ${f}"
    done <<EOF
$(port_members "$port" | awk 'NF && !seen[$0]++')
EOF
  fi
)

# The output hash's annotation is this function's argument list (`set --`).
cmd_push() (
  port="$1"
  outputs=""
  set --
  if ! can_push; then
    if [ -n "${MYOS_CI_STORE_OUT:-}" ]; then
      store_push "$port"
      return
    fi
    echo "registry skip push (disabled)"
    return 0
  fi
  if ! port_is_current "$port"; then
    echo "registry skip push ${port}: not current"
    return 0
  fi
  if ! hash="$(port_hash "$port")"; then
    echo "registry skip push ${port}: its key is undefined"
    return 0
  fi
  ref="$(registry_ref "$port" "$hash")"
  ensure_oras
  if ! oras_login; then
    echo "registry push failed ${port}: login failed"
    echo "registry push failed ${port}: login failed" >&2
    return 1
  fi
  if oras manifest fetch "$ref" >/dev/null 2>&1; then
    if needs_force_replace "$port" "$hash"; then
      echo "registry replace ${port}: remote present but pull marked replace ${hash}"
      # Drop the poisoned tag so the subsequent push publishes a fresh package.
      oras manifest delete "$ref" --force >/dev/null 2>&1 || true
    else
      echo "registry skip push ${port}: already present ${hash}"
      return 0
    fi
  fi
  # The output hash, in the outputs stamp (packed below) and on the manifest.
  if has_outputs_key "$port"; then
    outputs="$(myos_outputs_record "$port")"
    cache_outputs "$port" "$hash" "$outputs"
    set -- --annotation "${ORAS_OUTPUTS_ANNOTATION}=${outputs}"
  fi
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/myos-ci-reg.XXXXXX")"
  list="$tmp/members.txt"
  existing_members "$port" >"$list"
  if [ ! -s "$list" ]; then
    rm -rf "$tmp"
    echo "registry skip push ${port}: nothing to pack"
    return 0
  fi
  # zstd on every core: the kernels package (the disk images) is large;
  # the images are sparse (their partitions mostly unwritten), kept so.
  tar -C "$ROOT" --sparse -I 'zstd -T0' -cf "$tmp/${port}.tar.zst" -T "$list"
  # The jobs that found the same dependency missing build it in parallel,
  # and the pack takes long enough (a minute for a large port) for every
  # one of them to have seen the tag empty above: ask again.
  if oras manifest fetch "$ref" >/dev/null 2>&1; then
    rm -rf "$tmp"
    echo "registry skip push ${port}: already present ${hash} (pushed meanwhile)"
    return 0
  fi
  # oras push rejects absolute file paths; push from $tmp with a relative name.
  set +e
  (
    cd "$tmp" && oras push "$ref" \
      --artifact-type "$ORAS_ARTIFACT_TYPE" "$@" \
      "${port}.tar.zst:${ORAS_LAYER_TYPE}" >/dev/null
  ) 2>"$tmp/oras.err"
  status=$?
  set -e
  if [ "$status" -ne 0 ]; then
    echo "registry push failed ${port}"
    echo "registry push failed ${port}" >&2
    if [ -s "$tmp/oras.err" ]; then
      cat "$tmp/oras.err"
      cat "$tmp/oras.err" >&2
    fi
    rm -rf "$tmp"
    return 1
  fi
  try_public_package "$port"
  clear_force_replace "$port"
  rm -rf "$tmp"
  # A registry has no "put if absent": a push between the check and ours
  # was overwritten, and one after ours overwrote it. The tag's record now
  # says whose build stays; when it is not this one, the caller is told the
  # port was already there and takes that build before keying anything on
  # its own (ci-build-port.sh). What is left of the race is the time
  # between two requests, not the pack's.
  if [ -n "${outputs:-}" ]; then
    if theirs="$(oras manifest fetch "$ref" 2>/dev/null | annotation_outputs)" && [ "$theirs" != "$outputs" ]; then
      cache_outputs "$port" "$hash" "$theirs"
      echo "registry skip push ${port}: already present ${hash} (another build's outputs replaced this push)"
      return 0
    fi
  fi
  echo "registry push ${port} ${hash}"
  push_requires "$port" "$ref"
)

# The CI plan: of the pieces of the PORTs given, in build order, the ones
# the registry lacks at their input hash (manifests only, no download), one
# `<port> <state>` per line. A hit's output hash goes to
# target/.myos-dep-hash/, where the hashes of the ports after it find it.
# The state is `missing` for a port with a key the registry has nothing
# under, and `undefined` for one whose dependency the registry lacks: it has
# no key until that dependency is pushed, and may be a hit then, the
# dependency's outputs unchanged (the plan's second stage asks again,
# scripts/ci-ports-plan.sh).
cmd_plan() (
  misses=""
  undefined=" "
  # One answer per piece and key for the whole plan (myos_piece_output_record).
  MYOS_DEP_HASH_MISSES="$(mktemp -d)"
  export MYOS_DEP_HASH_MISSES
  trap 'rm -rf "$MYOS_DEP_HASH_MISSES"' EXIT
  ensure_oras >&2
  if [ -n "${GITHUB_TOKEN:-${GH_TOKEN:-}}" ]; then
    oras_login >&2 || true
  fi
  for port in "$@"; do
    for piece in $(port_pieces "$port"); do
      if ! hash="$(port_hash "$piece")"; then
        echo "registry lacks ${piece}: its key is undefined (a dependency's outputs are not in the registry)" >&2
        misses="$misses $port"
        undefined="$undefined$port "
        continue
      fi
      ref="$(registry_ref "$piece" "$hash")"
      if json="$(oras manifest fetch "$ref" 2>/dev/null)"; then
        echo "registry has ${piece} ${hash}" >&2
        if has_outputs_key "$piece" && outputs="$(printf '%s\n' "$json" | annotation_outputs)" && [ -n "$outputs" ]; then
          cache_outputs "$piece" "$hash" "$outputs"
        fi
      elif file="$(store_find "$piece" "$hash")"; then
        echo "registry has ${piece} ${hash} (in the run's store)" >&2
        if has_outputs_key "$piece" && outputs="$(store_outputs "$file")"; then
          cache_outputs "$piece" "$hash" "$outputs"
        fi
      else
        echo "registry lacks ${piece} ${hash}" >&2
        misses="$misses $port"
      fi
    done
  done
  # shellcheck disable=SC2086
  for port in $(printf '%s\n' $misses | awk 'NF && !seen[$0]++'); do
    case "$undefined" in
      *" $port "*) echo "$port undefined" ;;
      *) echo "$port missing" ;;
    esac
  done
)

# PORT's output hash per piece (`<piece> <hash>`): recorded from its files
# when it is current here, else the registry's.
cmd_outputs() (
  port="$1"
  for piece in $(port_pieces "$port"); do
    if ! hash="$(port_hash "$piece")"; then
      echo "error: ${piece}: its key is undefined" >&2
      return 1
    fi
    if ! h="$(myos_piece_output_hash "$piece" "$hash")"; then
      echo "error: ${piece}: outputs neither built here nor in the registry" >&2
      return 1
    fi
    echo "$piece $h"
  done
)

# CMD (pull, push, exists) for each piece of PORT: exists fails when a
# piece is missing.
run_pieces() (
  status=0
  for piece in $(port_pieces "$2"); do
    "cmd_$1" "$piece" || status=1
  done
  return $status
)

run_many() (
  # shellcheck disable=SC2086
  for port in $ALL_PORTS; do
    run_pieces "$1" "$port"
  done
)

[ $# -ge 1 ] || usage
CMD="$1"
PORT="${2:-}"
case "$CMD" in
  current)
    [ -n "$PORT" ] || usage
    port_is_current "$PORT"
    ;;
  exists)
    [ -n "$PORT" ] || usage
    run_pieces exists "$PORT"
    ;;
  login)
    cmd_login
    ;;
  plan)
    shift
    cmd_plan "$@"
    ;;
  outputs)
    [ -n "$PORT" ] || usage
    cmd_outputs "$PORT"
    ;;
  pull-candidate)
    [ -n "$PORT" ] || usage
    cmd_candidate "$PORT"
    ;;
  pull-store)
    [ -n "$PORT" ] && [ -n "${3:-}" ] || usage
    cmd_store "$PORT" "$3"
    ;;
  pull|push)
    [ -n "$PORT" ] || usage
    if [ "$PORT" = all ]; then
      run_many "$CMD"
    else
      port_hash "$PORT" >/dev/null
      run_pieces "$CMD" "$PORT"
    fi
    ;;
  *) usage ;;
esac