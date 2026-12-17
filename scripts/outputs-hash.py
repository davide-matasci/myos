"""Hash sorted port outputs in one process. Keep the registry's sha256sum format."""
import hashlib
import os
import sys


def digest(path):
    if os.path.islink(path):
        # readlink includes a trailing newline, even for a dangling link.
        return hashlib.sha256(os.readlink(path) + b"\n").hexdigest()
    if b"-manifest-" in path and path.endswith(b".txt"):
        with open(path, "rb") as f:
            return hashlib.sha256(f.read().replace(os.fsencode(os.environ["MYOS_ROOT"]) + b"/", b"")).hexdigest()
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def main():
    result = hashlib.sha256()
    for line in sys.stdin.buffer:
        path = line.rstrip(b"\n")
        value = digest(path)
        # GNU sha256sum escapes ordinary filenames. The two special cases
        # above used printf with the literal path.
        if (b"\\" in path or b"\r" in path) and not (
                os.path.islink(path) or (b"-manifest-" in path and path.endswith(b".txt"))):
            result.update(b"\\")
            path = path.replace(b"\\", b"\\\\").replace(b"\r", b"\\r")
        result.update(value.encode() + b"  " + path + b"\n")
    print(result.hexdigest())


if __name__ == "__main__":
    main()
