#!/bin/sh
# Cross-build the Rust compiler and cargo with myos as their host, for the
# arches MYOS_RUSTC_ARCHES lists (all three by default), into
# target/rustc-<arch>:
#
#   bin/rustc, bin/cargo
#   lib/librustc_driver-*.so        the compiler, LLVM in it
#   lib/rustlib/<triple>/lib        the std of <arch>-unknown-myos-mlibc
#   lib/rustlib/<triple>/bin/rust-lld   the linker rustc runs: a script
#                                   over the llvm app's lld (files/)
#
# The source is the pinned nightly's (fetch.sh), with myos in it
# (README.md): rust-myos.myos.patch on the compiler, the std's own wiring
# on library/ (toolchain/std/patches), port-crates.py on the vendored
# crates. Its own build system does the rest, in one tree
# (target/rustc-build):
#
#   stage 0   the beta compiler its stage0 file names, downloaded
#   stage 1   the compiler for the build machine, from this source: the
#             first one that knows the myos targets. Its LLVM is the one
#             Rust's CI built for this commit, downloaded too
#   std       for <arch>-unknown-myos-mlibc, by stage 1
#   stage 2   the compiler and cargo for myos, by stage 1, linked against
#             that std and the llvm package's LLVM
#
# LLVM for myos is the llvm package's (packages/llvm: upstream LLVM of
# the major this compiler is written for, not the fork its source
# carries): the libraries that port keeps beside its program, static,
# against mlibc and libc++ (target/llvm-<arch>/dev), with their
# llvm-config for the build machine. cargo's TLS is the mlibc build of
# LibreSSL; curl, libgit2, libssh2 and zlib are the copies their crates
# carry.
#
# On myos (scripts/self-host-toolchain.sh): the compiler for the arch it
# runs on, built by the rustc app, which is this nightly and stands in
# for the beta (stage 0: the build system sees the same version and
# builds as a distribution does from its own last release), against the
# LLVM libraries there (MYOS_LLVM_DEV: the ones packages/llvm/build.sh
# made there, or the llvm-dev app's):
#
#   stage 1   the compiler for myos, from this source, by the rustc app
#   std       for <arch>-unknown-myos-mlibc and the bare-metal targets,
#             by stage 1
#
# No cargo yet (issue #829).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=scripts/myos-c-userspace-lib.sh
. "$ROOT/scripts/myos-c-userspace-lib.sh"
# shellcheck source=packages/rustc/port.env
. "$HERE/port.env" # PORT_LIBC: the libc myos_write_cross_cc links
# shellcheck source=packages/rustc/versions.env
. "$HERE/versions.env"

if myos_rustc_is_current || myos_port_reuse rustc; then
  echo "rustc up to date"
  exit 0
fi

"$HERE/fetch.sh"
if myos_self_host; then
  # The system's C library and LLVM: the llvm app's.
  "$ROOT/toolchain/newlib/tool-wrappers.sh"
else
  "$ROOT/toolchain/mlibc/build.sh"
  "$ROOT/toolchain/libcxx/build.sh"
  "$ROOT/ports/libressl/build.sh"
  MYOS_LLVM_ARCHES="$MYOS_RUSTC_ARCHES" "$ROOT/packages/llvm/build.sh"
  myos_ensure_llvm_bin
fi
# The binutils: newlib's tool wrappers, <triple>-ar and -strip, over
# LLVM's (as packages/llvm).
export PATH="$ROOT/target/newlib-bin:$PATH"
for tool in patch curl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool not found (README.md)" >&2
    exit 1
  fi
done

T="$ROOT/target"
SRC="$T/rustc-src"
BUILD="$T/rustc-build"
STD="$ROOT/toolchain/std"
if myos_self_host; then
  # The rustc app's linker: lld with the system's mlibc (files/rust-lld).
  RUST_LLD="$(rustc --print target-libdir)/../bin/rust-lld"
  [ -x "$RUST_LLD" ] || { echo "error: no rust-lld beside the rustc app's std" >&2; exit 1; }
else
  # The pinned nightly's lld, for the links of myos programs on the build
  # machine (the std port's linker too, targets/*.json).
  RUST_LLD="$(dirname "$(rustc "+$MYOS_NIGHTLY" --print target-libdir)")/bin/rust-lld"
  [ -x "$RUST_LLD" ] || { echo "error: no rust-lld in the $MYOS_NIGHTLY toolchain" >&2; exit 1; }
  # (Run by its path: through the build's watch, which keeps the links.)
  RUST_LLD="$(myos_watched_linker "$RUST_LLD")"
fi

# myos in the source, on the pristine tree: once per set of patches, so
# that a second run does not touch the sources (and rebuild everything).
# (On myos the std's wiring is the tree's own, with no hash of it.)
prep="$({ cat "$HERE/rust-myos.myos.patch" "$HERE/port-crates.py"; myos_self_host || myos_sysroot_version_hash; } | sha256sum | cut -d' ' -f1)"
if [ "$(cat "$SRC/.myos-patched" 2>/dev/null)" != "$prep" ]; then
  if [ -e "$SRC/.myos-patched" ]; then
    rm -f "$SRC/.myos-fetched"
    "$HERE/fetch.sh"
  fi
  echo "==> rustc: myos in the source"
  patch -d "$SRC" -p1 -s <"$HERE/rust-myos.myos.patch"
  mv "$SRC/library" "$SRC/library.pristine"
  python3 "$STD/patches/wire-myos.py" "$SRC/library" "$SRC/library.pristine" >/dev/null
  rm -rf "$SRC/library.pristine"
  python3 "$HERE/port-crates.py" "$SRC/vendor" "$STD/patches/libc-myos.patch" >/dev/null
  printf '%s' "$prep" >"$SRC/.myos-patched"
fi

# write_toolchain ARCH DIR: the cross tools of one arch.
write_toolchain() (
  arch="$1" tc="$2" self=
  ! myos_self_host || self=1
  mkdir -p "$tc"
  myos_write_cross_cc "$arch" "$tc/cc.real"
  myos_write_cross_cxx "$arch" "$tc/c++.real"
  for c in cc c++; do
    cat >"$tc/$c" <<EOF
#!/bin/sh
# The cross compiler behind a filter: a build script's cc crate names the
# Rust target (--target=$arch-unknown-myos-mlibc), which this clang does
# not know; the driver below names the one it compiles for. The arguments
# kept are added after the given ones, which are then dropped.
n=\$#
for a in "\$@"; do
  case "\$a" in
    --target=*-myos-mlibc | --target=*-myos) ;;
    *) set -- "\$@" "\$a" ;;
  esac
done
shift "\$n"
exec "$tc/$c.real" "\$@"
EOF
    chmod +x "$tc/$c"
  done
  # rustc's linker for the target on the build machine, as files/rust-lld
  # is on myos: lld with where mlibc and LLVM's runtimes are.
  cat >"$tc/ld" <<EOF
#!/bin/sh
# A shared object and a program over shared objects link the shared
# mlibc; such a program starts through /lib/ld.so and takes its entry
# from mlibc's crt0.o (std's own is in the shared object that holds std).
# Any other program is a static PIE.
mlibc="$T/mlibc-$arch"
cxx="$T/libcxx-$arch"
# The build system writes some arguments for a compiler driver
# (-Wl,a,b): they are the linker's a b. The linker's arguments are added
# after the given ones, which are then dropped.
shared=0 dynamic=0 n=\$#
for a in "\$@"; do
  case "\$a" in
    -shared) shared=1 ;;
    *.so) dynamic=1 ;;
  esac
  case "\$a" in
    -Wl,-z,origin)
      # \$ORIGIN in a RUNPATH needs no flag, and mlibc's ld.so says so of
      # one it does not know at every start.
      continue ;;
    -Wl,--compress-debug-sections=*)
      # The build asks for zlib-compressed debug sections: the llvm
      # app's lld has no zlib, and the result is stripped (no debug
      # sections at all).
      continue ;;
    -Wl,*)
      IFS=,
      set -f
      set -- "\$@" \${a#-Wl,}
      set +f
      unset IFS ;;
    *) set -- "\$@" "\$a" ;;
  esac
done
shift "\$n"
if [ -n "$self" ]; then
  # On myos: the rustc app's own link, which knows all of that.
  exec "$RUST_LLD" "\$@"
elif [ "\$shared" = 1 ]; then
  exec "$RUST_LLD" -flavor gnu "\$@" --hash-style=gnu -L"\$mlibc/shared" -L"\$mlibc/lib" -L"\$cxx/lib"
elif [ "\$dynamic" = 1 ]; then
  exec "$RUST_LLD" -flavor gnu "\$@" "\$mlibc/lib/crt0.o" --dynamic-linker=/lib/ld.so --export-dynamic \\
    --hash-style=gnu -L"\$mlibc/shared" -L"\$mlibc/lib" -L"\$cxx/lib"
else
  # No dynamic linker: lld then settles the weak symbols a static
  # program leaves undefined itself.
  exec "$RUST_LLD" -flavor gnu "\$@" --no-dynamic-linker -L"\$mlibc/lib" -L"\$cxx/lib"
fi
EOF
  chmod +x "$tc/ld"
)

# bare_targets ARCH: the bare-metal targets of the arch, the kernel's
# (soft float) and the no_std programs' (hard float, where it differs):
# rust-toolchain.toml's, kernel/build.rs's `user_target`.
bare_targets() {
  case "$1" in
    x86_64) echo x86_64-unknown-none ;;
    aarch64) echo aarch64-unknown-none-softfloat aarch64-unknown-none ;;
    riscv64) echo riscv64imac-unknown-none-elf riscv64gc-unknown-none-elf ;;
  esac
}

build_arch() (
  arch="$1" triple="$1-unknown-myos-mlibc" out="$T/rustc-$1" tc="$T/rustc-tc-$1" llvm="$T/llvm-$1/dev"
  if myos_self_host; then
    # The compiler built is the one of the machine that builds it, by the
    # rustc app (stage 0), against the LLVM libraries there.
    # local-rebuild: stage 0 is this source's own compiler, not the beta
    # before it. rustfmt: there is none for myos, and only `x fmt` and the
    # tests run one; a path keeps the build system from fetching it.
    host="$triple" stage=1 stage0="rustc = \"$(command -v rustc)\"
cargo = \"$(command -v cargo)\"
rustfmt = \"$(dirname "$(command -v rustc)")/rustfmt\"
local-rebuild = true"
    [ -d "$llvm" ] || llvm="${MYOS_LLVM_DEV:-/lib/llvm-dev}"
    [ -f "$llvm/bin/llvm-config" ] || { echo "error: no LLVM libraries in $llvm (the llvm-dev app)" >&2; exit 1; }
  else
    host="$(rustc "+$MYOS_NIGHTLY" -vV | sed -n 's/^host: //p')" stage=2 stage0=
  fi
  write_toolchain "$arch" "$tc"

  mkdir -p "$BUILD"
  cat >"$BUILD/bootstrap-$arch.toml" <<EOF
# Written by packages/rustc/build.sh.
change-id = "ignore"

[build]
build = "$host"
$stage0
build-dir = "$BUILD"
# Everything from the tarball's vendor/: no network but for stage 0 and
# the build machine's LLVM.
vendor = true
locked-deps = true
docs = false
submodules = false
extended = false
# The builtins in Rust: the C ones would be compiled for a target this
# clang does not know.
optimized-compiler-builtins = false

[llvm]
# For the build machine's compiler (stage 1): the LLVM Rust's CI built for
# this commit. On myos the only compiler is the target's, with its LLVM.
download-ci-llvm = $([ "$host" = "$triple" ] && echo false || echo true)

[rust]
channel = "nightly"
download-rustc = false
debug = false
debug-assertions = false
incremental = false
# The patched crates warn in places.
deny-warnings = false
lld = false
llvm-tools = false
# No test is run: without this the build asks for the FileCheck of an
# LLVM it is given (llvm-config's), which the llvm package does not keep.
codegen-tests = false

[target.$triple]
cc = "$tc/cc"
cxx = "$tc/c++"
ar = "$(command -v "${arch}-unknown-myos-ar")"
ranlib = "$(command -v "${arch}-unknown-myos-ranlib")"
linker = "$tc/ld"
llvm-config = "$llvm/bin/llvm-config"
EOF
  # The bare-metal targets of the arch (below): no C in their library,
  # but the build wants every tool of a target named before it starts,
  # and finds none by the names it guesses on myos (c++, ar).
  for bare in $(bare_targets "$arch"); do
    printf '\n[target.%s]\ncc = "%s"\ncxx = "%s"\nar = "%s"\nranlib = "%s"\n' "$bare" \
      "$(command -v clang)" "$(command -v clang++)" \
      "$(command -v "${arch}-unknown-myos-ar")" "$(command -v "${arch}-unknown-myos-ranlib")" \
      >>"$BUILD/bootstrap-$arch.toml"
  done
  # python3 by the name the system has it under.
  py="$(command -v python3 || command -v python)"
  echo "==> rustc ($triple)"
  # cargo's TLS: the mlibc build of LibreSSL (openssl-sys reads
  # <TRIPLE>_OPENSSL_DIR). Not the std port's own cargo settings.
  var="$(printf '%s' "$triple" | tr '[:lower:]-' '[:upper:]_')"
  (
    cd "$SRC"
    env -u RUSTC -u RUSTFLAGS -u MYOS_SYSROOT -u RUSTC_BOOTSTRAP \
      "${var}_OPENSSL_DIR=$T/libressl-mlibc-$arch" "${var}_OPENSSL_STATIC=1" \
      "$py" x.py build --config "$BUILD/bootstrap-$arch.toml" --stage "$stage" \
      compiler/rustc $(myos_self_host || echo src/tools/cargo) --host "$triple" --target "$triple"
  ) >"$BUILD/build-$arch.log" 2>&1 \
    || { # (myos's grep, sbase's, has no -A: the log's end alone there.)
      myos_self_host || grep -n "^error" -A12 "$BUILD/build-$arch.log" | head -80 >&2 || true; tail -20 "$BUILD/build-$arch.log" >&2; exit 1; }
  # core, alloc and compiler_builtins for the arch's bare-metal targets,
  # by the same stage 1 compiler: what the kernel, its modules and the
  # no_std programs are built for (as `rustup target add` gives a host).
  # With the compiler's own target in the list: the build lays the
  # stage 1 compiler's libraries out anew for the targets it is given.
  (
    cd "$SRC"
    env -u RUSTC -u RUSTFLAGS -u MYOS_SYSROOT -u RUSTC_BOOTSTRAP \
      "$py" x.py build --config "$BUILD/bootstrap-$arch.toml" --stage 1 library \
      --target "$triple$(for bare in $(bare_targets "$arch"); do printf ',%s' "$bare"; done)"
  ) >"$BUILD/build-bare-$arch.log" 2>&1 \
    || { myos_self_host || grep -n "^error" -A12 "$BUILD/build-bare-$arch.log" | head -80 >&2 || true; tail -20 "$BUILD/build-bare-$arch.log" >&2; exit 1; }
  stage2="$BUILD/$triple/stage$stage"
  std="$BUILD/$host/stage1/lib/rustlib/$triple/lib"
  tools="$BUILD/$host/stage2-tools/$triple/release"
  rm -rf "$out"
  mkdir -p "$out/bin" "$out/lib/rustlib/$triple/lib" "$out/lib/rustlib/$triple/bin"
  cp "$stage2/bin/rustc" "$out/bin/"
  myos_self_host || cp "$tools/cargo" "$out/bin/"
  cp "$stage2"/lib/librustc_driver-*.so "$out/lib/"
  "${arch}-unknown-myos-strip" -s "$out"/bin/* "$out"/lib/librustc_driver-*.so
  # The std: each crate's rlib and the metadata beside it (the rlib holds
  # a stub). Not the shared libstd (a program links std's rlibs), nor the
  # metadata of the compiler's own crates, which is in the same directory.
  for f in "$std"/*.rlib; do
    b="$(basename "$f" .rlib)"
    cp "$f" "$out/lib/rustlib/$triple/lib/"
    [ ! -e "$std/$b.rmeta" ] || cp "$std/$b.rmeta" "$out/lib/rustlib/$triple/lib/"
  done
  for bare in $(bare_targets "$arch"); do
    mkdir -p "$out/lib/rustlib/$bare/lib"
    cp "$BUILD/$host/stage1/lib/rustlib/$bare/lib/"*.rlib "$BUILD/$host/stage1/lib/rustlib/$bare/lib/"*.rmeta \
      "$out/lib/rustlib/$bare/lib/"
  done
  cp "$HERE/files/rust-lld" "$out/lib/rustlib/$triple/bin/rust-lld"
  chmod +x "$out/lib/rustlib/$triple/bin/rust-lld"
  echo "rustc ($arch) -> $out"
)

# The arches MYOS_RUSTC_ARCHES lists, a stamp each: CI builds one per job
# (PORT_ARCH_JOBS).
hash="$(myos_self_host || myos_rustc_version_hash)"
for arch in $MYOS_RUSTC_ARCHES; do
  if MYOS_RUSTC_ARCHES="$arch" myos_rustc_is_current; then
    continue
  fi
  build_arch "$arch"
  myos_self_host || printf '%s\n' "$hash" >"$T/.myos-rustc-$arch-version"
done
