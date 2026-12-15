"""Hash sorted port outputs in one process. Keep the registry's sha256sum format."""
import hashlib
import os
import subprocess
import sys


# The prefixes of the symbols the port keeps private (PORT_PRIVATE_SYMBOLS,
# docs/ports.md "Cache keys"): a compile flavour leaves them out.
PRIVATE = tuple(os.fsencode(os.environ.get("MYOS_PRIVATE_SYMBOLS", "")).split())


def digest(path, compile_only):
    if os.path.islink(path):
        # readlink includes a trailing newline, even for a dangling link.
        return hashlib.sha256(os.readlink(path) + b"\n").hexdigest()
    if b"-manifest-" in path and path.endswith(b".txt"):
        with open(path, "rb") as f:
            return hashlib.sha256(f.read().replace(os.fsencode(os.environ["MYOS_ROOT"]) + b"/", b"")).hexdigest()
    if compile_only and path.endswith((b".a", b".o")):
        # Match nm -P | awk 'NF >= 3 { print $1, $2 }' | LC_ALL=C sort -u.
        # nm may fail on a non-object in a source tree. Use whatever it
        # printed, as the shell pipeline feeding sha256sum did.
        nm = subprocess.run(["nm", "-g", "--defined-only", "-P", path],
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        symbols = set()
        for line in nm.stdout.split(b"\n"):
            fields = line.split()
            # Not the symbols the port keeps private (PRIVATE, above).
            if len(fields) >= 3 and not fields[0].startswith(PRIVATE):
                symbols.add(fields[0] + b" " + fields[1] + b"\n")
        return hashlib.sha256(b"".join(sorted(symbols))).hexdigest()
    with open(path, "rb") as f:
        header = f.read(18)
        # Programs and shared objects (ET_EXEC, ET_DYN) are link inputs.
        # Host tools are run by the build, so their bytes still count.
        if (compile_only and b"-host/" not in path and header.startswith(b"\x7fELF")
                and int.from_bytes(header[16:18], sys.byteorder) in (2, 3)):
            return None
        h = hashlib.sha256(header)
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
        return h.hexdigest()


def main():
    compile_only = sys.argv[1] in ("compile", "mlibc-compile")
    result = hashlib.sha256()
    for line in sys.stdin.buffer:
        path = line.rstrip(b"\n")
        value = digest(path, compile_only)
        if value is not None:
            # GNU sha256sum escapes ordinary filenames. The three
            # special cases above used printf with the literal path.
            if (b"\\" in path or b"\r" in path) and not (
                    os.path.islink(path) or (b"-manifest-" in path and path.endswith(b".txt"))
                    or (compile_only and path.endswith((b".a", b".o")))):
                result.update(b"\\")
                path = path.replace(b"\\", b"\\\\").replace(b"\r", b"\\r")
            result.update(value.encode() + b"  " + path + b"\n")
    print(result.hexdigest())


if __name__ == "__main__":
    main()
