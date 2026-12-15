# llvm-libs

LLVM, clang and lld compiled for myos, not yet linked: what the `llvm`
package's program is linked from (`packages/llvm`), and LLVM's own
libraries as the `llvm-dev` package ships them and `packages/rustc` links
them. Nothing of it is installed.

- `fetch.sh`: llvm-project's `llvm`, `clang` and `lld` at
  `toolchain/libcxx`'s pin (one LLVM version in the tree), into
  `target/llvm-src`.
- `llvm-myos.myos.patch`: the `myos` OS of the triple, clang's target and
  driver toolchain for it, and the places LLVM's support library asks
  what system it is on (the program's path, whether a file is local,
  where `struct winsize` is).
- `build.sh`: CMake's cross build against mlibc's and libc++'s headers
  with the build machine's clang, for the arches `MYOS_LLVM_LIBS_ARCHES`
  lists; it writes `target/llvm-libs-<arch>`. About 2,700 compiles an
  arch, one to two hours in CI.

| In `target/llvm-libs-<arch>` | What |
|------|------|
| `link/args` | the words of the program's link, one a line: CMake's own command line after the compiler, without `-o bin/llvm` |
| `link/...` | the objects and archives those words name (the driver's and each tool's objects, clang's and lld's archives), at the paths they name them by |
| `lib/clang/22` | clang's own headers |
| `dev` | LLVM's own libraries (`lib/libLLVM*.a`, which `link/args` names as `../dev/lib/...`), its headers, and `bin/llvm-config` (`files/llvm-config`), which describes them on the build machine |

## Why it is a port of its own

Its files hold no libc code: an object or an archive refers to `malloc`
by name, and the libc is copied in when a program is linked. So this
port is keyed on what it compiles against, mlibc's and libc++'s headers
and symbols (a library port, `docs/ports.md` "Cache keys"), and a change
to the libc's C leaves its key alone. The program is `packages/llvm`'s,
keyed on the whole libc: such a change runs the link again, with the
same words on the same objects, and that is minutes. As one port, the
compiler was built from nothing for every change to `toolchain/libmyos`.

The link is read from the build, not written by hand: the linker
launcher of the build (`tc/link`, which spells out CMake's response
files for the cross driver) writes down the words of the command that
makes `bin/llvm`, and `link_kit` copies the files they name. What CMake
links, `packages/llvm` links.
