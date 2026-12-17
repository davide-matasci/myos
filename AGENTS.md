# Instructions for AI agents

This file is for AI coding agents (and humans) working on myos. `CLAUDE.md`
imports it. Read `README.md` for the overview and the subsystem notes in
`docs/` before changing an area they cover.

## What myos is

A small Rust kernel (`#![no_std]`) that boots through Limine in QEMU on
**x86_64** (BIOS and UEFI), **AArch64** and **RISC-V** (riscv64), with a
VFS, kernel modules, preemptive scheduling, signals, sound, networking (smoltcp in
userspace) and a C/Rust userspace built on newlib + libgloss (or, per port,
mlibc: `docs/mlibc.md`). Ported programs
(oksh, sbase, ubase, ripgrep, tcc, uutils coreutils, vim, git, curl,
dropbear, ...) are fetched and cross-built at build time; the ones a boot
does not need are packages (`packages/`, published to a rolling GitHub
release, installed on the running system as apps with `get-myos` and run
with `run-myos`).

Every change has to work on **all three arches**. Readability is a goal:
match the surrounding code's naming, idiom and comment density.

## Layout

| Path | What |
|------|------|
| `src/` | host launcher (`main.rs`: QEMU per arch, the test modes), image/initramfs assembly (`initramfs.rs`, `limine_image.rs`), the boot test's host side (`boot_test.rs`), the packages (`packages.rs`) |
| `build.rs` | builds the x86_64 kernel and the disk images; checks port artifacts per enabled feature |
| `kernel/` | the kernel (`arch/`, `task/`, `fs/`, `user/`, `modules/`, `dt.rs` for the device tree) |
| `modules/` | loadable kernel modules and their `#[repr(C)]` ABI (`modules/abi`); the console module also holds the keymaps and the `ps2-scancode` crate |
| `user/` | native userspace: Rust (init, netd, the sound server sndd, smokes, `myos_user` lib), C (`user/c`: hello, play/rec and the test smokes; `user/c-mlibc`: the same against mlibc) and the boot tests' runner (`user/tests`); one `port.env` per program; `user/mkinitramfs`, the packer a build on myos ends with (`scripts/self-host.sh`) |
| `toolchain/` | newlib + libgloss/myos, mlibc (`toolchain/mlibc`, the second C library a port opts into with `PORT_LIBC=mlibc`), the C both libcs share (`toolchain/libmyos`), LLVM's C++ runtimes against mlibc (`toolchain/libcxx`: libc++, libc++abi, libunwind), the Rust `std` port (`toolchain/std`); all ports too (`port.env`: newlib and the sysroot of kind `toolchain`, with CI jobs of their own; mlibc a plain one, built and cached as any port) |
| `ports/<name>/` | one directory per ported program in the image: `port.env` (descriptor, `docs/ports.md`), `versions.env` (pin), `fetch.sh`, `build.sh`, `*.myos.patch`, notes |
| `packages/<name>/` | the same, for programs CI builds and publishes but the image does not carry (the directory is the list; `get-myos` installs them as apps, `run-myos` runs them, `docs/packages.md`); a port moves between the two by moving its directory |
| `linux-compat/` | optional Linux syscall layer userspace (launcher, musl build, tests, `get-alpine`) |
| `scripts/` | CI scripts, registry, `ports.sh` (reads the descriptors), thin wrappers for port builds |
| `targets/` | custom Rust target specs for userspace |
| `boot/` | boot files other than Limine's: `boot/rpi3` (the Raspberry Pi 3's ARM stub and U-Boot build, `docs/raspberry-pi.md`) |
| `etc/` | `etc/policy`, the default security policy (`/etc/policy` in the image, and the kernel's fallback; `docs/security.md`) |
| `docs/` | design notes per subsystem (signals, sockets, Linux layer, security, ...) |
| `target/` | all build output and fetched sources (never committed) |

## Building

Prerequisites are listed in `README.md` (QEMU for 3 arches, clang + lld,
make, git, curl, rsync, patch, ...). `rust-toolchain.toml` pins the nightly;
don't change it except through `scripts/bump-nightly.sh`.

```sh
./toolchain/newlib/build.sh          # newlib + libgloss for the 3 arches (once)
./toolchain/mlibc/build.sh           # mlibc for the 3 arches (once; meson, ninja, clang 19+)
./toolchain/libcxx/build.sh          # libc++, libc++abi, libunwind against mlibc (once; cmake, clang 20+)
./ports/<name>/build.sh              # a port; skips itself when up to date
cargo build                          # x86_64 kernel + images (target/*.img)
cargo run -- [uefi|aarch64|riscv64]  # build and boot in QEMU (default: x86 BIOS)
```

- `build.rs` runs the build script of every port of the image itself when
  its outputs are missing (or fails with that script's error). The
  initramfs packer refuses a missing file instead of silently leaving it
  out, and re-packs the images when a packed file under `target/` changes.
  What is in the image is decided by the port descriptors (`port.env`,
  `docs/ports.md`): every `ports/`, `user/` and `toolchain/` directory
  with one is in, `packages/` directories are built but not shipped. There
  are no per-port Cargo features.
- `--features linux_compat` adds the optional Linux layer; build its pieces
  first with `./linux-compat/build.sh` (see `docs/linux-compat.md`).
- The aarch64 and riscv64 kernels are built by the launcher; to just
  type-check: `cargo check -p kernel --target {x86_64-unknown-none,aarch64-unknown-none-softfloat,riscv64imac-unknown-none-elf}`.
- First builds are slow (fetching and cross-building ports, newlib, the
  `std` sysroot). Everything lands in `target/`. Pulling CI's cached ports
  instead is much faster: "Fast local setup" below.

## Testing

The real test is booting: `test` boots headless, logs in and runs the
selected tests **in the guest** (the ports' `test.sh`, the kernel's
`user/tests/kernel.sh`; every test carries tags, `docs/testing.md`),
while the host watches the console for `TEST <name> PASS|FAIL` lines
(`src/boot_test.rs`, `docs/testing.md`). QEMU runs under TCG, so a boot
takes minutes; on a host with `/dev/kvm`, `MYOS_X86_ACCEL=kvm` runs the
x86 boots on the host's CPU (as CI does), about twice as fast.

```sh
cargo run -- test-mini                     # the quick tests: --skip net,pkg,heavy,install,alpine-disk
cargo run -- aarch64 test-mini             # also riscv64, uefi
cargo run -- test                          # every test: + packages, HTTPS, SSH, Alpine, curated os-test (must be 100%)
cargo run -- test --tags netfs --skip heavy   # a selection by tag; a test's name is one of its tags
cargo run -- packages                      # the package tarballs + indexes (target/packages/)
scripts/local-ci.sh [bios|uefi|aarch64|riscv64] [mini|full]   # the same with OOM/TCG settings for a loaded host
cargo test -p myos-abi -p ps2-scancode -p ext2fs -p fatvol -p sdio -p iwx -p mtw -p bwfm -p wpa   # host unit tests (ext2fs needs e2fsprogs, fatvol dosfstools and mtools)
cargo test --manifest-path target/smoltcp-myos/Cargo.toml --lib   # netd's patched smoltcp (user/net/smoltcp/prepare.sh lays it out)
cargo test --manifest-path user/mkinitramfs/Cargo.toml          # the packer myos runs on itself (scripts/self-host.sh)
scripts/test-port-keys.sh                  # the ports' cache keys: what an interface version moves and what it does not, and that each is recorded for the sources it has (docs/ports.md)
```

- Test on every arch you could have affected; arch-specific code needs all
  three. Don't over-test: a mini run per affected arch is usually enough
  locally, CI does the rest.
- New behavior gets a test: a function and a `t -t tags` line in the
  `test.sh` of the port or program it belongs to (`PORT_TEST` in its
  `port.env`; tag what it needs, `net`/`pkg`/`heavy`/`install`, and what it
  covers, a module's or area's name; a package's test runs after the
  install; `host.sh` with
  `PORT_HOST` when the test needs a peer on the host), the kernel's own in
  `user/tests/kernel.sh`, a smoke program under `user/c`, or an os-test in
  the curated lists
  (`packages/os-test/overlay/misc/*.tests`). A test's output is shown only
  when it fails: keep passing tests quiet.
- The full mode needs the network (GitHub, the Alpine mirror for
  `get-alpine`, and for `self_sources` the upstreams of the sources a
  build on myos takes: crates.io, static.rust-lang.org, suckless,
  sourceware, the release servers); the packages come from the build itself, served by the
  launcher to the guest (`docs/packages.md`), and the HTTP(S) tests fetch
  from the launcher's test web server (`src/test_www.rs`, `docs/testing.md`). In a sandbox with a
  TLS-intercepting proxy, append its CA to `target/cacert.pem` for local
  runs only and restore it afterwards; never commit it.

## Fast local setup (fresh container, cloud agent)

Building every port from source takes hours; CI's port cache on GHCR gets a
fresh Ubuntu 26.04 container (CI's, `Dockerfile`; on 24.04 `qemu-system-misc` has
riscv64) to its first boot in about 10 minutes (pull ~1 min,
first `cargo build` ~4 min, a `test-mini` boot ~95 s on 4 cores). In order:

```sh
sudo apt install qemu-system-x86 qemu-system-arm qemu-system-riscv \
  qemu-efi-aarch64 qemu-efi-riscv64 clang lld make meson ninja-build cmake git \
  libc6-dev rsync patch curl zstd e2fsprogs dosfstools mtools openssh-client python3
export GITHUB_REPOSITORY=davide-matasci/myos
sh -c 'set -o pipefail' || sudo ln -sf bash /bin/sh   # the scripts' sh has pipefail (dash 0.5.13+; README.md)
./scripts/ci-registry.sh pull all            # every port CI built for these sources
# 24.04's QEMU 8.2 boots riscv64 without its IOMMU (QEMU 9.2 and later have
# the device; the launcher says so once).
# What CI's build job runs next: each port's build script, which skips a
# current port but still installs what it stages (libtcc1.a into newlib).
./scripts/ports.sh --build-list all | while read -r _ s; do "./$s"; done
cargo build && cargo run -- uefi test-mini
```

What breaks in an agent sandbox (Claude Code on the web and the like):

- **Its `GITHUB_TOKEN` / `GH_TOKEN` is scoped to this repository.** GHCR
  refuses it (`registry miss ...: login failed`) and GitHub refuses it for
  the upstreams `scripts/git-retry.sh` clones ("could not read Username").
  The packages and upstreams are public: run the pull, the port loop and
  the cargo commands under `env -u GITHUB_TOKEN -u GH_TOKEN`.
- **The launcher's OVMF download fails behind a TLS-intercepting proxy**
  (`InvalidCertificate(UnknownIssuer)`: the `ovmf-prebuilt` crate has its own
  CA roots). curl it into the crate's cache; the tag and sha256 are the
  launcher's `OVMF` constant (`src/main.rs`, a `Source` of
  `~/.cargo/registry/src/*/ovmf-prebuilt-*/src/source_constants.rs`):
  ```sh
  tag=edk2-stable202505-r2 sha=ed4e5502dc6b4e1d524929b27b274f9d6e2581a4179612b5628de9660008c8e0
  curl -fsSL -o /tmp/ovmf.tar.xz "https://github.com/rust-osdev/ovmf-prebuilt/releases/download/$tag/$tag-bin.tar.xz"
  echo "$sha  /tmp/ovmf.tar.xz" | sha256sum -c - && mkdir -p target/ovmf \
    && tar -xJf /tmp/ovmf.tar.xz -C target/ovmf --strip-components=1 && printf %s "$sha" > target/ovmf/sha256
  ```
- Running without the token may need the user's permission in the agent's
  settings; ask rather than work around a refusal.

Intermittent failures (a race, a flaky boot) need a loop, not one CI run:
a race may fail a few boots in ten or none in twenty-five, so a green run
says little. Boot the unfixed base the same number of times first; a fix
is shown only when the base fails and the fix does not. Loading the host
CPUs (`sha256sum /dev/zero &` a few times) widens TCG's timing windows.
`scripts/local-ci.sh` defaults to single-threaded TCG (`MYOS_TCG_SINGLE=1`),
which hides SMP races: hunt those with `cargo run` directly.

```sh
for i in $(seq 10); do cargo run -q -- uefi test-mini > /tmp/boot$i.log 2>&1 \
  && rm /tmp/boot$i.log || echo "run $i failed"; done
```

## CI (GitHub Actions)

- `ci.yml` calls `ci-ports.yml` (cross-builds each port, cached as OCI
  artifacts on GHCR keyed by a hash of its inputs: its own sources and the
  outputs of the ports it builds against, so a change to a dependency that
  leaves its outputs the same rebuilds nothing above it; of a library
  port it is built against, a library port and the two compilers take
  the declared interface version instead, `PORT_INTERFACE`, so that of
  all that changes in the libc only a bump of that number rebuilds them,
  `scripts/ci-registry.sh`, `docs/ports.md` "Cache keys";
  its plan job, `scripts/ci-ports-plan.sh`, starts a toolchain or port job
  only for what the registry lacks, the ports over a changed one in a
  second stage, once its outputs are known; a port too long for one job, WebKitGTK,
  is built and cached an arch at a time, `PORT_ARCH_JOBS` in
  `docs/ports.md`) and `ci-runtime.yml` (build job → boot jobs).
  A pull request's jobs read those registry caches and push nothing to
  them (nor the CI image): only a push to master, the daily run and a
  dispatch of master do. What a pull request's run builds goes from job to
  job as artifacts (`docs/ports.md`, "Cache keys") and is built again at
  its next push.
- Pull requests boot **what the change needs**: the `plan` job
  (`scripts/ci-select.py`, `docs/testing.md` "In CI") selects the tests by
  tag from the changed paths (a port's directory its tests and its
  dependents', a module's its tag, the kernel or the toolchain
  everything, documentation nothing) and runs them on each arch's
  primary machine (uefi, aarch64-gicv3, riscv64 with the AIA; the variants bios,
  bios-amd with AMD's IOMMU, aarch64 with GICv2 and riscv64-plic boot the smoke set for
  a kernel change, everything on every machine for a change to what sets
  them apart), the long groups (os-test, the Alpine apk installs, the
  packages with the install tests) each in a boot of its own, on x86
  alone in a pull request (aarch64 and riscv64 boot their light tests;
  the groups there run once merged, and in a pull request that touches
  get-myos, the Linux layer, os-test or `kernel/src/arch/<arch>`); the Alpine roots the Linux layer
  tests mount (rustc, Python, an X client) come from a disk made once and
  cached. The Linux layer's musl pieces are built and
  cached like a port (`linux-compat`) in every run. The Raspberry Pi 3
  (QEMU `raspi3b`) boots its smoke tests whenever an aarch64 machine does
  (`docs/testing.md`).
- **Everything** runs on a push to master, daily, on a dispatch of
  `ci.yml` with `full_boot: true` and on a pull request labelled
  `ci:full`; a `linux` test in the selection puts the layer in the image
  (`MYOS_CI_FEATURES=linux_compat`), and the packages the selected `pkg`
  tests name in their tags are installed from the build's own mirror
  before them, four at a time. Label a pull request
  `ci:full` when the planner's rules would miss what it touches.
  Everything but what myos builds of itself (the `self-host`, `toolchain`
  and `toolchain-rust` boots: the system, a quarter of an hour, and the
  compilers, hours on a runner): those run once a month, on a dispatch
  with `self_host: true` and on a pull request labelled `ci:self-host`,
  never for a changed path (`docs/testing.md`, "In CI"). Label a pull
  request that changes what they build.
- On master (a push or the daily run) the **iso** job builds the x86_64
  hybrid ISO with the Linux layer in it and the **publish** job uploads it
  and the packages to the rolling GitHub release `rolling`, get-myos's
  default mirror (`docs/packages.md`). The ISO is not boot-tested: the bios
  and uefi boots carry the same files, and the tests module beside them
  (`docs/testing.md`), which the ISO and the release do not. A pull
  request labelled `ci:prerelease` gets the same as its own prerelease
  `pr-N` once its boots pass, a mirror to try it on hardware before the
  merge; it is deleted when the pull request closes or loses the label.
- CI runs in the `myos-ci` container (`Dockerfile`, `build-ci-image.yml`).
- **A red CI job blocks its pull request until the root cause is found and
  fixed in that same pull request**, whatever the failure looks like: a
  test that passes on a re-run, a timeout, a network error, a race in a
  test the change never touched. There are no flakes to wave through; a
  re-run can confirm a diagnosis, never replace one, and "intermittent" is
  not a cause (the loop under "Fast local setup" is how one is found). The
  only exceptions are a cause a pull request with a potential fix is
  already open for (say so in a comment, naming it, and wait for it) and
  the bug of CI's QEMU that `docs/testing.md` describes ("QEMU versions":
  the xhci panic or the `scause=0x5` trap at a PCI device's registers
  while the drivers load, nothing else): say so in a comment and re-run
  the job. A cause outside the change gets its own commit in the pull
  request.
- Changing a port's pin or build script changes its cache key; CI rebuilds
  it. The ports matrix of `ci-ports.yml` and the pack/assert lists of the
  build and boot jobs come from the descriptors. Adding a port touches
  `ports/<name>/` (with its `port.env` and `test.sh`),
  `scripts/myos-c-userspace-lib.sh` (hash + freshness functions) and
  `THIRD_PARTY_NOTICES.md`; see "Adding a port" in `docs/ports.md` and
  follow an existing port such as `ports/lua`.

## Rules and conventions

- **Shell scripts are POSIX sh** (POSIX.1-2024: `set -o pipefail` is in,
  `local`, arrays, `[[ ]]`, `<<<`, `<( )`, `${x//a/b}` and `source` are
  not), `#!/bin/sh`, so that myos's own shell (oksh) can run them:
  `scripts/check-posix-sh.sh` checks every one (shellcheck, and a syntax
  check by yash and the other POSIX shells on the host). Without `local`,
  a function that only prints, writes files or answers has a subshell for
  a body (`name() ( ... )`); one that sets something for its caller names
  its own variables `_<initials>_<name>`. A list is the positional
  parameters (`set --`), or a string split on purpose when no element can
  hold a space. A sourced file cannot find itself: its sourcer sets `ROOT`
  to the checkout first.
- **No ABI workarounds**: the kernel, the modules, libc and every port and
  package are rebuilt from this tree together, so an ABI (the native
  syscalls, the module `KernelApi` and its `#[repr(C)]` types in
  `modules/abi`, libgloss and the shared `toolchain/libmyos`) is changed the right way: widen the field,
  change the struct or the call. Never add a compatibility shim to keep
  old binaries working (an appended `_hi` field, a second call beside the
  old one). Bump `ABI_VERSION` (`modules/abi`) when the module ABI changes.
- **Bump `PORT_INTERFACE`** (the `port.env` of a library port: mlibc,
  libc++, GLib, GTK, ...) in the change that breaks what was built
  against it: a struct's layout, a constant, a macro or inline code in a
  header, a function's signature, a symbol that went, and for a libc a
  system call whose ABI changed under it. The library ports over it,
  LLVM and the Rust compiler are keyed on that number, not on its bytes
  nor on its upstream version: without the bump they stay as they were
  built, against the headers of before. What only adds or fixes (a new
  function, a fix in the C, a compatible upstream release) needs no
  bump, unless the two compilers, which keep the libc of their last
  build, must carry it. A bump of mlibc's rebuilds all of them, hours:
  say why in the commit. **Every change to a library port's directory or
  pins answers the question**, bump or no bump, by writing
  `scripts/port-interfaces` again (`scripts/ports.sh
  --record-interfaces`): CI's plan fails, and the ports over the library
  have no key, until that record matches the tree. A line that keeps its
  version is your claim that the change is compatible (`docs/ports.md`,
  "Cache keys").
- **Optional stays optional**: features off by default (like `linux_compat`)
  must not change a default build; gate their code with `cfg(feature)`.
- **No vendored upstream sources**: ports pin a version/revision (and
  sha256 for tarballs) in `versions.env` and are fetched into `target/`.
  myos changes to upstream code are `*.myos.patch` files or small compat
  headers in the port directory.
- **No new prebuilt binaries in the repo or the image** from third parties
  (e.g. Linux packages are downloaded at run time by `get-alpine`, never
  shipped).
- Keep docs current: update `README.md` / `docs/*.md` when behavior,
  limits, commands or CI change.
- Kernel limits (heap, fds, tasks, mmap windows) are documented in the
  relevant `docs/` page; change both together.
- **Pending work is a GitHub issue**, not a TODO file or a list in a doc:
  a follow-up, a known bug or a limit worth lifting that a change leaves
  open gets an issue (what and why, where in the code, a `bug` or
  `enhancement` label, "**Low priority.**" first when it is). Search the
  open issues before opening one, and point to it as `issue #N` from code
  comments and docs.
- Commits: one topic each, subject `area: what changed` (imperative or
  descriptive, no trailing period), body explaining why. One branch and one
  PR per change; never force-push a shared branch.

## License compliance

myos's own code is `MIT OR Apache-2.0` (`LICENSE-MIT`, `LICENSE-APACHE`).
External software keeps its own license, listed in `THIRD_PARTY_NOTICES.md`;
the copyleft license texts are in `licenses/` (`cargo run -- iso` copies
both into the ISO). **License compliance must be maintained whenever you
add, update or vendor anything external** (a port, a crate, a code snippet,
a data file, firmware, a downloaded binary):

- Check the upstream license before integrating, and that it permits what
  myos does with it (building, patching, and redistributing binaries inside
  the boot images). Prefer permissive licenses; flag copyleft (GPL, LGPL,
  MPL, ...) and anything unusual to the maintainer before adding it.
- **Update `THIRD_PARTY_NOTICES.md` in the same change** when you add,
  bump or remove a component (re-check the upstream license on every
  bump), and add the full text to `licenses/` for a new copyleft license.
- Copyleft components already ship in the images or as packages (git, lynx,
  GNU make, TinyCC, TinyX, the Mozilla CA bundle; see the notices file). Distributing their
  binaries requires the corresponding source: keep the pinned upstream
  source reference (`versions.env`) and every myos patch in the repo, so
  each image is reproducible from source.
- Keep upstream copyright and license notices intact in anything copied or
  patched; never strip headers. Code copied into the repo (even a small
  function) keeps its notice, gets a comment naming its origin and
  license, and is listed in `THIRD_PARTY_NOTICES.md`.
- Don't copy code from sources with unknown or incompatible licenses
  (including code of unclear origin), and don't relicense anything:
  myos patches and files derived from upstream stay under the upstream
  license, not myos's.
- Rust crate dependencies: check their license (and their dependencies')
  when adding one.
