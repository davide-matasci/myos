# Packages, apps and get-myos

[myos-packages](https://github.com/my2791/myos-packages) owns the optional
applications, libraries, guest tests and versioned releases. The OS owns
the image, system mirror, installer, launcher and package file format.
On a fresh system, `get-myos` uses the app release GitHub marks as
[Latest](https://github.com/my2791/myos-packages/releases/latest).

```sh
get-myos coreutils ripgrep
run-myos coreutils:ls /tmp
run-myos ripgrep:rg --version
```

If an app root still points at the OS rolling release, the next command
that uses the app index fetches it from myos-packages and saves the new
mirror. Migration itself leaves installed apps alone. Other saved mirrors
stay in use.

If you installed an image program such as `curl` as an app, `--sync` may
report `not in the index: curl` after migration. Run `get-myos -d curl`
to remove the duplicate app, then retry `get-myos --sync`. The image's
`curl` stays installed.

To pin a [release](https://github.com/my2791/myos-packages/releases),
replace TAG with its full `packages-...` tag. Use `-u -l` to refresh and
list the index without upgrading installed apps, or `-u` to upgrade them.

```sh
mirror=https://github.com/my2791/myos-packages/releases/download/TAG
get-myos -m "$mirror" -u -l
```

To follow GitHub's Latest selection again, switch back to the default app mirror.

```sh
get-myos -m https://github.com/my2791/myos-packages/releases/latest/download -u -l
```

Each app version lives in
`ROOT/<name>-<version>/`. The link `ROOT/<name>` selects the current version.

## On the guest

```sh
get-myos [-r ROOT] [-m MIRROR] [-u] [-l] PACKAGE...
get-myos [-r ROOT] -d PACKAGE... | --sync [FILE] | --gc
get-myos [-r ROOT] --generations | --rollback [PACKAGE...] | --switch N
get-myos [-r ROOT] --global [PACKAGE...] | --unglobal PACKAGE...
get-myos [-r ROOT] --root
run-myos [-r ROOT] APP[@VERSION][,APP...][:CMD] [ARGS...]
```

The code is `user/get-myos` (`get-myos.c`, the shell script `run-myos`,
and `pkgtools.c`, the download, tar and gzip code it shares with
`get-alpine`).

### The root and the mirror

- **The root** is `-r`, else `$MYOS_APPS`, else `/data/apps` when the
  boot disk's data partition is mounted at `/data` (`docs/install.md`),
  else `/tmp/apps` (the tmpfs, gone at reboot). `get-myos --root` prints
  it. An app in `/data/apps` survives a reboot.
- **The mirror** can be set with `-m` or `$MYOS_MIRROR` (`-m` wins).
  Otherwise apps use the saved mirror (`ROOT/.get-myos/mirror`) or
  `https://github.com/my2791/myos-packages/releases/latest/download`.
  Switching mirrors refreshes the cached index on its next use.
  `--upgrade` and `--install` default to the OS rolling release and
  leave the saved app mirror alone.

### Installing

`get-myos` caches the mirror's index in `ROOT/.get-myos/`. If the default
mirror moves to a new release, a changed archive can fail with
`checksum mismatch`. Run `get-myos -u -l` to refresh the index without
upgrading installed apps, then retry the install.

Each package's tarball is streamed from `curl` through gunzip and tar
into `ROOT/.<name>-<version>.new/`, never stored (in `/tmp` it would take
the kernel heap a second time). Only when the SHA-256 matches the index
does the directory become `ROOT/<name>-<version>/`. What is unpacked
before the checksum is known stays in that directory: every name is
looked up from it, a directory at a time, without following a symlink,
so a file cannot go through one an earlier entry made; a name with `..`
or a symlink that leads out of the package (an absolute one, or one that
climbs past its top) fails the install. A failure leaves the
current version as it was. An install, `-u` or `--sync` downloads four
packages at once, each in a worker process. A failed download or unpack
is tried three times, except a root without room: `get-myos: not enough
space in /data/apps (3 MiB free; the archive alone is 11 MiB, unpacked
several times that)`, once (the 64 MiB `/data` of a disk written from the
image, `docs/install.md`, holds few large apps). A file that cannot be
written for another reason is named with the error.

**Dependencies.** A package's index line names the packages it needs on
the running system (`PORT_RDEPS`, `docs/ports.md`), each at the version it
was built with (`st` needs `x11-xft` and `x11-fonts`, and `x11-xft` needs
`x11-libs`). `get-myos` installs them first, so `get-myos st` is the whole
install. The app's manifest names the same versions and `run-myos` binds
those, so an app keeps the dependency it was built with after that one is
upgraded, as long as the version is on disk.

### Releases and compatibility

The index's header records the build's **release** (`YYYYMMDDHHMM`, the
commit date in UTC), its commit and its syscall **ABI**
(`src/release.rs`). The image carries the same in `/lib/myos-release`.

- `get-myos -l` lists the mirror's and the system's release and ABI, then
  the mirror's packages, each with its version, dependencies, state
  (`installed`, `upgrade` or `-`) and installed versions, the current one
  marked `*`: `lua 59d0a0afbd96 - installed 59d0a0afbd96*,000000000000`.
- Package builds can be reused across releases. The release records the
  tested OS revision and compatibility requirements for each package.

### Per-package compatibility

An app names only the interfaces its installed files use. For example,
`PORT_REQUIRES="abi=96 netfs=2"` requires at least 96 native syscall
numbers and exactly version 2 of the netfs protocol. The image publishes
its versions in `/lib/myos-release`.

| Requirement | When to declare it | Version source |
|---|---|---|
| `abi=N` | Every package, as a minimum | Kernel syscall count |
| `mlibc=N` | Shared libc or loader | `MLIBC_ABI` in `src/release.rs` |
| `modules=N` | Loadable kernel modules | `ABI_VERSION` in `modules/abi` |
| `netfs=N` | TCP or Unix connection acceptance or Unix socket pairs, including static libc code and shipped sysroots | `NETFS_ABI` in `src/release.rs` |

All except the syscall count match exactly. The netfs version covers the
connection offer protocol (`N.SEQ`, see [Unix sockets](sockets-unix.md)).
An X server accepts connections. An ordinary X client that only connects
does not depend on that protocol. Build and test dependencies alone do not
create runtime requirements.

When a descriptor declares requirements, the index header has
`per_package=1` and every row lists requirements after the dependency
field. The default is the build's syscall count. Without this marker
the installer checks the header. With it, `get-myos` checks the requested
packages and runtime dependencies before downloading, then checks the
archive manifest against the row. Missing or unknown interfaces fail.
`run-myos` checks the selected manifests offline before binding anything,
including exact dependency versions and rollbacks. At boot an incompatible
global app is skipped without disabling unrelated global apps.

**Migration.** Old archives have no `requires` line and cannot establish
compatibility. After the package maintainer publishes a mirror with the
new manifests, run `get-myos -u` once against it. Even unchanged programs
need the repacked archive once. Old installations are left on disk until
garbage collection. A version without metadata cannot be launched.

For a breaking change, bump the corresponding constant in myos and test
the new protocol. A maintainer updates the affected descriptors separately
in myos-packages and publishes a tested mirror. Neither repository starts
CI in the other.

### Versions

The installed version is the first 12 hex digits of the compressed archive's
SHA-256. A changed manifest or dependency pin therefore gets a new directory
even when all compiled outputs came from cache. `ROOT/<name>` is a
relative symlink to the current one (`ROOT/vim -> vim-f6df4b2886d8`), so
an apps root needs a filesystem with symlinks: the tmpfs or ext2, not FAT.

- **Upgrades are atomic.** The new version is unpacked beside the current
  one, and `ROOT/<name>` is flipped by a symlink renamed over the old one.
  A running program keeps its version, because `run-myos` binds the
  version's directory, not the pointer.
- **Old versions** stay on disk until `get-myos --gc`, so that every
  generation can be returned to.
- **`get-myos --rollback NAME`** points one app back at the version it
  had before; a second rollback goes forward again. The next `-u` brings
  it to the index's version, without a download when that is unpacked.
- **`run-myos NAME@VERSION`** runs an installed version other than the
  current one. `VERSION` is the start of its hash.

### The set of apps

- **`ROOT/apps.list`** names the apps asked for, one per line (`#` starts
  a comment). `get-myos NAME` adds NAME, `get-myos -d NAME` takes it out.
  What they need is not listed; it comes with them.
- **`get-myos --sync`** makes the installed apps what the list says:
  installs what is missing, takes out what is neither listed nor needed,
  upgrades the rest. `--sync FILE` first makes FILE the list. At boot,
  `/etc/rc` runs `get-myos -r /data/apps --sync` in the background when
  `/data/apps/apps.list` exists (`docs/install.md`), logging to
  `/tmp/get-myos-sync.log`.
- **`get-myos -d NAME`** refuses an app another installed app needs, and
  names it.
- **Generations**: every command that changes the installed apps writes
  one, `ROOT/.get-myos/generations/N`. `get-myos --generations` lists
  them:
  ```
  1   clear@29417d597877 lua@1e87d9743631
  2 * clear@29417d597877 lua@1e87d9743631 x11-apps@a0996143b823 (x11-libs@88095b575f5d)
  ```
  `get-myos --rollback` with no names returns the whole set (pointers and
  `apps.list`) to the generation before the current one, and `--switch N`
  to generation N.
- **`get-myos --gc`** drops every generation but the current one, the
  versions it does not hold and what an interrupted install left. No
  rollback reaches past it.

### Apps and run-myos

An app's directory holds the port's files at the paths the image would
have them (`ROOT/vim/bin/custom/vim`, `ROOT/vim/lib/vim/vimrc`), and its
**manifest**, `app`:

```
run /bin/custom/st
needs x11-xft@698a36aea37a x11-fonts@1399fe7cc6d8
requires abi=96
```

`run` is the program `run-myos APP` starts (a library such as `x11-libs`
has none); `needs` names the apps it uses, at their versions.

Nothing of an app is on `PATH`. `run-myos` runs it in a **namespace** of
its own (`sec ns`, `docs/security.md`): the whole system as the caller
sees it, plus the files of the app and of what it needs, at the paths
they were built for. It binds the shallowest path the system lacks
(`/lib/vim`), or a file alone where the system has the directory
(`/bin/custom/vim`). Nothing changes for any other process.

- `run-myos vim FILE` runs the app's `run`.
- `run-myos coreutils:ls` runs another program of the view's apps;
  `run-myos os-test:/bin/sh SCRIPT` runs an absolute path.
- `run-myos tinyx,dwm:startx` gives several apps one view (an X session).
- `run-myos lua@000000:/bin/sh` runs a version other than the current one.

The rights are the caller's. The namespace only adds what the apps hold,
under the `sys.pkg` label (`etc/policy`). An app is not isolated from the
rest of the system yet.

### Global apps

`get-myos --global NAME` binds an app's files, and those of what it needs,
into the system tree for every process (`mount SOURCE TARGET bind`, by
`run-myos`'s rule), so its programs are on `PATH` with no `run-myos`.
`get-myos --unglobal NAME` takes them away. Binds change the tree for
everyone, so they need `write` on `kernel.mounts`, which is root's
(`etc/policy`).

- The global set is `ROOT/.get-myos/global/`, the binds made are in
  `ROOT/.get-myos/binds`. Each root has its own set.
- Every command that moves versions binds the global apps again at the
  versions now current. Generations do not record the global set.
- A path two apps would provide is refused, naming the app that has it.
- `get-myos --global` without a name binds the set again; `/etc/rc` runs
  it for `/data/apps` at boot (`docs/install.md`).

## The format

`cargo run -- packages` builds the packages into `target/packages/` for
the three arches (`src/packages.rs`, sharing the initramfs packer's
descriptor code). It packs every port with `PORT_FILES`, image ports
included, so the mechanism is tested while a port is in the image.

| File | Content |
|------|---------|
| `<arch>-<name>.tar.gz` | reproducible ustar: the port's files at their image paths and the manifest `app`. A multicall program's aliases are relative symlinks, since the tmpfs has no hard links |
| `<arch>-index.txt` | a header, `# myos release=<YYYYMMDDHHMM> commit=<short hash> mlibc=<version> modules=<version> netfs=<version> abi=<syscall count>`, then `name version size sha256 file deps [requirements...]` per package; `deps` is comma separated (`x11-libs@88095b575f5d`) or `-` |
| `<arch>-boot.txt` | the release's boot files, for `get-myos --upgrade` and `--install` (`docs/install.md`) |
| `<arch>-kernel`, `<arch>-initramfs` | the kernel and the initramfs of a default build (no Linux layer) |
| `<arch>-packages.txt` | the names of the ports the image does not carry: what there is to install |

A mirror is any HTTP server with these files in one directory. The names
are flat because GitHub release assets allow only that.

The image's `/lib/myos-release` has the header's fields, written to
`target/myos-release` when the x86_64 image is built. Everything packed
from `target/` afterwards is stamped from that file, so a CI run that
reuses cached images stamps its packages like them.

## In the boot tests

In CI the build job packs each needed architecture once, alongside the
host tests. A boot that needs the network downloads its architecture's
`myos-packages-<arch>` artifact. The mirror's boot files describe the
default boards (GICv2 and AIA). GICv3 and PLIC jobs repack the boot
files in their own copy before serving it, so upgrades and installs
get the same device tree as the first boot. The package tarballs and
the published mirror stay unchanged. The shared
`ci-build` archive carries the image ports and their outputs for the
ISO. A publishing run builds all three mirrors and merges their files
after the tests pass. Ordinary pull requests keep the mirrors for one
day, as long as the boot archive. Prereleases and other runs keep them
for seven days.

The OS test server adds tiny fixture apps from `user/get-myos/fixtures`
to a private mirror under `target/test-mirror`. The installer tests cover
dependency versions, upgrades, rollback, global binds and reboot persistence
without fetching optional packages. A staged package checkout serves the
real packages and runs their own guest tests instead.

## Publishing

On master (a push or the daily run), once the build, the boots and the
ISO passed, the `publish` job of `ci-runtime.yml` uploads `target/packages/*` and
`myos-x86_64.iso` to the rolling prerelease **`rolling`** and moves its
tag to the published commit. It is the default system mirror
(`https://github.com/davide-matasci/myos/releases/download/rolling`).

The rolling mirror supplies system upgrades and installation media.
The app mirror is published independently by myos-packages.

### A pull request's release

A pull request labelled **`ci:prerelease`** gets the same files as a
prerelease of its own, **`pr-N`** (N its number), once the boots its
change selects passed: its build is on a mirror about twenty minutes
after a push, before the merge, to try on hardware. Each push replaces
it. Adding the label starts the pull request's CI again; removing it, or
closing the pull request, deletes the release and its tag
(`cleanup-pr-artifacts.yml`). A pull request from a fork gets none (its
token cannot write releases), nor does one that changes only
documentation (no boot runs).

```sh
m=https://github.com/davide-matasci/myos/releases/download/pr-735
get-myos -m $m --upgrade && reboot    # the system (no Linux layer: the ISO has it)
```

It is built from the pull request merged into master (GitHub's merge
commit, which its tag names). Its release is its images' stamp (above):
newer than `rolling` when the pull request changes the system, the same
when its images are master's (an `--upgrade` finds nothing to do). After
the merge, master's build of the same images keeps that stamp; `-f`
writes `rolling`'s back at once.
