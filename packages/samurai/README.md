# samurai

[samurai](https://github.com/michaelforney/samurai), a ninja in C99,
against mlibc (it starts its commands with `posix_spawn`, which newlib
has not). A meson build runs it: with the `meson` package it is how mlibc
is built on myos (`docs/userspace.md`, "Building myos on myos").

```sh
get-myos samurai
run-myos samurai:ninja -C build      # or samu, its own name
```

The app's `run` is `samu`; `ninja` is the same program under the name
meson and the build scripts look for. The release is fetched at build
time (`versions.env`); nothing is patched.
