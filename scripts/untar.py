#!/usr/bin/env python3
"""untar.py ARCHIVE DIR [STRIP [EXCLUDE...]]: extract a tar archive,
compressed or not (gzip, bzip2, xz: whichever Python has), into DIR, which
is made, without the first STRIP components of each name (tar's
--strip-components), and without the files and directories EXCLUDE names
(paths from DIR, as they would be extracted: tar's --anchored --exclude).

What the fetch scripts unpack with, on a build machine and on myos alike:
the tar there (sbase's) has no --strip-components and runs a gzip program
that is not there.
"""

import os
import sys
import tarfile


def main():
    if len(sys.argv) < 3:
        raise SystemExit(__doc__.split("\n\n")[0])
    archive, dest = sys.argv[1], sys.argv[2]
    strip = int(sys.argv[3]) if len(sys.argv) >= 4 else 0
    exclude = [e.strip("/") for e in sys.argv[4:]]
    os.makedirs(dest, exist_ok=True)

    def stripped(name):
        parts = [p for p in name.split("/") if p not in ("", ".")]
        return "/".join(parts[strip:])

    with tarfile.open(archive, "r:*") as tar:
        members = []
        for m in tar:
            m.name = stripped(m.name)
            if not m.name or any(m.name == e or m.name.startswith(e + "/") for e in exclude):
                continue
            if m.islnk():
                m.linkname = stripped(m.linkname)
            members.append(m)
        try:
            tar.extractall(dest, members, filter="tar")
        except TypeError:  # a Python before extraction filters
            tar.extractall(dest, members)


if __name__ == "__main__":
    main()
