# llvm-dev, installed on the scratch disk beside the compiler (`disk`:
# 260 MiB of libraries): a C++ program that uses LLVM's own classes is
# compiled with the flags llvm-config gives and linked with the libraries
# it names for a component, and runs.
llvm_dev_link() {
	disk_apps llvm llvm-dev || return 1
	cat > /tmp/llvm-dev.cc <<'EOT'
#include "llvm/Support/raw_ostream.h"
#include "llvm/TargetParser/Triple.h"
int main() {
	llvm::Triple t("x86_64-unknown-myos");
	llvm::outs() << t.getArchName() << " " << t.getOSName() << " " << (t.getOS() == llvm::Triple::MyOS) << "\n";
	return 0;
}
EOT
	run-myos -r $DISK_APPS llvm,llvm-dev,python:/bin/sh -c '
		c=/lib/llvm-dev/bin/llvm-config
		clang++ $($c --cxxflags) -o /tmp/llvm-dev /tmp/llvm-dev.cc $($c --ldflags) $($c --libs targetparser)
	' || return 1
	out=$(/tmp/llvm-dev)
	rm -f /tmp/llvm-dev /tmp/llvm-dev.cc
	echo "$out"
	[ "$out" = "x86_64 myos 1" ]
}
t -t net,disk,exec,llvm llvm_dev_link llvm_dev_link
