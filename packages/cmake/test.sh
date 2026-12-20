# Configure a compiler-free Ninja project, run a build rule and check
# that a second build preserves its result.
cmake_build() (
	disk_apps cmake samurai || return 1
	rm -rf /tmp/cmake-test && mkdir -p /tmp/cmake-test && cd /tmp/cmake-test || return 1
	cat > CMakeLists.txt <<'EOT'
cmake_minimum_required(VERSION 3.20)
project(hello NONE)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "myos" OR NOT UNIX)
  message(FATAL_ERROR "unexpected system ${CMAKE_SYSTEM_NAME}")
endif()
add_custom_command(OUTPUT greeting
  COMMAND "${CMAKE_COMMAND}" -E copy "${CMAKE_SOURCE_DIR}/message" greeting
  DEPENDS "${CMAKE_SOURCE_DIR}/message")
add_custom_target(hello ALL DEPENDS greeting)
EOT
	echo 'hello from cmake' > message
	view=cmake,samurai:cmake
	run-myos -r $DISK_APPS $view -G Ninja -S . -B build || return 1
	run-myos -r $DISK_APPS $view --build build || return 1
	[ "$(cat build/greeting)" = "hello from cmake" ] || return 1
	again=$(run-myos -r $DISK_APPS $view --build build 2>&1) || return 1
	echo "$again"
	echo "$again" | grep -q 'nothing to do'
)
t -t net,disk,exec,cmake -w 600 cmake_build cmake_build
