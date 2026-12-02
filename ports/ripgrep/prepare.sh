#!/bin/sh
# Fetch ripgrep, apply minimal myos Cargo.toml patch section + pcre2-sys build hook.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=ports/ripgrep/versions.env
. "$ROOT/ports/ripgrep/versions.env"

# cargo of the pinned nightly: rustup's, or on myos (MYOS_SELF_HOST) the
# rustc app's, which is that one.
nightly_cargo() {
  if [ -n "${MYOS_SELF_HOST-}" ]; then
    cargo "$@"
  else
    cargo "+${MYOS_NIGHTLY:-nightly-2026-07-26}" "$@"
  fi
}

"$ROOT/ports/ripgrep/fetch.sh"
"$ROOT/packages/coreutils/prepare.sh"

RG="$ROOT/target/ripgrep-src"
mkdir -p "$RG/.cargo"
cp "$ROOT/ports/ripgrep/cargo-config.toml" "$RG/.cargo/config.toml"
# Absolute newlib link paths (cargo cwd is ripgrep-src; relative ../../ can break).
# Portable in-place edit (GNU and BSD sed disagree about -i syntax).
python3 - "$RG/.cargo/config.toml" "$ROOT" <<'PYRGCFG'
from pathlib import Path
import sys

p = Path(sys.argv[1])
text = p.read_text()
text = text.replace("-L../../target/newlib-", "-L" + sys.argv[2] + "/target/newlib-")
p.write_text(text)
PYRGCFG


# Size profile for myos embedding (PT_LOAD must fit MAX_INIT_PAGES).
if ! grep -q '\[profile.release-myos\]' "$RG/Cargo.toml"; then
  cat >>"$RG/Cargo.toml" <<'PROF'

# --- myos: applied by ports/ripgrep/prepare.sh (not upstream) ---
[profile.release-myos]
inherits = "release"
opt-level = "z"
lto = "fat"
codegen-units = 1
strip = "symbols"
debug = false
panic = "abort"
incremental = false
# --- end myos profile ---
PROF
fi

# Ensure [patch.crates-io] for myos libc (pcre2-sys needs libc::c_int on myos).
if ! grep -q '\[patch.crates-io\]' "$RG/Cargo.toml"; then
  cat >>"$RG/Cargo.toml" <<'PATCH'

# --- myos: applied by ports/ripgrep/prepare.sh (not upstream) ---
[patch.crates-io]
errno = { path = "../../target/patched-crates/errno-0.3.14" }
libc = { path = "../../target/patched-crates/libc-0.2.189" }
rustix = { path = "../../target/patched-crates/rustix-1.1.4" }
getrandom = { path = "../../target/patched-crates/getrandom-0.2.17" }
# --- end myos ---
PATCH
fi

# Force lockfile onto patched libc 0.2.189 when pcre2 pulls a different 0.2.x.
(
  cd "$RG"
  unset RUSTC
  nightly_cargo update -p libc >/dev/null 2>&1 || true
)

# Patch pcre2-sys build.rs once cargo has fetched it (prefer prebuilt PCRE2).
find_pcre2_sys() (
  ver="$PCRE2_SYS_VERSION"
  for root in \
    "${CARGO_HOME:-$HOME/.cargo}/registry/src" \
    "/usr/local/cargo/registry/src"
  do
    for dir in "$root"/index.crates.io-*; do
      [ -d "$dir/pcre2-sys-$ver" ] || continue
      printf '%s\n' "$dir/pcre2-sys-$ver"
      return 0
    done
  done
  return 1
)

# Ensure the crate is downloaded.
(
  cd "$RG"
  unset RUSTC
  nightly_cargo fetch --locked 2>/dev/null \
    || nightly_cargo fetch
)

PCRE2_SYS="$(find_pcre2_sys)" || {
  # Trigger download via metadata with feature
  ( cd "$RG" && nightly_cargo metadata --features pcre2 -q >/dev/null )
  PCRE2_SYS="$(find_pcre2_sys)"
}
if [ -z "${PCRE2_SYS:-}" ] || [ ! -d "$PCRE2_SYS" ]; then
  echo "error: pcre2-sys-$PCRE2_SYS_VERSION not in cargo registry" >&2
  exit 1
fi
if ! grep -q 'PCRE2_LIB_DIR' "$PCRE2_SYS/build.rs"; then
  cp "$ROOT/ports/ripgrep/pcre2-sys-build.rs" "$PCRE2_SYS/build.rs"
  echo "patched pcre2-sys-$PCRE2_SYS_VERSION build.rs (prebuilt PCRE2 + no JIT on myos)"
else
  echo "pcre2-sys build.rs already myos-aware"
fi


# ignore: non-unix from_path returns "unsupported platform" so WalkBuilder never
# yields explicit file paths on myos. Rewrite stub to use fs::metadata (SYS_STAT).
IGNORE_WALK="$(find "$RG" -path '*/crates/ignore/src/walk.rs' | head -1)"
if [ -n "$IGNORE_WALK" ]; then
  python3 "$ROOT/ports/ripgrep/patch-ignore-myos.py" "$IGNORE_WALK"
fi

echo "ripgrep myos tree ready at $RG"
