# meson

[Meson](https://mesonbuild.com), the build system mlibc's build is
written for, as an app: the release's `meson.py` and `mesonbuild`
package in `/usr/lib/meson`, and `/bin/custom/meson`, a script that has
the python app run them. Its ninja is the samurai app's; both are
installed with it.

```sh
get-myos meson
run-myos meson setup build
run-myos meson:ninja -C build
```

`scripts/self-host.sh` builds mlibc with it (`docs/userspace.md`,
"Building myos on myos"). The release is fetched at build time
(`versions.env`); nothing is patched and nothing is compiled.
