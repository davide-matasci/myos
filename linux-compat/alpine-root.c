/* Prepare a Linux root for a host-built test disk without running apk. */
#include "alpine.h"

int main(int argc, char **argv) {
    if (argc < 3) {
        return 2;
    }
    pkg_prog = "alpine-root";
    pkg_root = argv[1];
    int bootstrapped;
    if (prepare_root(1, 0, &bootstrapped) != 0) {
        return 1;
    }
    return install_native(argc - 2, argv + 2);
}
