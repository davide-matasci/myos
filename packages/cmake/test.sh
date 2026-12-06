# cmake, installed as an app on the scratch disk beside the compiler
# (`disk`, as packages/llvm) and samurai, its ninja: a project of a C
# library and a C++ program configured for the system it runs on
# (Modules/Platform/myos.cmake: the compiler found and tried, the library
# static), built and run; a second build finds nothing to do.
cmake_build() {
	disk_apps llvm samurai cmake || return 1
	rm -rf /tmp/cmake-test && mkdir -p /tmp/cmake-test && cd /tmp/cmake-test || return 1
	cat > CMakeLists.txt <<'EOT'
cmake_minimum_required(VERSION 3.20)
project(hello C CXX)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "myos" OR NOT UNIX)
  message(FATAL_ERROR "the system is ${CMAKE_SYSTEM_NAME}")
endif()
add_library(twice twice.c)
add_executable(hello hello.cc)
target_link_libraries(hello twice)
EOT
	echo 'int twice(int n) { return 2 * n; }' > twice.c
	cat > hello.cc <<'EOT'
#include <iostream>
#include <string>
extern "C" int twice(int);
int main() {
	std::string s = "cmake";
	std::cout << "hello from " << s << ", " << twice(21) << "\n";
}
EOT
	view=llvm,samurai,cmake
	run-myos -r $DISK_APPS $view:cmake -G Ninja -S . -B build > cmake.log 2>&1 || { cat cmake.log; cd /; return 1; }
	run-myos -r $DISK_APPS $view:ninja -C build > ninja.log 2>&1 || { cat ninja.log; cd /; return 1; }
	out=$(build/hello)
	again=$(run-myos -r $DISK_APPS $view:cmake --build build 2>&1)
	cd / && rm -rf /tmp/cmake-test
	echo "$out"
	echo "$again"
	[ "$out" = "hello from cmake, 42" ] || return 1
	echo "$again" | grep -q 'nothing to do'
}
t -t net,disk,exec,cmake -w 600 cmake_build cmake_build
