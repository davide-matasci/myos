# llvm

LLVM's compiler on myos: clang, lld and the binutils as one program
(`docs/mlibc.md`, "The compiler on myos"). `get-myos llvm`, then
`run-myos llvm hello.c`.

- `build.sh`: the link of the program and the package's tree, for the
  arches `MYOS_LLVM_ARCHES` lists, into `target/llvm-<arch>`. It
  compiles nothing: the objects and archives are `packages/llvm-libs`'
  (the source, the myos patch and CMake's cross build are there, about
  2,700 compiles an arch), and the link is the one that build ran, with
  the mlibc and libc++ of the day. The two are ports of their own so
  that a change to the libc's C, which is in the program and in none of
  the objects, is this script again and not the compiles
  (`docs/ports.md`, "Cache keys").
- `test.sh`: on the running system, a C and a C++ program compiled, linked
  and run; an object for each of the three arches; the linker and a
  shared object.

Not there: LTO plugins and sanitizer runtimes (compiler-rt is the
builtins only), the static analyzer, clang's tools beyond the driver, and
the development trees of the other two arches (a cross link needs
`--sysroot`).
