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
| `PORT_LINK_OUTPUTS` | | the outputs the ports over it only link, never compile against (libsoup's TLS backend): left out of its compile flavour ("Cache keys" below) |
| `PORT_LIBRARY` | `0` | `1` for a library port: its key takes its dependencies' compile flavours (what it compiles against, the libc's headers and symbols), so it ships no program ("Cache keys" below) |
| `PORT_REQUIRES` | `0` | `1` for a port whose build keeps a record of what it required of the ports under it, and is reused, not built again, while they still supply it ("Requirement records" below) |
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

A port with `PORT_ARCH_JOBS=1` (`webkitgtk`, `llvm-libs`, `llvm`, `rustc`)
is built by CI as `<name>:<arch>`, one job per arch, with `MYOS_<NAME>_ARCHES` set to that
arch (the name in capitals, `-` as `_`). Its script builds the arches
the variable lists (all by default) and writes a stamp per arch. The
registry caches each arch apart; `ci-registry.sh pull <name>` pulls the
three. A port that depends on it (`surf`) and that the registry lacks
while it lacks it too waits for those jobs in the plan's second stage
(`ports-after` in `ci-ports.yml`, "Cache keys" below), instead of
building it in its own job; so its arches are always in the first stage,
their key known or not. The exception is one built against another
(`rustc` against `llvm-libs`'s libraries, `llvm` linked from them): its
arches wait for the second stage too, when the registry lacks the
other's.

LLVM's compiler is two ports, so that its compiling and its linking are
cached apart. `llvm-libs` (`PORT_LIBRARY=1`) is the hours: LLVM, clang
and lld compiled against mlibc's and libc++'s headers, kept as LLVM's
own libraries and headers (`dev/`, what `rustc` and `llvm-dev` take),
clang's headers, and the objects and libraries the compiler's program is
linked from, with the words of that link in their order (`link/`).
`llvm` is the minutes: the program linked from those against mlibc and
libc++ as they are now, and the development tree the package ships
(`/lib/mlibc`), copied from the two. A fix in the C library relinks and
repackages `llvm` and compiles nothing; a change to its headers compiles
`llvm-libs` again only when it is to what that build read of them
("Requirement records" below).

The keys of the compilers (`myos_llvm_libs_version_hash`,
`myos_llvm_version_hash`, `myos_rustc_version_hash`) leave their
`test.sh` and `README.md` out: neither is in what is built, and a
rebuild is one to two hours an arch.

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
still pulls what CI built. The two ports that keep a requirement record
are the exception: what an image change does to them is said there.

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
the same (#773). A header change still rebuilds everything over it, as a
header can carry a struct's layout or inline code; a function the libc
gains changes its symbols, so a dependent whose configure probes for it
by linking is rebuilt too. All but the ports whose build is hours, which
ask first whether the change is to anything they were built against
("Requirement records" below).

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
by their output hashes, and every job takes the first by name. Nothing
outlives the run: a port the pull request changes is built again at each
push to it, and once more by master's run after the merge, which is the
build the registry keeps.

## Requirement records

A key says that something a port is built from changed, not that the
port has to be built again. mlibc gaining a function changes its headers
and its symbols, so its compile flavour, so the key of every library
over it; and nothing compiled before the function was there needs it.
For most ports the answer is to build again, minutes. For the two whose
build is hours an arch, WebKitGTK and LLVM's libraries
(`PORT_REQUIRES=1`), the build keeps a **requirement record** beside its
outputs, `target/.myos-<name>[-<arch>]-requires`, and a later run asks
the record before it builds (`myos_requires_*` in
`scripts/myos-c-userspace-lib.sh`, `scripts/requires.py`).

**What a build requires** is recorded when it ends, per port it builds
against, from what the build itself did:

| Line | What | Still supplied when |
|------|------|---------------------|
| `h <port> <header> ...` | a header a compile read (clang's `CC_PRINT_HEADERS` log: every compile of the build appends the files it opens, whatever build system ran it), as the list of its declarations | every declaration it had is there, unchanged, in order and under the same `#if`s, and what was added between them cannot change them (below) |
| `i <name>` | a header that one the build read asks for with `__has_include`, there or not | no header of that name has appeared: the one that asks would declare something else |
| `n <port> <header>` | a header it did not read, named as one it read or as one of the `i` lines | (it is not new: a header that *is* new and named as one the build read may be found in its place, and fails the check) |
| `s <port> <archive> <symbols>` | the symbols its archives leave undefined that the archive defines | the archive defines them all |
| `f <port> <file> <hash>` | every other file of the port (a pkg-config file, data), whole, a checkout's path in it cut | the same bytes |
| `line <port> <key line>` | the port's line in the key the record was last found good for | (says which ports changed, for the report) |
| `own <hash>` | the port's own half of its key: its sources, pins and scripts, the build glue | the same hash: its own sources never changed under a record |

Not in it: the bytes of a dependency's archives (a library is not
linked here: the programs over it are, and they are keyed on those
bytes), what `PORT_LINK_OUTPUTS` names, a dependency's programs, and the
tools a dependency builds for the build host (`<name>-host/`: GLib's
code generators). A tool is how the build was made, not what the
artifact needs to go on working: a change to one rebuilds nothing by
itself. So with the CI image: its `Dockerfile` is in the key of such a
port as of every other, and not in the record's `own` half. A change to
the image alone makes the port not current, its record is asked, and
nothing in it has changed: it is reused under the new key, where every
other port is built again (issue #534). A newer compiler in the image
thus reaches these two when they are next built for another reason,
not on the pull request that brings it.

**A header is compared by its declarations.** `requires.py` cuts it into
chunks, a preprocessor directive or a declaration at file scope (to its
`;`, or the `}` of a function's body), each with the conditionals it
stands under. The header a build read is still supplied when its chunks
are all in the new one, in order, and every chunk added is one that
cannot act on the others:

- a declaration (a function, a type, a variable, an inline function) or
  a conditional around added chunks: nothing that was compiled refers to
  it;
- a `#define` of a name the build had not seen. The record holds the
  names in every header the build read and in the port's own installed
  headers (a Bloom filter: a name it never saw is taken for seen about
  once in a hundred, which costs a rebuild and never a wrong reuse); a
  macro of one of those would now expand in a header that is compiled
  into the port, into the port under it and into the ports over it, and
  they would no longer agree.

Anything else added is a change: another directive (`#include`,
`#undef`, `#pragma`), a namespace or linkage brace, a template (it may
specialize one that was used), tokens with no end of their own. So is
any chunk that is gone, moved, or different by a token: a struct with
another field, another value of a macro, another body of an inline
function. Comments and spacing are not tokens.

**Reuse.** A port's build script, finding the port not current, calls
`myos_requires_revalidate <piece>` before anything else. Its record is
checked whole against the files under `target/` (the ports it builds
against are built or pulled first), whatever their key lines say. When
every requirement holds, the record's lines and the stamp are set to
the key of now, the script has nothing to do, and the outputs are the
same bytes: the ports over it (surf, the `llvm` program, the Rust
compiler) see the same output hash under the new input hash. When one
fails, or there is no record, an output is missing or the port's own
half of the key changed, the port is built. Either way the script says
which, and why, in the log (and in the job's summary in CI):

```
==> webkitgtk:x86_64: reuse: mlibc changed, and still supplies what its build required
==> llvm-libs:aarch64: recompile: mlibc: target/mlibc-aarch64/include/bits/ansi/timespec.h: a declaration the build read is gone or changed (now there: struct timespec { ...
==> llvm:riscv64: relink: mlibc changed, which it links whole
```

A **program** with a record (`llvm`) requires its dependencies whole:
the record is their key lines, any change to one is a relink, and the
line says for which.

**The key** of such a port is written in two functions,
`myos_<name>_dep_lines` (the `myos_dep_hash` lines) and
`myos_<name>_own_inputs` (the rest), which `myos_<name>_version_hash`
hashes one after the other: the key is what it would be without a
record, so no other port's key knows of it. A header the build reads
from a port outside its `PORT_DEPS` closure fails the build (nothing
would ever ask for it again); what it reads of a port of the closure
that the key leaves out on purpose (WebKitGTK's of LibreSSL, issue #664)
is recorded and asked for with the rest.

**In the registry** a reused port is pushed again under its new key, the
same files. For a job that finds nothing at the key there is a second
tag on the last push of such a port, `req-<own hash>`: the build made
from the port's sources as they are, for whatever keys its dependencies
had then. `ci-registry.sh pull` takes it on a miss (`registry candidate
<piece>`), and the build script asks its record. Locally and in CI the
decision is the same code on the same files: the build script's. A pull
request's run reads the tag and never moves it.

What a record cannot see, and what follows from it:

- **Reuse keeps what was built.** A build that probed for a function the
  libc did not have yet goes on without it when the libc gains it,
  until the port is next built for another reason; so does one that
  called a C++ function which has since gained a closer overload (what
  it calls is still there, and a new build would call the other). To
  make a port take up something new, change the port (its patch, its
  script, its pin).
- A requirement is what the *compiler* read and what the *archives*
  refer to. What a build script reads by other means is covered by the
  `f` lines, by content; what it runs is a tool.
- The Rust compiler (`packages/rustc`) has no record, and its compiling
  and linking are one build: it is keyed on the whole of mlibc, libc++
  and LibreSSL, and any change to them builds it again (issue #895).
- The log is clang's, asked for through the environment: a compile by
  another compiler, or one run without the build's environment, is not
  in it. A build whose log names no header of its dependencies fails
  rather than record that it required none.

`scripts/test-requires.sh` tests both halves: `requires-test.py` (what a
header may gain; a record against a tree that changed) and the shell
side on a checkout it makes, with a library, two ports over it and a
program, where an addition nobody uses rebuilds nobody and a struct one
of them compiles against rebuilds that one.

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
