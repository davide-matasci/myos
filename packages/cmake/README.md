# CMake

CMake for myos: the program and its modules, an app
(`get-myos cmake`). It uses samurai as its Ninja implementation.

    run-myos cmake,samurai:cmake -G Ninja -S . -B build
    run-myos cmake,samurai:cmake --build build

Built against mlibc and libc++, static, with CMake's own bundled
libraries. Its downloads (`file(DOWNLOAD)`) have no TLS. Not in the
package: `ctest`, `cpack`, the curses and Qt dialogs, the debugger
adapter, the help.

`cmake-myos.myos.patch` is all of the port: libuv on `poll`, as on the
POSIX systems it has no back end for, and `Modules/Platform/myos.cmake`,
the platform of the system `uname` names (static programs and libraries).
