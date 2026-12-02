#!/usr/bin/env python3
"""git-tree.py URL REV DIR [PATH...]: the tree of the commit REV of the
repository at URL, checked out into DIR, without git; with PATHs, only
those files and directories of it (a sparse checkout), less the ones
under a PATH written !PATH.

For a system whose git has no HTTP(S) (myos: packages/git/README.md), and
all a fetch script needs of a clone: one commit's files. Git's smart HTTP,
protocol version 2 (gitprotocol-v2, gitprotocol-http): one `fetch` of the
commit, a history one commit deep, answered with a pack, which is read
here (gitformat-pack) and its tree written out. With PATHs the fetch asks
for no file (`filter blob:none`, a partial clone's), and a second one for
the files under the PATHs alone, by their names in the trees: a tenth of
a repository such as llvm-project's is not paid for with the rest.

Every object is named by the SHA-1 of what was received, the commit REV
among them, and the tree is walked by those names: what lands in DIR is
what REV names, or nothing does. A submodule is left an empty directory,
as a clone leaves it.

DIR must not exist; DIR/.myos-rev names the commit (scripts/fetch-rev.sh).
The CA bundle is SSL_CERT_FILE's, or Python's default.
"""

import hashlib
import os
import struct
import sys
import urllib.request
import zlib

COMMIT, TREE, BLOB, TAG, OFS_DELTA, REF_DELTA = 1, 2, 3, 4, 6, 7
NAMES = {COMMIT: b"commit", TREE: b"tree", BLOB: b"blob", TAG: b"tag"}


def pkt(line):
    return b"%04x" % (len(line) + 4) + line


def pkts(stream):
    """The packets of a response: bytes, or None for a flush, a delimiter
    or a response end."""
    while True:
        head = stream.read(4)
        if len(head) < 4:
            return
        n = int(head, 16)
        if n < 4:
            yield None
            continue
        body = stream.read(n - 4)
        if len(body) < n - 4:
            raise SystemExit("git-tree: the response ends inside a packet")
        yield body


def fetch_pack(url, rev, blobs=None):
    """The pack the server makes of REV, one commit deep: whole, without
    its files (blobs == []), or of the files `blobs` names alone."""
    headers = {"Git-Protocol": "version=2", "User-Agent": "git/2.0 (myos git-tree.py)"}
    req = urllib.request.Request(url + "/info/refs?service=git-upload-pack", headers=headers)
    with urllib.request.urlopen(req, timeout=60) as r:
        # Where a redirect led is where the request goes.
        base = r.geturl().split("/info/refs")[0]
        advert = r.read()
    if b"version 2" not in advert:
        raise SystemExit("git-tree: %s does not speak protocol version 2" % url)
    body = pkt(b"command=fetch\n")
    if b"object-format=" in advert:
        body += pkt(b"object-format=sha1\n")
    body += b"0001" + pkt(b"no-progress\n")
    if blobs:
        for name in blobs:
            body += pkt(b"want %s\n" % name.encode())
    else:
        body += pkt(b"deepen 1\n") + pkt(b"want %s\n" % rev.encode())
        if blobs is not None:
            if b"filter" not in advert:
                raise SystemExit("git-tree: %s has no partial fetch (filter)" % url)
            body += pkt(b"filter blob:none\n")
    body += pkt(b"done\n") + b"0000"
    headers["Content-Type"] = "application/x-git-upload-pack-request"
    headers["Accept"] = "application/x-git-upload-pack-result"
    req = urllib.request.Request(base + "/git-upload-pack", data=body, headers=headers)
    pack = bytearray()
    with urllib.request.urlopen(req, timeout=600) as r:
        in_pack = False
        for p in pkts(r):
            if p is None:
                continue
            if not in_pack:
                if p.startswith(b"ERR "):
                    raise SystemExit("git-tree: %s: %s" % (url, p[4:].decode(errors="replace").strip()))
                in_pack = p.strip() == b"packfile"
            elif p[0] == 1:
                pack += p[1:]
            elif p[0] == 3:
                raise SystemExit("git-tree: %s: %s" % (url, p[1:].decode(errors="replace").strip()))
    if not pack:
        raise SystemExit("git-tree: %s sent no pack for %s" % (url, rev))
    return bytes(pack)


def apply_delta(base, delta):
    def size(i):
        n = shift = 0
        while True:
            b = delta[i]
            i += 1
            n |= (b & 0x7F) << shift
            shift += 7
            if not b & 0x80:
                return n, i

    base_size, i = size(0)
    out_size, i = size(i)
    if base_size != len(base):
        raise SystemExit("git-tree: a delta's base has another size")
    out = bytearray()
    while i < len(delta):
        op = delta[i]
        i += 1
        if op & 0x80:
            off = n = 0
            for bit in range(4):
                if op & (1 << bit):
                    off |= delta[i] << (8 * bit)
                    i += 1
            for bit in range(3):
                if op & (0x10 << bit):
                    n |= delta[i] << (8 * bit)
                    i += 1
            out += base[off : off + (n or 0x10000)]
        elif op:
            out += delta[i : i + op]
            i += op
        else:
            raise SystemExit("git-tree: a delta with a reserved instruction")
    if len(out) != out_size:
        raise SystemExit("git-tree: a delta makes another size")
    return bytes(out)


def read_pack(pack):
    """The objects of the pack, by name: {sha1 hex: (type, data)}."""
    if pack[:4] != b"PACK" or struct.unpack(">I", pack[4:8])[0] not in (2, 3):
        raise SystemExit("git-tree: not a pack")
    if hashlib.sha1(pack[:-20]).digest() != pack[-20:]:
        raise SystemExit("git-tree: the pack's checksum does not match")
    count = struct.unpack(">I", pack[8:12])[0]
    view = memoryview(pack)
    by_offset = {}  # offset: (type, data), a delta's once its base is known
    by_name = {}
    waiting = []  # (offset, base name, delta): a base later in the pack
    pos = 12
    for _ in range(count):
        start = pos
        b = pack[pos]
        pos += 1
        kind = (b >> 4) & 7
        while b & 0x80:  # the size, which the inflated data has anyway
            b = pack[pos]
            pos += 1
        base = None
        if kind == OFS_DELTA:
            b = pack[pos]
            pos += 1
            back = b & 0x7F
            while b & 0x80:
                b = pack[pos]
                pos += 1
                back = ((back + 1) << 7) | (b & 0x7F)
            base = start - back
        elif kind == REF_DELTA:
            base = pack[pos : pos + 20].hex()
            pos += 20
        elif kind not in NAMES:
            raise SystemExit("git-tree: an object of type %d" % kind)
        z = zlib.decompressobj()
        chunks = []
        while not z.eof:
            chunk = view[pos : pos + 65536]
            if not chunk:
                raise SystemExit("git-tree: the pack ends inside an object")
            chunks.append(z.decompress(chunk))
            pos += len(chunk) - len(z.unused_data)
        data = b"".join(chunks)
        if kind == OFS_DELTA:
            kind, data = by_offset[base][0], apply_delta(by_offset[base][1], data)
        elif kind == REF_DELTA:
            if base not in by_name:
                waiting.append((start, base, data))
                continue
            kind, data = by_name[base][0], apply_delta(by_name[base][1], data)
        by_offset[start] = (kind, data)
        name = hashlib.sha1(NAMES[kind] + b" %d\0" % len(data) + data).hexdigest()
        by_name[name] = (kind, data)
    while waiting:
        left = []
        for start, base, delta in waiting:
            if base not in by_name:
                left.append((start, base, delta))
                continue
            kind, data = by_name[base][0], apply_delta(by_name[base][1], delta)
            by_offset[start] = (kind, data)
            by_name[hashlib.sha1(NAMES[kind] + b" %d\0" % len(data) + data).hexdigest()] = (kind, data)
        if len(left) == len(waiting):
            raise SystemExit("git-tree: a delta's base is not in the pack")
        waiting = left
    return by_name


def wanted(rel, paths):
    """Whether `rel` is to be written: 2 when a PATH is it or holds it
    (all of it, then), 1 when it is on the way to one (a directory)."""
    if not paths:
        return 2
    for p in paths:
        if p[0] == "!" and (rel == p[1:] or rel.startswith(p[1:] + "/")):
            return 0
    for p in paths:
        if rel == p or rel.startswith(p + "/"):
            return 2
    return 1 if any(p.startswith(rel + "/") for p in paths) else 0


def tree_entries(objects, name):
    kind, data = objects[name]
    if kind != TREE:
        raise SystemExit("git-tree: %s is not a tree" % name)
    i = 0
    while i < len(data):
        sp = data.index(b" ", i)
        nul = data.index(b"\0", sp)
        yield int(data[i:sp], 8), data[sp + 1 : nul].decode("utf-8", "surrogateescape"), data[nul + 1 : nul + 21].hex()
        i = nul + 21


def blobs_of(objects, name, rel, paths, out):
    """The names of the files under the PATHs, into `out`."""
    for mode, entry, child in tree_entries(objects, name):
        sub = rel + "/" + entry if rel else entry
        if not wanted(sub, paths):
            continue
        if mode == 0o40000:
            blobs_of(objects, child, sub, paths, out)
        elif mode != 0o160000 and wanted(sub, paths) == 2:
            out.add(child)


def write_tree(objects, name, path, rel="", paths=()):
    os.mkdir(path)
    for mode, entry, child in tree_entries(objects, name):
        sub = rel + "/" + entry if rel else entry
        if "/" in entry or entry in ("", ".", "..", ".git"):
            raise SystemExit("git-tree: a tree entry named %r" % entry)
        if not wanted(sub, paths) or (mode != 0o40000 and wanted(sub, paths) != 2):
            continue
        dest = os.path.join(path, entry)
        if mode == 0o40000:
            write_tree(objects, child, dest, sub, paths)
        elif mode == 0o160000:
            os.mkdir(dest)
        else:
            blob_kind, blob = objects[child]
            if blob_kind != BLOB:
                raise SystemExit("git-tree: %s is not a blob" % child)
            if mode == 0o120000:
                os.symlink(blob.decode("utf-8", "surrogateescape"), dest)
            else:
                with open(dest, "wb") as f:
                    f.write(blob)
                os.chmod(dest, 0o755 if mode & 0o100 else 0o644)


def main():
    if len(sys.argv) < 4:
        raise SystemExit(__doc__.split("\n\n")[0])
    url, rev, dest = sys.argv[1].rstrip("/"), sys.argv[2].lower(), sys.argv[3]
    paths = [("!" if p[0] == "!" else "") + p.lstrip("!").strip("/") for p in sys.argv[4:] if p]
    if len(rev) != 40 or any(c not in "0123456789abcdef" for c in rev):
        raise SystemExit("git-tree: %s is not a commit's name (40 hex digits)" % rev)
    if os.path.lexists(dest):
        raise SystemExit("git-tree: %s exists" % dest)
    objects = read_pack(fetch_pack(url, rev, [] if paths else None))
    if rev not in objects or objects[rev][0] != COMMIT:
        raise SystemExit("git-tree: the pack of %s has no commit %s" % (url, rev))
    commit = objects[rev][1]
    if not commit.startswith(b"tree ") or commit[45:46] != b"\n":
        raise SystemExit("git-tree: commit %s names no tree" % rev)
    part = dest.rstrip("/") + ".partial"
    if os.path.lexists(part):
        raise SystemExit("git-tree: %s exists" % part)
    root = commit[5:45].decode()
    if paths:
        blobs = set()
        blobs_of(objects, root, "", paths, blobs)
        blobs -= set(objects)
        if blobs:
            objects.update(read_pack(fetch_pack(url, rev, sorted(blobs))))
    write_tree(objects, root, part, "", paths)
    with open(os.path.join(part, ".myos-rev"), "w") as f:
        f.write(rev + "\n")
    os.rename(part, dest)


if __name__ == "__main__":
    main()
