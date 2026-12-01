# patch

OpenBSD's [patch](https://man.openbsd.org/patch.1), against mlibc: what
the fetch and prepare scripts apply a `*.myos.patch` with. With it the
sources of a build on myos are patched there, from a plain checkout
(`scripts/self-host-sources.sh`; `docs/userspace.md`, "Building myos on
myos").

```sh
get-myos patch
run-myos patch -d src -p1 < fix.patch
```

`usr.bin/patch` of OpenBSD's source tree, fetched a file at a time at a
pinned commit (`versions.env`, each file by its sha256). What is myos's:

- `compat.h`, `compat.c`: the functions of OpenBSD's libc it calls and
  mlibc has not (`strtonum`, `recallocarray`, `fgetln`, `warnc`);
  `pledge` and `unveil` do nothing.
- `patch.myos.patch`: no `d_namlen` in a directory entry, and **no backup
  file unless one is asked for** (`-b`, `-V`): OpenBSD's leaves a `.orig`
  beside every file it patches, GNU's, which the scripts were written
  with, beside none it patches cleanly.
  And a patched file it cannot put in place is a failure (status 1),
  where OpenBSD's says so and ends with 0.

The long options the scripts use (`--forward`, `--batch`, `--quiet`,
`--dry-run`, `--strip`, `--directory`) are its own; GNU's
`--no-backup-if-mismatch` is accepted too, for what this patch does
anyway.
