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
   model. The script sources `scripts/myos-c-userspace-lib.sh` before
   it changes directory or builds anything: that is where its build
   is taken in hand ("Requirement records" below). It
   runs its linker by name (`ld.lld`, cargo's of a myos target, or
   clang's own with `-fuse-ld=lld`), or through `myos_watched_linker`
   when by a path.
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
| `PORT_LINK_OUTPUTS` | | the outputs the ports over it only link, never compile against (libsoup's TLS backend): left out of its compile flavour ("Cache keys" below) |
| `PORT_LIBRARY` | `0` | `1` for a library port: its key takes its dependencies' compile flavours (what it compiles against, the libc's headers and symbols), so it ships no program ("Cache keys" below) |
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

The key function of such a port starts with
`_myos_hash_arches="${MYOS_<NAME>_ARCHES:-}"`: the arches the key is
asked for. Over another port built an arch at a time, an arch of that
one whose outputs are not known is then left out of the key when it is
not one of those arches, where it would leave any other key undefined
(`myos_dep_hash`). So `MYOS_RUSTC_ARCHES=x86_64` over an LLVM built for
x86_64 alone has a key, is current once built, and has a record that is
asked when its LLVM changes; with every arch of the port under it known,
the key is the one every arch has, CI's.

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
changes every key once, on the pull request that makes it (issue #534,
where a newer clang surfaced a test's bug in an unrelated pull request).
It is the file's content, not the host's compiler, so a clone on another
machine still pulls what CI built. A key that changed is asked of the
port's requirement record before anything is built (below), and the
image is the tools of a build, not something a built port requires: a
port whose own sources and dependencies are what they were is reused
under its new key, and compiled by the new image when one of them next
changes. The ports that hold a program of the build machine among their
outputs (a `<name>-host/` tool) are compiled again: that program runs on
the image.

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

Every port has a **compile flavour** too, its interface: what a port over
it compiles against, as opposed to what a program links. It takes a
static library or an object (`.a`, `.o`) by the names and kinds of the
symbols it defines (`nm`), not its bytes; leaves out the programs among
the outputs (an ELF executable, but a build host's tools under a
`<name>-host/` tree, which the dependents' builds run) and what
`PORT_LINK_OUTPUTS` names (libsoup's TLS backend, glib-networking over
LibreSSL, which WebKit links and never compiles against: issue #664);
and takes the rest, the headers, the pkg-config files and the data, by
content. Its record carries `compile=<hash>`.

A **library port** (`PORT_LIBRARY=1`: mlibc, libc++, SQLite, libedit,
GLib, the image, text and drawing libraries, GTK 3, libsoup, WebKitGTK)
keys itself on the compile flavour of every port it compiles against
(`myos_dep_hash <dep> compile`; the `mlibc` flavour of a port built for
both libraries, whose archives are bytes of its own), a **program**
(python, the smokes, surf) on the whole hash of every port it links, the
libc first. A static library contains none of the libc: WebKit's archive
refers to `malloc` and `write` by name, and the libc's code is copied in
only when a program is linked. So a change to the libc's C that leaves
its headers and its symbols the same (a fix in `toolchain/libmyos`, a
sysdep) rebuilds mlibc and libgloss and relinks the programs, minutes,
and no library over them: before, it rebuilt every port over the libc,
WebKitGTK's three jobs of hours among them, for an archive that came out
the same (#773). A header change, or a function the libc gains, still
changes the key of everything over it, as a header can carry a struct's
layout or inline code: whether a port with a changed key is compiled
again is then its requirement record's answer, declaration by
declaration ("Requirement records" below).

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
`newlib=<hash> mlibc=<hash>` after them for a dual port and
`compile=<hash>` for every port: the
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
change to how keys are computed rebuilds everything once (`outputs-2`:
the compile flavours of the library ports).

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
by their output hashes, and every job takes the first by name. A port
one job built over the other of the two is then under a key the run does
not ask for (an arch of WebKitGTK, built in the first stage over its own
build of glib): its tarball has the half of its key that is its own
beside it (`….own`), and the job that needs it at the run's key takes it
as a candidate and asks its record ("Requirement records" below), in
place of building it again. Nothing
outlives the run: a port the pull request changes is built again at each
push to it, and once more by master's run after the merge, which is the
build the registry keeps. A port the pull request does not change, over
one it does, is not: its job takes master's last build from the registry
and asks its record (below).

## Requirement records

A key says that something a port is built from changed, not that the
port has to be built again. A libc that gained a function changed for
every port over it and breaks none; one with a fix in a function changed
what the programs over it link and nothing they were compiled against.
So every port (every piece: one per arch of a port built an arch at a
time) keeps a **requirement record** beside its outputs,
`target/.myos-<name>[-<arch>]-requires`: what its build took of each
port its key names, one dependency at a time. `scripts/requires.py`
writes and checks it; nothing in it is of one port, and no descriptor
field turns it on.

No build script says a word of it. A port's build script sources
`scripts/myos-c-userspace-lib.sh`, whose last line (`myos_port_hook`)
finds the port the running script is the build script of (the
descriptors' `PORT_BUILD`) and takes its build in hand there, before the
script's own `if myos_<name>_is_current` test. So the scripts are what
they were before there were records, and so are the keys: a build that
the registry had before records is the build of the same key now, and
nothing was built again for them to come. (A script that a port's own
script ends in with `exec`, `user/c-mlibc/build.sh` into the script that
is the `c-smokes` port's too, is that port's build, taken in hand once.
The ports whose key names no port under them, the Rust sysroot and
`std-hello`, source `toolchain/std/lib.sh` alone and are built when
their key changes, as they were.)

For a port that is not current, the hook asks the record of the
build that is under `target/` whether the ports under it, as they are
now, still supply what that build required. The answer is printed with
the requirement that decided it (and written to the job's summary in
CI), the same on every machine:

| Answer | When | What is done |
|--------|------|--------------|
| `reuse` | every requirement holds, and nothing the port links or ships changed | the stamp becomes the key of now |
| `relink` | every compile requirement holds; an archive, object or shared object one of its programs links changed | those programs are linked again from the kept objects, stripped as they were, and put in place; the reason names the files that changed |
| `repackage` | every compile requirement holds; a file it ships as a dependency's (the libc's headers in the llvm app) changed, or is no longer among its outputs | those files are copied again, new ones added, gone ones removed, missing ones put back; the reason names them |
| `recompile` | a requirement no longer holds, the port's own sources changed, or there is no record | the build script runs as it always did |

After the first three the port is current and its record is of the
dependencies as they are now; when its outputs did not change (`reuse`),
neither does its output hash, and nothing over it has another key. A
port is never reused without its record, with an output missing, or
with a requirement that fails: the answer is then `recompile`. So it is
for a port whose stamp was taken away (`rm target/.myos-<name>-version`
asks for a build, as it always did). One that is current by its stamp
while its script's own test says no (tcc's looks into its programs) is
built by its script, from the sources and the ports its record is of.
And a record is of the build its stamp names (the record's `key`, the
build's, then the key of each time the build was found to serve): where
the stamp holds another key, the script built again with nothing
watching (on myos, or a script that does not source the library), and
the answer is `recompile`.

A key has two halves for this (`myos_hash`): the lines of the ports it
is built against (`myos_dep_hash`'s `outputs[-<flavour>]:<piece>:<hash>`)
and the rest, its **own** half, a hash of the port's sources and build
glue, without the `Dockerfile` and the same wherever the checkout is
(`myos_key_lines`, `myos_key_own`). A record is of one own half; it is
asked only what the lines' ports supply.

### What a record holds

The build that `recompile` asks for is the same script, run again as a
child of itself with its compiles and links watched
(`target/.myos-build/<name>/`, gone when it ends):

- **The headers its compiles read**: the clang a watched build finds
  first in `PATH` is the watch's (`scripts/requires-cc.py`, under every
  name clang has in `PATH`: `clang`, `clang++`, `clang-20`), by a link
  into a directory that stands for the real one's
  (`target/.myos-build/cc/`: every other file of that directory by a
  link to it, and what is beside the directory too), so that a build
  which looks for `llvm-ar` beside its compiler, or for `../lib`, finds
  what it found. It runs the
  real one, which says which headers it opened and what it ran
  (`CC_PRINT_HEADERS`, `CC_PRINT_OPTIONS`), and keeps what the compile
  read **while it is there**: the source (also one given on standard
  input, `clang -x c -`), a hard link of every header under the
  checkout, and the hash of the object it made. A configure script's
  probe, written over by the next one and deleted when it has answered,
  a CMake or meson check, a build tree the script removes when it ends:
  all are read from what was kept, when the record is written. A header
  of a dependency is recorded as its **declarations** (`h` lines): the
  file cut into top-level declarations, each with the preprocessor
  conditions it stands under, hashed, and with the names it declares
  (hashed too: a struct's tag, a function, a typedef, a macro, an
  enumerator, and the tags and enumerators inside a struct's body,
  which C declares for the whole file: `struct header` in
  `struct packet { struct header { int len; } h; };` is used without a
  word of `packet`). A header of a port the key does not name (a library under
  one it does) is recorded the same way.
- **The names its build named** (`names`: a Bloom filter, so a name in a
  hundred is taken for named and costs a build): every identifier in
  **the build's own files**, which are the sources it compiled, the
  headers of its own that they read (a `config.h` its configure wrote),
  the macros its flags define and the headers it installs. Not the
  identifiers of the dependency's headers: those are the dependency's
  declarations, asked one by one when they change.

Later a header the build read may change, and the record is asked
**which declarations changed and whether the build uses them**:

- A declaration or macro that was added, changed or removed is known by
  the names it declares, before and after. It **reaches** the build when
  one of the build's own files names one of them (the struct a source
  takes the size of, the function it calls, the macro it tests, also in
  an `#ifndef` with a fallback of its own); when a declaration of a
  header the build read names it and declares a name the build names (a
  struct that holds the changed one, an inline function that uses the
  changed macro: followed from declaration to declaration, through every
  header read, whichever port it is of); when a preprocessor condition
  or directive of a header read names it (`#if DEP_WIDE`: what the
  compiler reads next may differ); or when a `##` in what the build read
  could make its name. The answer names the declaration and the path it
  reached the build by.
- So a struct that changes beside the one a source uses, in the same
  header, a prototype nobody calls, a macro nobody tests and a version
  number no source names change nothing for that port; the same change
  compiles the port beside it that does use them. An **added**
  declaration is held to the same test: one that declares, or declares
  again, a name the build names may change what was there
  (`struct __attribute__((packed)) item;` before the struct's
  definition, an overload a call now takes, a macro that now expands in
  a source), and fails; `struct item;` alone does not. The names a
  declaration declares are read from its words, never fewer than it does
  (`declares()` in the script): the type of what it returns and of its
  parameters are not among them, a macro after its parameter list is.
- What is more than itself to the lines after it is not asked by name:
  an added or changed `#include`, `#undef`, `#pragma` or `#error`, a
  template, a `_Pragma`, a `using`, an `asm` label, an operator declared
  outside a class, a conditional that no longer pairs with what was
  there (an `#if` put around declarations that were read: the compiler
  may no longer read them). Each fails the requirement as it is. So
  does a **definition** that every compile reading the header makes its
  own, named there or not: a variable that is defined (a C++ object is
  constructed when the program starts), a function with its body that
  is neither `static` nor `inline`, or that an attribute keeps or runs
  whatever names it (`constructor`, `used`, `alias`), an `extern inline`
  (`makes()` in the script; an inline
  function said by a macro, as mlibc's and newlib's are, reads as one).
  One that came, changed or went fails (the objects still hold what
  the header no longer defines, and the port that defines it now is
  linked with them), and one that names a declaration that changed
  takes the change to every port that read it.
- A header that was not there and is named as one the build read, or
  that a file the build read asks for with `__has_include`, fails too
  (`n`, `i` lines).
- Where the watch could **not keep** what a compile read (a file it
  could not read or link; a compile by a clang run by its path, or by
  one that is not in `PATH`, whose source is gone when the build ends),
  nothing says what the build named, and the record says so (`i *`, and
  in the line the build prints): every name counts as named and every
  header as asked for.
- **The symbols its archives leave undefined**, by every archive of a
  dependency that defines each (`s` lines), of the same machine (a
  port's archives are of every arch, each over its own arch's libc; and
  of a port built against both libcs, of each libc, with nothing to say
  which archive is linked with which: a symbol newlib still defines does
  not stand in for one mlibc lost, nor does the port's own archive for
  newlib that defines what newlib lacks): a function that goes fails the
  requirement even where its declaration stays, and for the arch and
  the libc it went from. An archive of its
  own that holds a dependency's objects (two archives made one, x11-dev's
  `libX11.a`: a member that is a member of theirs, byte for byte) holds
  them as they were, so that archive of the dependency is required whole
  (`e` lines).
- **The dependency's other files** (the pkg-config files, the
  cross-compiler wrappers with their flags, the data): no compile or
  link says it read one, so they are watched themselves, from before
  the build starts until it ends (`requires.py opens`: inotify, an open
  of the file by whichever process and name, a run of a script
  included). The ones the build **opened** are required whole (`f`
  lines), with the ones a build before it in the same tree opened (a
  configuration is not read twice); the others only have to be there
  (`g`). A `.pc` file whose version changed, of a library the port never
  asked pkg-config about, changes nothing for it. All of them are
  required whole where the watch could not be set (no inotify, more
  files than it may watch) or lost an open, and a symbolic link is,
  which is read without one. Not the dependency's programs, nor a build
  host's tools under `<name>-host/`: a tool that changed did not change
  what was built with it.
- **Its links** (`r`, `a`, `x`, `l` lines): the linker a build finds
  first in `PATH` is the watch's (`scripts/requires.py link`), and so is
  the one clang runs for a link of its own (`-fuse-ld=lld`: the watch is
  first in `COMPILER_PATH`, where clang looks before it looks beside
  itself). It runs the real one (for a clang, the one beside it), asks it which files it read (lld's
  `--dependency-file`) and keeps the arguments and those files. When the
  build ends, every program among the outputs is matched to the link
  that made it, and the link is run again: it is kept in the record only
  when that gives the installed file byte for byte, as it is or after
  the strip that is found to (`llvm-strip`, the cross `strip`, with
  which flag). So a link in a record is one that was seen to reproduce
  the program. The objects and archives of the port's own that the link
  read go to the **store**, `target/.myos-<name>[-<arch>]-relink`, named
  by their hash; a dependency's are named by path and hash, and are what
  a `relink` takes anew. A file the link read in a directory of the
  build's own that is, byte for byte, a dependency's archive or object
  (TinyX stages the X libraries and zlib so) is the dependency's: the
  link is run again with theirs. One that holds a dependency's objects
  without being its file (their archive made anew, an object taken out
  of it) holds them as they were, and that archive of the dependency is
  required whole (`e`), as for an archive among the outputs.
- **Its copies** (`c`, `d`, `t` lines): an output that is, byte for byte
  and under the same name, a file of a dependency was copied from it; a
  directory of a dependency that is wholly so mirrored is recorded as a
  tree, so that a file it gains is shipped too. Where several of their
  files are that same file (a header that is the same for every arch),
  the copy is taken to be of the one whose path is most like its own,
  and the others are recorded beside it: they have to stay the same
  file, or nothing says which one to copy. A copy is made again when its
  file changed and the compiles' requirements hold, and put back when it
  is gone or no longer that file while the dependency's is what it was
  (a port is not current with a file it ships missing); one that is an
  "other file" above is required as it was, like any. Every other file
  the build made has to be there too (`m` lines: a program, a header or
  an archive of its own, a data file), or the answer is `recompile`: a
  port with a file missing is not the one the record is of, whatever
  its script's own test looks at (LLVM's looks at `bin/llvm` alone).
- **`image`**, the hash of the `Dockerfile`, only where the outputs hold
  a program of the build machine.

A record is of every compile whose object may still be in the port's
build tree, not of the last build's alone. A script that builds in a
tree it keeps (ninja, cargo) compiles what changed, and the log is of
those compiles: so before a port is built again, what its record
requires of headers and other files is set aside
(`target/.myos-<piece>-requires.before`) and the new record requires it
too; the log of a build that failed stays for the next one the same
way. A port that was built here with no record (before there were
records, by a build nothing watched, or with a record of another
format) has every header of the ports under it required as it is (`H`),
while it is built in that tree: nothing says what its objects read.

All of that ends with the first build that **started from nothing**,
which the record sees for itself (`from_nothing()` in the script; no
script says where it builds): every directory its compiles wrote to,
and every one its links read a file of the port's own from, was made
after the build began (the file system says when: `statx`), and every
object in what it made, in the archives among its outputs and in what
its links read, is one of its own compiles' (by the hashes kept as each
was compiled), so that an object of an earlier build is found whatever
put it there, an archiver nothing watches included. Then nothing an
earlier build compiled or configured is in what this one made, its
record is of itself alone, and the build prints so. LLVM's script
removes its tree and WebKitGTK's starts clean: a port with a cache from
before there were records is reused from its next build on, as one CI
built. It stays a build in a kept tree, with what was set aside, where
any of this cannot be seen: a compile the watch did not run (another
compiler, a clang by its path), a program among the outputs whose link
was not seen or that is the build machine's, an object that was
changed after its compile (`objcopy`), a file system that does not say
when a directory was made, and sources read from an older directory
that the objects' own directory is under (a configuration kept beside
them). What it does not see is a file other than an object that an
earlier build generated in a directory no compile of this build wrote
under (a configuration kept in a source tree whose objects are built in
a directory made anew beside it): no port builds so. The registry's
build, pulled where the port was never built, is followed by a build
from nothing too, as before.

A requirement is conservative where the watch cannot see. A name counts
as used wherever a file of the build's own spells it: in a branch the
preprocessor skipped, in a comment's neighbour of the same spelling, as
a field of another struct (names are not scoped). A declaration is
followed to the ones that name it by its words, not by what the
compiler made of them. A port none of
whose headers were logged for a dependency (a Rust program, a port that
only stages another's files, or a compiler that is not clang, such as
tcc building its own runtime) takes all that dependency's headers as
they are (`H`). A compile that the environment does not reach
(`env -i`), or that is not clang's driver (bindgen), logs nothing, and
is covered only where none of a port's compiles logged. A program no
kept link
reproduces (linked by a path the watch is not in, or changed after its
link by something that is not a strip, as mlibc's `libc.so` is when
meson installs it without its build's run path) is recorded as such (`o`), with a
digest of everything linkable of each dependency (`k`): any change to
those compiles the port again. A build script that must run a linker by
its path names it through `myos_watched_linker` (rustc's, for the Rust
compiler it builds). The record says how many programs can be linked
again, and names the ones that cannot, each with why (no link of it was
seen; a file its link read was written again before the build ended; the
link does not run again, or makes another file), when it is written. A link is
run again by the linker of its name in `PATH`. A link run
again has to read the files the record says it read: one that now finds
a library elsewhere (a new one earlier in its search path) is
`recompile`. No record is written of a build over a port none of whose
outputs is there, and none speaks for one.

What a record does not see: an object of a dependency inside one of the
port's own objects (a relocatable link, `ld -r`; no port makes one of
another's); a source that was compiled, written again under its name and
compiled again, of which only the last is read (one that is gone is
seen to be gone); a file is a copy by its content and name, not by having been
seen copied, so a header or an archive of the port's own that is,
byte for byte and under the same name, a dependency's is taken for a
copy of it and follows it (any other such file is required as it was);
a macro in an added declaration that expands to a pragma, or a macro
said by itself (`DECLARE(x);`) that defines a variable (it reads as a
prototype, and so does a C++ object constructed from names, `T x(y);`);
a use of a declaration by a compile nothing watched (another compiler)
in a port whose watched compiles read the same header and do not name
it; a new library
of a name a program links, where its link would now find it first, while
the one it read is unchanged (the program is the one that was built,
not the one a build would make); a Rust program's use of the libc is through the `std`
port's own declarations, which no header check reads (they change with
the sysroot, which is in the port's own half). The Rust sysroot, the
kernels and the Linux layer keep no record: they are keyed by their
sources alone.

### In the registry

A record is packed with its port's outputs (`myos_port_outputs` lists
it; it is not in the output hash). A push of a port also sets the tag
`req-<own half>` on its artifact, the **last build from these sources**
whatever its dependencies were, and pushes the store as an artifact of
its own, `relink-<the key the build ran at>`: large, and read only when
a program is linked again.

Where a port is not current and no build from its sources is under
`target/` (a CI job, a fresh clone), its build script takes that last
build (`ci-registry.sh pull-candidate`) and asks its record, and fetches
the store only when the answer needs a link (`pull-store`); no candidate,
or no store when one is needed, is `recompile`. The candidate takes the
place of what is there of the port, not a place beside it. A plain pull
(`ci-registry.sh pull`) never takes a candidate: what it leaves under
`target/` is current or absent, and only a build script decides more
(the record it leaves is the artifact's own, or none). With
`MYOS_CI_REGISTRY_PULL=0` a build script asks the registry nothing: for
a build with no network, where each port that is not current would wait
for it.
So in CI a change to the libc starts the jobs of the ports over it as
before (their keys changed), and each ends in a pull, a check and, for a
program, a link, in place of a build; a pull request's jobs read
master's candidates and stores and push nothing, as with the rest of the
registry. A candidate a job of the same run left in the run's store
(above) is taken before the registry's, being built over dependencies
nearer to the job's; the objects of its links are in no store, so it is
reused or repackaged, and compiled where a program would have to be
linked again.

`scripts/test-requires.sh` (the `requires` job of `ci.yml`) tests all of
it: the header rules and the record's answers on small trees
(`scripts/requires-test.py`), then a checkout of its own whose ports have
build scripts as the real ones, changed case by case: an addition to a
library's header that nobody uses, a fix in its C, a struct one
dependent compiles against (and the ones that read it and do not), a
new header a dependent ships, the CI image, a function removed, a macro
only a source tests, a shipped file that is gone, one arch of a port
over one arch of another, a port a probe configures (a macro only the
probe tested, a pkg-config file it opened and a data file it did not),
a port left by a build with no record (in a tree made anew, and in one
it keeps), a build fetched from the registry, an oras that fails its
checksum, a build that fails, a port built in a tree it keeps.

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
