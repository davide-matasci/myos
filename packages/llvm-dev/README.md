# llvm-dev

LLVM's libraries and headers, for building a program against LLVM on
myos: `get-myos llvm-dev` (260 MiB: on a disk, `get-myos -r /mnt/apps`).

| Path | What |
|------|------|
| `/lib/llvm-dev/lib` | every `libLLVM*.a` of the `llvm` package's build (X86, AArch64 and RISC-V backends), static, against mlibc and libc++ |
| `/lib/llvm-dev/include` | LLVM's headers |
| `/lib/llvm-dev/bin/llvm-config` | which libraries a component is and the flags to compile against them (`packages/llvm-libs/files/llvm-config`, Python: the app needs `python`) |

```sh
c=/lib/llvm-dev/bin/llvm-config
run-myos llvm,llvm-dev,python:/bin/sh -c "clang++ \$($c --cxxflags) -o prog prog.cc \$($c --ldflags) \$($c --libs support)"
```

Nothing is built for it: `build.sh` stages what
`packages/llvm-libs/build.sh` compiles of LLVM itself
(`target/llvm-libs-<arch>/dev`), which the `llvm` app links and leaves
out. The Rust compiler is built against these libraries, on the
build machine from that directory and on myos from this package
(`packages/rustc`, `scripts/self-host-toolchain.sh`).

The license is LLVM's (Apache-2.0 WITH LLVM-exception,
`THIRD_PARTY_NOTICES.md`).
