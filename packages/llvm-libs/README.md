# llvm-libs

LLVM, clang and lld compiled for myos: the hours of the compiler's build
(about 2,700 compiles an arch), cached apart from the minutes that link
and package it (`packages/llvm`). No app: its outputs are what other
ports are built from.

- `fetch.sh`: llvm-project's `llvm`, `clang` and `lld` at
  `toolchain/libcxx`'s pin (one LLVM version in the tree), into
  `target/llvm-src`.
- `llvm-myos.myos.patch`: the `myos` OS of the triple, clang's target and
  driver toolchain for it, and the places LLVM's support library asks
  what system it is on (the program's path, whether a file is local,
  where `struct winsize` is).
- `build.sh`: CMake's cross build against mlibc and libc++ with the build
  machine's clang, for the arches `MYOS_LLVM_LIBS_ARCHES` lists; it
  writes `target/llvm-libs-<arch>`:
  - `dev/`: LLVM's own libraries and headers, with `files/llvm-config`
    to describe them on the build machine. The LLVM `packages/rustc`
    links its compiler against, and the `llvm-dev` package.
  - `lib/clang/22`: clang's own headers.
  - `link/`: what the compiler's program is linked from beside
    `dev/lib` (the driver's and the tools' objects, clang's and lld's
    libraries) and `inputs`, the words of that link in their order.
    `packages/llvm/build.sh` runs it.

The port is compiled against mlibc's and libc++'s headers and links
neither into what it keeps, so it is a library port with a requirement
record (`PORT_LIBRARY`, `PORT_REQUIRES`; `docs/ports.md`, "Requirement
records"): when one of the two changes, `build.sh` first asks whether
what this build read of their headers is still there, and compiles
nothing when it is.
