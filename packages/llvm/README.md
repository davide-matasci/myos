# llvm

LLVM's compiler on myos: clang, lld and the binutils as one program
(`docs/mlibc.md`, "The compiler on myos"). `get-myos llvm`, then
`run-myos llvm hello.c`.

- `build.sh`: links the program from what `packages/llvm-libs` compiled
  (that port's objects and libraries, in the order its own build linked
  them: `target/llvm-libs-<arch>/link`), against mlibc and libc++ as
  they are, for the arches `MYOS_LLVM_ARCHES` lists, and stages what
  the package ships beside it: clang's headers (`lib/clang/22`) and the
  target's development tree (`lib/mlibc`, from the mlibc and libcxx
  ports). It writes `target/llvm-<arch>`. Minutes: nothing is compiled
  here, so a change to the C library costs a relink (`docs/ports.md`,
  "Requirement records").
- `test.sh`: on the running system, a C and a C++ program compiled, linked
  and run; an object for each of the three arches; the linker and a
  shared object.

Not there: LTO plugins and sanitizer runtimes (compiler-rt is the
builtins only), the static analyzer, clang's tools beyond the driver, and
the development trees of the other two arches (a cross link needs
`--sysroot`).
