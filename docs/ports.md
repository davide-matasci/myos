# Ports and packages: the descriptors

Every program the images carry, and every package that is built but not
shipped in them, has one `port.env` file in its directory: its
descriptor. The build, the initramfs packer, the CI registry and the CI
matrices all read these descriptors; there is no other list of ports and
no Cargo feature per port. Read this page when you add a port, move one
between the image and the packages, or change how one is built.

## Roles: where a directory lives

| Directory | Role |
|-----------|------|
| `ports/<name>/` | in every image (initramfs) |
| `user/<name>/`, `user/c/`, `user/std/`, `user/std-mlibc/` | the native userspace, in the image (`user/std-mlibc`: its test's program) |
| `toolchain/newlib/`, `toolchain/std/`, `toolchain/mlibc/`, `toolchain/libcxx/` | the toolchains (`docs/mlibc.md`); nothing of them is in the image |
| `packages/<name>/` | built and cached by CI, installed on a running system with `get-myos` (`docs/packages.md`) |

The role is the directory. **Moving `ports/foo` to `packages/foo` takes foo
out of the image, and moving it back puts it in**, with no other change.
CI builds and caches both roles the same way, and runs a job only for a
port the registry lacks (`scripts/ci-ports-plan.sh`).

## Adding a port

1. Create `ports/<name>/` (or `packages/<name>/`) with `versions.env`
   (pin + sha256), `fetch.sh`, a `build.sh` that writes
   `target/.myos-<name>-version` with the hash when done, patches as
   `*.myos.patch`, a `README.md`, and `port.env`. `ports/lua` is a good
   model.
2. Add `myos_<name>_version_hash` / `myos_<name>_is_current` to
   `scripts/myos-c-userspace-lib.sh` (copy an existing pair; dashes become
   underscores). The first hashes the port's inputs: its own files and,
   for every port it builds against, that port's outputs (`myos_dep_hash
   <dep>`, "Cache keys" below; `myos_sysroot_version_hash` for the Rust
   sysroot); the second checks that its outputs exist and match.
3. Add a boot test: `test.sh` in the port directory with
   `PORT_TEST=test.sh` (`docs/testing.md`), and `host.sh` with
   `PORT_HOST=host.sh` when the test needs a peer on the host. A
   package's test runs in the full mode, after the install.
4. Update `THIRD_PARTY_NOTICES.md` (see "License compliance" in
   `AGENTS.md`).

Nothing else changes: everything else is descriptor-driven.

### Patches and compat files

Patches (`*.myos.patch`) and compat files (`myos_compat.h`,
`myos_stubs.c`) are for what myos genuinely lacks: a kernel feature, a
declaration newlib's headers leave out, build glue. A function several
ports would stub belongs in the libc instead: in `toolchain/libmyos`
(`docs/mlibc.md`) when it is the kernel's interface, in libgloss
(`toolchain/newlib/libgloss/myos`) when it is newlib's alone. A
workaround for a gap that has since been filled is removed.

## The descriptor

`port.env` is sourced by the shell (`scripts/ports.sh`) and parsed line
by line in Rust (`src/ports.rs`). Its lines are `KEY=value` or
`KEY="value ..."`; `#` starts a comment. Every key has a default, so a
minimal port needs only `PORT_FILES`.

| Key | Default | Meaning |
|-----|---------|---------|
| `PORT_NAME` | the directory name | registry, stamp and matrix name |
| `PORT_KIND` | `port` | `port` (cross-built by a script), `user` (a Rust crate built by `kernel/build.rs`), `c` (the C smokes), `std` (the `std` demos), `toolchain` (newlib, the sysroot: built first, by CI jobs of their own) |
| `PORT_LIBC` | `newlib` | the C library to build against: `newlib` or `mlibc` (`docs/mlibc.md`) |
| `PORT_CORE` | `0` | `1` for what a boot needs |
| `PORT_DEPS` | | ports to build first (`vim` needs `ncurses`); build order only |
| `PORT_RDEPS` | | packages this one needs on the running system, which `get-myos` installs first (`docs/packages.md`) |
| `PORT_BUILD` | | the build script: a name in the port directory, or a repo-relative path with `/`. Empty: nothing to build |
| `PORT_STAMP` | `.myos-<name>-version` | the `target/` file the script writes its input hash to when done ("Cache keys" below) |
| `PORT_ARCH_JOBS` | `0` | `1` for a port too long to build in one CI job (below) |
| `PORT_TIMEOUT` | `45` | the CI ports job's limit for the port, in minutes; at most 360 |
| `PORT_OUTPUTS` | | what the script leaves under `target/` (what the registry caches); globs are allowed |
| `PORT_READY` | every output but the globs | the `target/` files whose presence means the port was built |
| `PORT_LIBRARY` | `0` | `1` for a library port: what is built against it takes its interface version, not its bytes, as its own key does of the library ports under it, so it ships no program ("Cache keys" below) |
| `PORT_INTERFACE` | `1` | a library port's version as what is built against it sees it: a number, bumped by hand in the change that breaks what was built against the version before ("Cache keys" below) |
| `PORT_INTERFACE_FILES` | | the headers a library port installs from outside its directory, repo-relative (mlibc's of `toolchain/libmyos`): part of what its version is stated for |
| `PORT_INTERFACE_LINES` | | a pattern (an ERE with no `*`, `?` or `[`), then files outside its directory: their lines that match give the library a public name (mlibc's: the `MYOS_PUBLIC` aliases of the shared C), and are part of what its version is stated for |
| `PORT_EXPORTS` | | the ports whose files a library port's stage holds for what compiles against it (GLib's holds zlib's header and archive): their interface versions follow its own in a key, and their sources are part of what its version is stated for |
| `PORT_LINK_PINS` | | the pins (prefixes of `versions.env` settings) of what the ports over a library port only link, never compile against (libsoup's TLS backend, glib-networking): no part of what its version is stated for |
| `PORT_PINNED` | `0` | `1` for a program too long to build for it to follow the libc's bytes (`llvm`, `rustc`): it takes the library ports it links by their interface versions, and its programs keep the libc of their last build until one is bumped ("Cache keys" below) |
| `PORT_FILES` | | what the image (or the package) gets, below |
| `PORT_TEST_FILES` | | what the tests module gets instead (`docs/testing.md`), same syntax |
| `PORT_BIN`, `PORT_WATCH`, `PORT_PREPARE` | | `user` only: the binary name, extra watched sources, a script run before the build (netd's patched smoltcp) |
| `PORT_TEST` | | the port's boot test script (`docs/testing.md`) |
| `PORT_HOST` | | the host's side of that test, run by the launcher on a `HOST <name> <args>` line |

`src/ports.rs` gives the finer points of each key.

Paths in `PORT_OUTPUTS`, `PORT_READY` and `PORT_FILES` are relative to
`target/` and expand per arch:

| Placeholder | x86_64 | aarch64 | riscv64 |
|-------------|--------|---------|---------|
| `{arch}` | `x86_64` | `aarch64` | `riscv64` |
| `{none}` | `x86_64-unknown-none` | `aarch64-unknown-none` | `riscv64-unknown-none` |
| `{myos}` | `x86_64-unknown-myos` | `aarch64-unknown-myos` | `riscv64-unknown-myos` |
| `{kernel}` | `x86_64-unknown-none` | `aarch64-unknown-none-softfloat` | `riscv64imac-unknown-none-elf` |

### `PORT_FILES`

Space-separated entries, `kind:source:destination`, the destination a
path in the image:

| Entry | Puts in the image |
|-------|-------------------|
| `bin:<target file>:<path>[,<alias>...]` | one ELF, mode 0755; the aliases are hard links (`oksh-{none}:bin/custom/sh,bin/sh`) |
| `data:<target file>:<path>` | a file the build produced (`cacert.pem:lib/cacert.pem`) |
| `file:<port dir file>:<path>` | a checked-in file of the port directory (`vimrc:lib/vim/vimrc`) |
| `manifest:<target file>:<dir>` | every `name:/path/to/elf` line of the manifest as `<dir>/<name>` (ubase) |
| `multicall:<elf>:<manifest>:<dir>` | the ELF once, every name of the manifest hard-linked to it (sbase, uutils coreutils) |
| `tree:<target dir>:<dir>` | a directory tree, keeping the host exec bits (without its dot files, `.la` and `.txt` files) |
| `source:<target dir>:<dir>` | a directory tree with every file in it: a source tree (`packages/myos-src`) |

A missing source file fails the build: the packer never silently leaves a
file out. The kernel embeds no program; every one, `init` included,
comes from the initramfs.

### Ports built an arch at a time

A port with `PORT_ARCH_JOBS=1` (`webkitgtk`, `llvm`, `rustc`) is built by CI as
`<name>:<arch>`, one job per arch, with `MYOS_<NAME>_ARCHES` set to that
arch (the name in capitals, `-` as `_`). Its script builds the arches
the variable lists (all by default) and writes a stamp per arch. The
registry caches each arch apart; `ci-registry.sh pull <name>` pulls the
three. A port that depends on it (`surf`) and that the registry lacks
while it lacks it too waits for those jobs in the plan's second stage
(`ports-after` in `ci-ports.yml`, "Cache keys" below), instead of
building it in its own job; so its arches are always in the first stage,
their key known or not. The exception is one built against another
(`rustc` against `llvm`'s libraries): its arches wait for the second
stage too, when the registry lacks the other's.

The keys of the two compilers (`myos_llvm_version_hash`,
`myos_rustc_version_hash`) leave their `test.sh` and `README.md` out:
neither is in what is built, and a rebuild is one to two hours an arch.

## Cache keys

The shell selects and sorts output paths in byte order. One Python 3
process per flavour (`scripts/outputs-hash.py`) hashes the files and
their paths in the registry's existing format. This saves starting a
checksum program and checking the ELF type in separate processes for
each of the thousands of files in a source package.

A port's **input hash** is its cache key: its stamp (`PORT_STAMP`, what
its build script writes when done and `myos_<name>_is_current` compares),
the tag of its artifact on GHCR (`scripts/ci-registry.sh`) and its package
version (`docs/packages.md`). `myos_<name>_version_hash` computes it from
the port's own sources (its directory, the build glue it uses) and, for
every port it builds against, that port's **output hash**
(`myos_dep_hash <dep>`): a hash of the files the dependency leaves under
`target/` (its `PORT_OUTPUTS`, by relative path and content, the stamps
left out). The dependency's sources are not in the key: a change to them
that leaves its outputs the same (a README, a test, a file it ships as it
is, a rebuild from the same sources, a change that only alters what the
dependency's binaries do, though that is rare) rebuilds the dependency
and nothing above it; one that changes its outputs changes its output
hash, and every port keyed on it rebuilds, as before. The dependency's
build must be reproducible for that: the toolchain gives the same bytes
for the same sources on the same machine (`llvm-ar` writes no timestamps),
and what differs between machines (another clang's code) is kept out of
the keys as below. The Rust sysroot, the kernels bundle and the Linux
layer are keyed by their sources alone (nothing builds against them
through `myos_dep_hash`).

Every key also carries the CI image's `Dockerfile` (`myos_hash`): the
ports are built by the image's compiler, so a change to the image
rebuilds them all once, on the pull request that makes it, instead of
each port when its own sources next change (issue #534, where a newer
clang surfaced a test's bug in an unrelated pull request). It is the
file's content, not the host's compiler, so a clone on another machine
still pulls what CI built.

A port built for both C libraries (zlib, pcre2, libressl, ncurses,
x11-libs, x11-xft) has its outputs in two **flavours**: the mlibc one is
what lies under `target/<name>-mlibc-<arch>/`, the newlib one the rest
(the newlib libraries, the smoke binaries). Its record carries each
flavour's hash beside the whole one, and an mlibc port keys itself on the
mlibc flavour alone (`myos_dep_hash <dep> mlibc`, an `outputs-mlibc:` line
in its key): a libgloss change rebuilds the dual ports, whose newlib
flavour changes, and nothing in the mlibc world, whose flavour is the same
bytes (CI #2371 rebuilt gtk3 and WebKitGTK for a resolver fix, #680). A
record made before the flavours were (the registry's artifacts of that
time) has none; a dependent then takes the whole hash, as before, so no
key changed when the flavours came, and the mlibc ports' keys move to the
flavour the first time their dual dependency is rebuilt. The mlibc flavour
must be reproducible for this: x11-libs's was not until xcb-proto's
byte-compiled Python module (`__pycache__`, timestamps inside) was taken
out of its stage.

What is built against a library port and must not follow its bytes takes
the port's **interface version** instead: `PORT_INTERFACE` in its
descriptor (1 for a port with no such line), a number bumped by hand.
`myos_dep_interface <dep>` puts it in a key as one line,
`interface:<dep>:<n>`, and nothing of what the dependency's build left
nor of its revision: the line is read from the tree alone, and is the
same before and after the dependency is built again, or moved to another
release of its upstream. `PORT_EXPORTS` names the ports whose files the
library's stage holds for what compiles against it (GLib's and the image
libraries' hold zlib's header and archive, GLib's PCRE2's): their lines
follow its own.

A number says nothing of what it was stated for, so that is written
down: `scripts/port-interfaces` has, per library port, its version and a
hash of the **sources of its interface** (`myos_interface_sources`: the
settings of its `versions.env`, every file of its directory but its
notes, tests and descriptor, the headers it installs from elsewhere in
the tree and the lines there that give it a public name,
`PORT_INTERFACE_FILES` and `PORT_INTERFACE_LINES`, and the same of the
ports it exports;
without the pins `PORT_LINK_PINS` names, of what the ports over it only
link: GIO's TLS backend, glib-networking, in libsoup's stage, which
WebKit links and never compiles against, issue #664). When those sources
change and the line does not, nobody has said whether what was built
against the version still fits, and nothing is reused on a guess:
`myos_dep_interface` leaves the keys over the port undefined (the ports
built against it are not current here and are not pulled), and
`scripts/test-port-keys.sh` fails in CI's plan job, before anything is
asked for by key, with what to do. The change then either bumps
`PORT_INTERFACE` (it breaks what was built against the port: "When to
bump" below) or does not, and in both cases writes the record again:

```sh
scripts/ports.sh --record-interfaces
```

A line whose hash changes and whose version does not is the claim that
the change is compatible, in the diff for a reviewer to see beside the
change it is about. A fix in the body of a function of
`toolchain/libmyos`, the C both libcs share, asks nothing; the headers
of that directory mlibc installs and the lines that export a name from
it (`MYOS_PUBLIC(name)`) are in mlibc's record, so a name that goes
asks.

A **library port** (`PORT_LIBRARY=1`: mlibc, libc++, SQLite, libedit,
GLib, the image, text and drawing libraries, GTK 3, libsoup, WebKitGTK)
keys itself so on every library port it is built against, and on the
bytes of the rest, as before: the mlibc flavour of a port built for both
libraries (zlib, the X libraries, LibreSSL), whose archives are bytes of
its own and which a stage may hold a copy of. A **program** (python, the
smokes, surf) keys itself on the whole hash of every port it links, the
libc first and every library under the ones it names. A static library
contains none of the libc: WebKit's archive refers to `malloc` and
`write` by name, and the libc's code is copied in only when a program is
linked. So a change to the libc that leaves its interface version alone
(a fix in `toolchain/libmyos`, a sysdep, a function or a header it
gains) rebuilds mlibc and libgloss and relinks the programs, minutes,
and no library over them: WebKitGTK's three jobs of hours stay in the
registry (#773, #893). The ports built for both libraries are rebuilt
with the libc, as before, and a library over one follows only if its
archives came out other bytes (its configure found the function the
libc gained).

A **pinned port** (`PORT_PINNED=1`: `llvm`, `rustc`) is a program that
takes the library ports it links, mlibc and libc++, by their interface
versions too. Its build is hours and compiles and links in one run, so
it does not follow the libc's bytes: the compilers keep the libc and
libc++ of their last build until one of those versions is bumped or
their own sources change (#893, #895). What else it links it follows by
its bytes: the Rust compiler LibreSSL and the llvm port's libraries. The
development tree the llvm package ships (`/lib/mlibc`: the headers,
`libc.a`, libc++) is no part of that build: the package takes it from
the outputs of mlibc and libc++ when it is packed (its `PORT_FILES`),
so a program compiled on myos is built against the libc of the system,
with the function it gained yesterday, by a compiler that was not built
again for it.

When a port built against interfaces is not current, or the registry
lacks it, and an interface version is why, both say so: the port's key
for the version before is the one on its stamp (`myos_stamp_holds`:
`llvm: what is built here was built for mlibc interface 1, and mlibc is
at interface 2: llvm is built again`) or one the registry has
(`scripts/ci-registry.sh`, in the plan and at a pull: `registry has
llvm:x86_64 as built for mlibc interface 1, ...`). Without such a line
the port's own sources, or the bytes of what it links, changed
(`myos_requirement_search`, which tries every combination of earlier
versions of the libraries the port is built against: a build two bumps
behind, of two libraries at once, is named with the versions it has).

**When to bump** a port's `PORT_INTERFACE` (in its `port.env`, in the
commit that makes the change, which says why):

- the change breaks what was compiled against the version before: a
  struct's layout, a constant or a macro that changed, inline code, a
  function's signature, a declaration or a symbol that went. For a libc
  also a system call whose arguments or structures changed under it:
  an archive compiled before the change must not be linked with the
  libc of after it;
- the pinned programs must carry the change: a fix the compilers
  themselves need in the libc they embed, a kernel change the libc of
  their last build does not work with;
- what is built against the port must take something else of it that
  changed: a tool of its build host's tree the others' builds run, a
  pkg-config file.

A bump rebuilds every library port and pinned port built against the
port, on every arch: for mlibc the library stack, WebKitGTK and both
compilers, hours. A version is one number for all that is built against
the port: it does not tell the one consumer that used the struct from
the others. What only adds or fixes needs none: a new function, a new
header, a fix in the C, a release of the upstream that keeps its ABI.
The keys do not tell a change that breaks from one that does not (they
took a hash of the headers and of the symbols' names before, and built
WebKitGTK again for every function the libc gained); a person says it,
and the record above makes sure the question was asked: no change to a
library port's sources gets through CI without an answer on a line of
`scripts/port-interfaces`. What it cannot see is a break that is in no
source of the port: a system call whose ABI the kernel changed under
the libc of the pinned compilers.

For that a library port ships no program: one it built would carry the
libc of its own build under a key that leaves the libc's bytes out. Its
programs are packages of their own, linked from its prefix (`glib-tools`
for GLib's `gio` and smoke, from the objects GLib's build leaves in
`lib/gio-tool`; `image-libs-smoke`, `cairo-pango-smoke`, `gtk3-smoke`,
`libsoup-smoke`; `webkitgtk-smoke` and surf for WebKit), and libc++'s
smoke is the mlibc smokes' (`user/c-mlibc`). `src/ports.rs` refuses a
`bin:`, `manifest:` or `multicall:` entry in a library port's files. The
programs a library's own build links into its prefix (`bin/`) stay
there, used by nothing.

The output hash is recorded beside the stamp, in
`target/.myos-<name>-outputs` (one per arch, `.myos-<name>-<arch>-outputs`,
for a port built an arch at a time), as `<input hash> <output hash>`, with
`newlib=<hash> mlibc=<hash>` after them for a dual port: the
registry push writes it (`myos_outputs_record`) and packs it with the
port, and puts the record on the artifact's manifest as the annotation
`org.myos.ci.outputs`, which a pull and the CI plan read, without a
download, into `target/.myos-dep-hash/<piece>` in the same form. A
dependent's hash looks there first, then at the stamp, then (a build run
by hand, no record yet) hashes the files, then asks the registry
(`ci-registry.sh`'s `myos_dep_hash_hook`). The registry's record comes
first so that a dependency rebuilt locally with another compiler than
CI's (its bytes differ) keeps its dependents' keys CI's, and the local
clone goes on pulling what CI built: **pull before building** after the
sources moved (`ci-registry.sh pull all`, AGENTS.md's fast setup). A
dependency whose outputs are neither current here nor known to the
registry leaves the key undefined: `myos_hash` gives a one-off
`unknown-...` value (and says why on stderr), which no stamp or tag ever
matches, so the port is not current, the registry lacks it, and the push
skips it; once the dependency is built or pulled the key is defined again.
`./scripts/ci-registry.sh outputs NAME` prints a port's output hash.

The CI plan (`scripts/ci-ports-plan.sh`, `ci-registry.sh plan`) walks the
ports in build order: a hit's annotation serves the hashes of the ports
after it; a port whose dependency the registry lacks has no defined key
yet. So the plan has two stages. The first (the `plan` job) starts a job
for each port the registry lacks under a key it can compute, the changed
port itself. Once those have pushed, the second (`replan`,
`ci-ports-plan.sh after`) asks again with their annotations in hand: a
port over a changed one whose outputs came out the same is a hit and gets
no job at all, and the ones still lacking get theirs (`ports-after`). A
change to a port many others build against, its outputs unchanged, is
then one job, not one per dependent each rebuilding it. The arches of a
port built an arch at a time are in the first stage whatever their key
(above), and a port of the second stage over another of that stage
builds it in its own job, as any job does for a dependency the registry
lacks, then asks the registry again for its own port: with the
dependency's outputs unchanged it is a hit, and the job ends with a
pull. A port job (`scripts/ci-build-port.sh`)
pulls or builds every port its port builds against, transitively, in
build order (`scripts/ports.sh --deps`), each before the next is keyed on
it, and a dependency it built that another job pushed first is replaced
here by that job's artifact: a build is not always the same bytes twice
(libxcb's generated code, for one), the jobs run in parallel, and what
every job keys on must be the registry's outputs, else the same sources
get a key per job and nothing finds anything. The push
(`ci-registry.sh push`) asks for the tag before the pack and again
before the upload, and reads the tag's record back after it: a registry
has no "put if absent", and when the record is another build's, that
push landed last, and the job is told the port was `already present`.
The build job's pulls
(`scripts/ci-build-pull-and-kernels.sh`) run once every port job is done,
in parallel, each port's hash finding its dependencies' records through
the registry when their pulls have not landed yet. tcc installs `libtcc1.a` into newlib's
tree (its own output, in the kernels hash): newlib's output hash leaves it
out. Every key names the scheme (`keys=outputs-2` in `myos_hash`): a
change to how keys are computed rebuilds everything once. A change to
how some ports' keys are computed, their builds the same, need not:
`scripts/registry-keys-before` lists `<port> <key> <key before>`, and
`ci-registry.sh` asks the registry for a port's pieces under both keys
(a pull from the key before writes the new one in the port's stamps).
The interface versions came so, with no port built again; a line is dead
once its port's key moves on.

**A pull request's run reads the registry and writes nothing to it**: its
jobs run the pull request's own scripts, and a token that pushes could
put anything under the key master's next build pulls (`ci.yml` gives
them `packages: read`; the pushes are those of a push to master, the
daily run and a dispatch of master). What such a run builds goes from
job to job as workflow artifacts instead, the run's store: a push writes
the tarball it would have sent, and the output hash beside it, into
`MYOS_CI_STORE_OUT`, the job uploads that directory (`ci-store-*`), and
every later job of the run (the second stage's plan and its port jobs,
the build job) downloads them all into `MYOS_CI_STORE`, where
`ci-registry.sh` looks when the registry has nothing: the plan, the
pulls and the dependents' keys go on as if the port had been pushed. Two
jobs that each built the same missing dependency leave two files, named
by their output hashes, and every job takes the first by name. Nothing
outlives the run: a port the pull request changes is built again at each
push to it, and once more by master's run after the merge, which is the
build the registry keeps.

## What reads the descriptors

`build.rs` runs the build script of every image port that lacks one of
its `PORT_READY` files, `kernel/build.rs` builds the `user` ports, and
`src/initramfs.rs` packs the `PORT_FILES`. On the shell side,
`scripts/ports.sh` (`--list`, `--build-list`, `--matrix`, ..., or
`myos_port_load NAME` as a library) serves the CI registry, the CI jobs
and the `ci-ports.yml` matrix.

## The userspace ISA

Ports compile for the arch's bare target (`<arch>-unknown-none`) through
newlib's tool wrappers, `myos_write_cross_cc` or `myos_mlibc_cflags`,
which add the userspace's ISA (`myos_arch_cflags` in
`scripts/myos-c-userspace-lib.sh`):

| Arch | ISA | Float ABI |
|------|-----|-----------|
| x86_64 | clang's default | hard float, SSE2 |
| aarch64 | clang's default | hard float, NEON |
| riscv64 | `-march=rv64gc -mabi=lp64d` (`MYOS_RISCV64_ISA`) | hard float, as on Linux |

clang's default for a bare riscv64 triple is soft float, so a compile
that bypasses the wrappers fails to link with the rest. The `std`
programs' Rust targets (`targets/*-unknown-myos.json`) and the `no_std`
programs' hard-float bare targets (`kernel/build.rs`) match. The kernel
and its modules stay soft-float (`aarch64-unknown-none-softfloat`,
`riscv64imac-unknown-none-elf`): they never touch the FP registers, and
the kernel switches every user task's.
