#!/usr/bin/env python3
"""The compiler of a build that is being recorded (scripts/requires.py;
docs/ports.md, "Requirement records").

  requires-cc.py DIR TOOL ARG...

Stands where a build finds clang (the name it is run by is TOOL's), in a
directory that stands for DIR, the one a clang is in
(myos_requires_mirror, scripts/myos-c-userspace-lib.sh): it runs the
clang that is next in PATH, or DIR's when it is run by its own path, and
where a build is being recorded (MYOS_LINK_LOG) keeps what the compile
read while it is still there. A
configure script's probe is written over by the next one and gone when
the build ends, a build tree is removed with the headers it generated:
the record is written after both, from what is kept here.

  LOG/src/<sha256>     every source compiled, as it was
  LOG/hdr/<ident>      every header read (a hard link; of one outside the
                       checkout, an empty file: it stays where it is)
  LOG/headers.kept     `<ident> <path>`, once for each of them
  LOG/options          the compiles (clang's CC_PRINT_OPTIONS lines), each
                       with its source's kept copy for its source
  LOG/dir/<hash>       `<w|r> <made> <path>`: a directory a compile wrote
                       to or read from, and when it was made
  LOG/obj/<sha256>     (empty) every file a compile made under the
                       checkout: an object of this build

A source read from standard input (`clang -x c -`) is read here first,
kept, and given to the compiler: only when clang itself says, asked what
it would run (`-###`), that it would read it.

Nothing here changes what the compile makes, and a compile is never
failed for what could not be kept: LOG/not-kept-cc then says so, and the
record takes nothing for known.
"""
import hashlib
import os
import sys
import time


def find(name, skip):
    """The program NAME in PATH that is not one under the directory SKIP
    (the watch's own, by whichever link)."""
    for d in os.environ.get("PATH", "").split(os.pathsep):
        path = os.path.join(d or ".", name)
        if os.path.isfile(path) and os.access(path, os.X_OK) and not os.path.realpath(path).startswith(skip):
            return path
    return None


def stands_for(real_dir, tool):
    """The clang that TOOL, the watch's, runs. Found by its name in PATH
    (a link to it in the directory a watched build has first there), the
    next one of that name; run by its own path, in the directory that
    stands for REAL_DIR (what a build makes of where its compiler is),
    the one of its name there."""
    name, mine = os.path.basename(tool), os.path.realpath(tool)
    if os.path.realpath(os.path.dirname(tool) or ".") == os.path.dirname(mine):
        return os.path.join(real_dir, name)
    root = os.environ.get("MYOS_ROOT")
    skip = os.path.join(os.path.realpath(root), "target", ".myos-build") if root else os.path.dirname(mine)
    return find(name, skip + os.sep) or os.path.join(real_dir, os.path.basename(mine))


def words(line):
    """The arguments of a line of clang's log, each in quotes."""
    out, i, n = [], 0, len(line)
    while i < n:
        if line[i] != '"':
            i += 1
            continue
        i += 1
        word = []
        while i < n and line[i] != '"':
            if line[i] == "\\" and i + 1 < n:
                i += 1
            word.append(line[i])
            i += 1
        i += 1
        out.append("".join(word))
    return out


def quoted(word):
    return '"%s"' % word.replace("\\", "\\\\").replace('"', '\\"')


def made(path):
    """When a directory was made (nanoseconds), or `-` where the system
    does not say (statx's birth time; as in scripts/requires.py)."""
    try:
        import ctypes  # (here: few compiles are the first of a directory)
        buf = ctypes.create_string_buffer(256)
        if ctypes.CDLL(None, use_errno=True).statx(-100, os.fsencode(path), 0, 0x800, buf) != 0:
            return "-"
        if not int.from_bytes(buf.raw[0:4], "little") & 0x800:
            return "-"
        return str(int.from_bytes(buf.raw[80:88], "little", signed=True) * 10 ** 9
                   + int.from_bytes(buf.raw[88:92], "little"))
    except (OSError, AttributeError, ImportError):
        return "-"


def once(path, text):
    """PATH with TEXT, when it is not there yet; whether it was written."""
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    except FileExistsError:
        return False
    with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write(text)
    return True


def append(path, text):
    # (One write: the lines of two compiles do not mix.)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
    try:
        os.write(fd, text.encode("utf-8", "surrogateescape"))
    finally:
        os.close(fd)


def note_dir(log, kind, path, root):
    """A directory under the checkout a compile wrote to (`w`) or read
    from (`r`), once."""
    d = os.path.dirname(path)
    if not (d + "/").startswith(root):
        return
    name = hashlib.blake2b(("%s %s" % (kind, d)).encode("utf-8", "surrogateescape"), digest_size=16).hexdigest()
    place = os.path.join(log, "dir", name)
    if not os.path.exists(place):
        once(place, "%s\t%s\t%s\n" % (kind, made(d), d))


def keep_object(log, path, root):
    """That the file PATH is one a compile of this build made."""
    if not path.startswith(root) or not os.path.isfile(path):
        return
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    once(os.path.join(log, "obj", h.hexdigest()), "")


def keep_source(log, path):
    """The copy of the source PATH as it is now, or None."""
    try:
        with open(path, "rb") as f:
            data = f.read()
    except OSError:
        return None
    place = os.path.join(log, "src", hashlib.sha256(data).hexdigest())
    if not os.path.exists(place):
        tmp = "%s.tmp.%d" % (place, os.getpid())
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, place)
    return place


def keep_header(log, path, root):
    """The header PATH as it is now, in LOG/hdr; its line for
    LOG/headers.kept when this compile is the first to read it."""
    st = os.stat(path)
    ident = "%d.%d.%d.%d" % (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
    place = os.path.join(log, "hdr", ident)
    if not path.startswith(root):
        return "- %s\n" % path if once(place, "") else ""
    try:
        os.link(path, place)
    except FileExistsError:
        return ""
    except OSError:
        # (Another file system, or a file that is not ours to link.)
        tmp = "%s.tmp.%d" % (place, os.getpid())
        with open(path, "rb") as src, open(tmp, "wb") as dst:
            dst.write(src.read())
        os.utime(tmp, ns=(st.st_atime_ns, st.st_mtime_ns))
        if os.path.exists(place):
            os.unlink(tmp)
            return ""
        os.replace(tmp, place)
    return "%s %s\n" % (ident, path)


def reads_stdin(real, args):
    """Whether clang run with ARGS compiles its standard input: what it
    says it would run has a compile of `-`."""
    r, w = os.pipe()
    try:
        null = os.open(os.devnull, os.O_RDWR)
        try:
            pid = os.posix_spawn(real, [real, "-###"] + args, os.environ, file_actions=[
                (os.POSIX_SPAWN_DUP2, null, 0), (os.POSIX_SPAWN_DUP2, null, 1),
                (os.POSIX_SPAWN_DUP2, w, 2), (os.POSIX_SPAWN_CLOSE, r)])
        finally:
            os.close(null)
    except OSError:
        os.close(r)
        os.close(w)
        return False
    os.close(w)
    said = []
    with os.fdopen(r, "rb") as f:
        said = f.read().decode("utf-8", "surrogateescape").splitlines()
    os.waitpid(pid, 0)
    found = False
    for line in said:
        if '"-cc1"' in line:
            a = words(line)
            found = found or any(a[i] == "-x" and a[i + 2] == "-" for i in range(len(a) - 2))
    return found


def keep(log, cwd, options, headers, stdin=None):
    """What the compiles of one run of clang read: OPTIONS and HEADERS
    are the two logs it wrote, STDIN the file its standard input was."""
    root = os.environ.get("MYOS_ROOT", "").rstrip("/") + "/"
    for sub in ("src", "hdr", "dir", "obj"):
        os.makedirs(os.path.join(log, sub), exist_ok=True)
    try:
        with open(options, "r", encoding="utf-8", errors="surrogateescape") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        lines = []  # (it ran nothing: a question, --version)
    out = []
    for line in lines:
        if '"-cc1"' not in line and '"-cc1as"' not in line:
            continue
        args = words(line)
        # (Its paths are from where it ran, whatever directory it was
        # told to say it ran in: -fdebug-compilation-dir.)
        where = cwd
        for i, a in enumerate(args[:-1]):
            if a == "-o" and args[i + 1] != "-":
                wrote = os.path.normpath(os.path.join(where, args[i + 1]))
                note_dir(log, "w", wrote, root)
                keep_object(log, wrote, root)
        if '"-cc1"' not in line:
            continue
        inputs = [i + 2 for i, a in enumerate(args[:-2]) if a == "-x"]
        if len(inputs) == 1 and (args[inputs[0]] != "-" or stdin):
            source = stdin if args[inputs[0]] == "-" else os.path.normpath(os.path.join(where, args[inputs[0]]))
            kept = keep_source(log, source)
            if kept is not None:
                if source != stdin:
                    note_dir(log, "r", source, root)
                args[inputs[0]] = kept
                line = " ".join(quoted(a) for a in args)
        # (A source that could not be kept stays as it was named: the
        # record reads it where it is, or knows that it could not.)
        out.append(line + "\n")
    if out:
        append(os.path.join(log, "options"), "".join(out))
    try:
        with open(headers, "r", encoding="utf-8", errors="surrogateescape") as f:
            read = f.read().splitlines()
    except FileNotFoundError:
        read = []
    new = []
    for line in dict.fromkeys(read):
        path = os.path.normpath(os.path.join(cwd, line))
        try:
            got = keep_header(log, path, root)
        except OSError:
            # (Gone since the compile read it: as a compile nothing
            # watched logs it, for the record to find or miss.)
            append(os.path.join(log, "headers"), path + "\n")
            continue
        if got:
            new.append(got)
            note_dir(log, "r", path, root)
    if new:
        append(os.path.join(log, "headers.kept"), "".join(new))


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    tool, args = argv[2], argv[3:]
    real = stands_for(argv[1], tool)
    log = os.environ.get("MYOS_LINK_LOG")
    if not log or not os.path.isdir(log):
        os.execv(real, [real] + args)
    base = os.path.join(log, "cc.%d.%d" % (os.getpid(), time.time_ns()))
    env = dict(os.environ)
    env.update(CC_PRINT_OPTIONS="1", CC_PRINT_OPTIONS_FILE=base + ".options",
               CC_PRINT_HEADERS="1", CC_PRINT_HEADERS_FILE=base + ".headers")
    cwd, stdin, actions = os.getcwd(), None, []
    try:
        if "-" in args and not os.isatty(0) and reads_stdin(real, args):
            stdin = base + ".stdin"
            with open(stdin, "wb") as f:
                while True:
                    data = os.read(0, 1 << 16)
                    if not data:
                        break
                    f.write(data)
            actions = [(os.POSIX_SPAWN_OPEN, 0, stdin, os.O_RDONLY, 0)]
    except OSError:
        stdin, actions = None, []
    try:
        pid = os.posix_spawn(real, [real] + args, env, file_actions=actions)
    except OSError as e:
        print("%s: %s: %s" % (tool, real, e), file=sys.stderr)
        return 126
    try:
        while True:
            try:
                _, status = os.waitpid(pid, 0)
                break
            except InterruptedError:
                continue
    except KeyboardInterrupt:
        return 130
    try:
        keep(log, cwd, base + ".options", base + ".headers", stdin)
    except Exception as e:  # pylint: disable=broad-except
        # The build goes on: its record takes nothing for known.
        try:
            append(os.path.join(log, "not-kept-cc"), "%s: %r\n" % (" ".join(args[:40]), e))
        except OSError:
            pass
    for path in (base + ".options", base + ".headers", base + ".stdin"):
        try:
            os.unlink(path)
        except OSError:
            pass
    if os.WIFSIGNALED(status):
        return 128 + os.WTERMSIG(status)
    return os.WEXITSTATUS(status)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
