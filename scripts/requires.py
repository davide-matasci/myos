"""What a port's build required of the ports under it, and whether they
still supply it (docs/ports.md, "Requirement records").

  requires.py record --out FILE --piece PIECE --own HASH [--headers LOG] [--library] <SPEC
  requires.py check --record FILE --piece PIECE --own HASH [--library] [--restamp] <LINES
  requires.py compact LOG PID
  requires.py chunks FILE

`record` writes the record of a build that has just ended: the headers its
compiles read of each port its key names (clang's CC_PRINT_HEADERS log),
each as the list of its declarations; the symbols its archives leave to
them; their other files; the names its build saw and the headers the
ones it read ask for. SPEC says what is whose:
`line DEP KEYLINE` (a dependency as the port's key has it), `root DEP
PATH` (an output of a port it builds against), `skip DEP PATH` (one it
only links), `own PATH` (an output of the port itself), `other PORT PATH`
(an output of any port: a header read from one that no `root` covers is
an error, of a port it is not said to build against).
`check` reads the record of an artifact and the key lines its
dependencies have now (`DEP KEYLINE`), and says whether what it required
is all still there: exit 0 when it is (the artifact can be reused), 1 with
the requirement that fails otherwise, 2 when it cannot tell. Paths are
relative to the checkout (MYOS_ROOT); a record says nothing of the
machine it was made on.
`compact` runs beside a build (while process PID lives) and keeps the
compilers' log small: see compact().
"""
import hashlib
import os
import re
import subprocess
import sys
import time

# The first line of a record. Another number when what a record holds, or
# how it is compared, changes: the records there are then none (a build).
VERSION = "myos-requires 1"
ROOT = os.environ.get("MYOS_ROOT", os.getcwd())

# ---- A header as its declarations -------------------------------------------
#
# A header is cut into chunks: a preprocessor directive, or a declaration
# at file scope (up to its `;`, or the `}` of a function's body). A header
# that only gained chunks still gives a build what it read, as long as
# what was added cannot change what was there: see compatible().

PUNCT = [
    "%:%:", "...", "<<=", ">>=", "->*", "<=>", "##", "->", "++", "--", "<<", ">>", "<=", ">=",
    "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=", "::", ".*",
]
TOKEN = re.compile(
    r"""(?P<ws>[ \t\r\f\v]+)
      | (?P<nl>\n)
      | (?P<comment>//[^\n]*|/\*.*?\*/)
      | (?P<lit>(?:u8|u|U|L)?R"(?P<d>[^()\\\s]{0,16})\(.*?\)(?P=d)"
               |(?:u8|u|U|L)?"(?:[^"\\\n]|\\.)*"
               |(?:u8|u|U|L)?'(?:[^'\\\n]|\\.)*')
      | (?P<num>\.?[0-9](?:[eEpP][+-]|[0-9A-Za-z_.'])*)
      | (?P<id>[A-Za-z_$][A-Za-z0-9_$]*)
      | (?P<punct>%s|.)
    """ % "|".join(re.escape(p) for p in PUNCT),
    re.X | re.S,
)
IDENT = re.compile(rb"[A-Za-z_$][A-Za-z0-9_$]*")
# A header asked for by name, whether it is there or not.
HAS_INCLUDE = re.compile(rb"__has_include(?:_next)?\s*\(\s*[<\"]\s*([^>\"\s]+)\s*[>\"]")
CONDITIONAL = {"if", "ifdef", "ifndef", "elif", "elifdef", "elifndef", "else", "endif"}
# What makes a `{` at file scope the body of a type or an initializer,
# not a function's: its chunk runs on to the `;`.
NOT_A_FUNCTION = {"struct", "union", "enum", "class", "typedef", "="}


class Chunk:
    """One chunk of a header. kind: `p` a declaration with its end, `u`
    tokens a directive or the end of the file cut short, `c` a conditional
    directive, `d` a #define (name: the macro's), `x` anything else that
    acts on what follows it (another directive, a linkage or namespace
    brace, a template)."""

    __slots__ = ("fp", "kind", "name", "text")

    def __init__(self, context, kind, text, name=""):
        self.kind, self.name, self.text = kind, name, text
        self.fp = hashlib.sha256(("%s\0%s\0%s" % (context, kind, text)).encode("utf-8", "surrogateescape")).hexdigest()[:12]


def chunks(data):
    """The chunks of a header's bytes, in order. Each carries the
    conditionals it stands under in its fingerprint: a chunk moved under
    another #if is another chunk."""
    text = re.sub(r"\\\r?\n", "", data.decode("utf-8", "surrogateescape"))
    out = []
    frames = []  # open conditionals: [saved (brace, paren), directive, ...]
    pending, start = [], ""  # the open declaration and the context it began in
    brace = paren = 0
    function = flagged = False  # the open `{` is a function's; NOT_A_FUNCTION seen
    line_start = True
    directive = None  # the tokens of the directive being read
    adjacent = False  # no blank before this token

    def context():
        return "\n\n".join("\n".join(f[1:]) for f in frames)

    def emit(kind, ctx=None, name="", toks=None):
        nonlocal pending, function, flagged
        toks = pending if toks is None else toks
        if toks:
            body = " ".join(toks)
            if kind == "p" and "template" in toks:
                kind = "x"
            out.append(Chunk(start if ctx is None else ctx, kind, body, name))
        if toks is pending:
            pending, function, flagged = [], False, False

    def end_directive():
        nonlocal brace, paren, directive
        toks, directive = directive, None
        if not toks:
            return
        word = toks[0]
        body = "#" + " ".join(toks)
        ctx = context()
        inside = bool(brace or paren)
        if word in ("if", "ifdef", "ifndef"):
            frames.append([(brace, paren), body])
        elif word in ("elif", "elifdef", "elifndef", "else"):
            if frames:
                brace, paren = frames[-1][0]
                frames[-1].append(body)
        elif word == "endif":
            if frames:
                frames.pop()
        if inside:
            # Inside a declaration: part of it.
            pending.append("\n" + body + "\n")
            return
        emit("u")
        if word in CONDITIONAL:
            emit("c", ctx, toks=[body])
        elif word == "define" and len(toks) > 1:
            emit("d", ctx, name=toks[1].rstrip("("), toks=[body])
        else:
            emit("x", ctx, toks=[body])

    for m in TOKEN.finditer(text):
        kind = m.lastgroup
        if kind == "ws" or kind == "comment":
            adjacent = False
            continue
        if kind == "nl":
            if directive is not None:
                end_directive()
            line_start, adjacent = True, False
            continue
        tok = m.group(kind)
        if directive is not None:
            # `#define f(x)` is not `#define f (x)`.
            if tok == "(" and adjacent and len(directive) == 2 and directive[0] == "define":
                directive[1] += "("
            else:
                directive.append(tok)
            adjacent = True
            continue
        if line_start and tok in ("#", "%:"):
            directive, line_start, adjacent = [], False, True
            continue
        line_start, adjacent = False, True
        if not pending:
            start = context()
        if tok == "{" and not brace and not paren:
            # (A linkage or namespace brace opens after a few words.)
            head = [t for t in pending if not t.startswith("\n")] if len(pending) <= 16 else []
            if head and "=" not in head and (
                (len(head) == 2 and head[0] == "extern" and head[1].startswith('"'))
                or head[0] == "namespace" or head[:2] == ["inline", "namespace"]
            ):
                # A linkage or namespace brace: what it holds is at file scope.
                pending.append(tok)
                emit("x")
                continue
            function = bool(pending) and pending[-1] == ")" and not flagged
            brace = 1
        elif tok == "{":
            brace += 1
        elif tok == "}" and not brace:
            if not paren:
                emit("u")
                emit("x", context(), toks=[tok])
                continue
        elif tok == "}":
            brace -= 1
            if not brace and not paren and function:
                pending.append(tok)
                emit("p")
                continue
        elif tok in ("(", "["):
            paren += 1
        elif tok in (")", "]"):
            paren = max(0, paren - 1)
        elif not brace and not paren and tok in NOT_A_FUNCTION:
            flagged = True
        pending.append(tok)
        if tok == ";" and not brace and not paren:
            emit("p")
    if directive is not None:
        end_directive()
    emit("u")
    return out


def compatible(old, new, seen):
    """Whether a header whose chunks were OLD (fingerprints) still gives
    its reader what it had, now that its chunks are NEW: every old chunk
    is there, in order and under the same conditionals, and what was
    added between them is inert. A declaration, or a conditional around
    added chunks, changes nothing that was there. A #define does when its
    name is one the reader's build had seen (SEEN: it may now expand);
    any other directive, a linkage or namespace brace, a template (it may
    specialize one already used) and tokens without their end may.
    Returns None when compatible, else the reason."""
    i, added = 0, []
    for c in new:
        if i < len(old) and c.fp == old[i]:
            i += 1
        else:
            added.append(c)
    if i < len(old):
        return "a declaration the build read is gone or changed%s" % near(old, new)
    # (Whichever of two equal chunks is taken for the old one, what is
    # left over is the same: a chunk's kind and name are in what it is
    # compared by.)
    for c in added:
        if c.kind == "d":
            if c.name in seen:
                return "it now defines %s, a name the build had seen" % c.name
        elif c.kind in ("x", "u"):
            return "an addition that acts on what follows it: %s" % brief(c.text)
    return None


def brief(text):
    text = " ".join(text.split())
    return text if len(text) <= 100 else text[:97] + "..."


def near(old, new):
    """Where NEW first stops being OLD, for the reason."""
    was = set(old)
    for c in new:
        if c.fp not in was and c.kind != "c":
            return " (now there: %s)" % brief(c.text)
    return ""


# ---- The names a build saw ---------------------------------------------------


class Names:
    """A Bloom filter of identifiers: every one added is found, and about
    one in a hundred of the others (which only costs a rebuild)."""

    K = 7

    def __init__(self, bits, data=None):
        self.bits = bits
        self.data = bytearray(data) if data is not None else bytearray((bits + 7) // 8)

    @classmethod
    def of(cls, names):
        f = cls(max(1024, 10 * len(names)))
        for n in names:
            for b in f._bits(n):
                f.data[b >> 3] |= 1 << (b & 7)
        return f

    def _bits(self, name):
        if isinstance(name, str):
            name = name.encode("utf-8", "surrogateescape")
        h = hashlib.blake2b(name, digest_size=16).digest()
        a, b = int.from_bytes(h[:8], "little"), int.from_bytes(h[8:], "little") | 1
        return [(a + i * b) % self.bits for i in range(self.K)]

    def __contains__(self, name):
        return all(self.data[b >> 3] & (1 << (b & 7)) for b in self._bits(name))


# ---- Files -------------------------------------------------------------------

HEADER_EXT = (".h", ".hh", ".hpp", ".hxx", ".h++", ".inl", ".ipp", ".tcc")
# A checkout's path in a file a build wrote (a pkg-config file's prefix):
# cut, as the registry's artifacts hold CI's and a local build its own.
CHECKOUT = re.compile(rb"/[^\s\"'=:;,()<>]*?/target/")


def is_header(path):
    """A file a build takes only by compiling against it: under an
    include directory, or named as one."""
    return "/include/" in path or path.endswith(HEADER_EXT)


def asked(path, asks):
    """Whether header PATH is one a `__has_include` asks for (ASKS: the
    names asked): by its name under any directory."""
    parts = path.split("/")
    return any("/".join(parts[i:]) in asks for i in range(1, len(parts)))


def scan(data, seen, asks):
    """What the bytes of a header say to a build: its identifiers, to
    SEEN (a macro of one would expand in it), and the headers it asks
    whether are there, to ASKS."""
    seen.update(IDENT.findall(data))
    asks.update(n.decode("utf-8", "surrogateescape") for n in HAS_INCLUDE.findall(data))


def is_archive(path):
    return path.endswith((".a", ".o"))


def is_tool(path):
    """A program the build host runs (`<name>-host/`): a build tool, which
    a working artifact does not require to stay as it was."""
    return "-host/" in path


def is_program(full):
    try:
        with open(full, "rb") as f:
            head = f.read(18)
    except OSError:
        return False
    return head.startswith(b"\x7fELF") and len(head) == 18 and int.from_bytes(head[16:18], sys.byteorder) in (2, 3)


def read(path):
    with open(os.path.join(ROOT, path), "rb") as f:
        return f.read()


def sha(data):
    return hashlib.sha256(data).hexdigest()


def file_hash(path):
    full = os.path.join(ROOT, path)
    if os.path.islink(full):
        return sha(b"link:" + os.fsencode(os.readlink(full)))
    return sha(CHECKOUT.sub(b"target/", read(path)))


def symbols(path, undefined=False):
    """The global symbols an archive or object defines (or leaves
    undefined), as nm names them."""
    nm = subprocess.run(
        ["nm", "-g", "-P", "-u" if undefined else "--defined-only", os.path.join(ROOT, path)],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    names = set()
    for line in nm.stdout.split(b"\n"):
        fields = line.split()
        if len(fields) >= 2 and not line.endswith(b":"):
            names.add(fields[0].decode("utf-8", "surrogateescape"))
    return names


def walk(path):
    """The files of an output (a file, or a tree), relative to the checkout."""
    full = os.path.join(ROOT, path)
    if os.path.isdir(full) and not os.path.islink(full):
        for base, dirs, files in os.walk(full):
            dirs.sort()
            for f in sorted(files):
                yield os.path.relpath(os.path.join(base, f), ROOT)
    elif os.path.lexists(full):
        yield path


def quote(path):
    return re.sub(r"[%\s]", lambda m: "%%%02x" % ord(m.group()), path)


def unquote(path):
    return re.sub(r"%([0-9a-f]{2})", lambda m: chr(int(m.group(1), 16)), path)


class Roots:
    """Who an output belongs to: the longest of the paths given that
    holds it."""

    def __init__(self):
        self.owner = {}

    def add(self, path, owner):
        self.owner[path.rstrip("/")] = owner

    def find(self, path):
        while path:
            if path in self.owner:
                return self.owner[path]
            path = os.path.dirname(path)
        return None


def logged(line):
    """A header as clang logged it, relative to the checkout when it is
    under it: an absolute path, or one relative to a build directory
    somewhere under target/ (the `../`s lead back to it)."""
    if os.path.isabs(line):
        path = os.path.normpath(line)
        root = ROOT.rstrip("/") + "/"
        return [path[len(root):]] if path.startswith(root) else []
    parts = os.path.normpath(line).split("/")
    while parts and parts[0] == "..":
        parts.pop(0)
    rest = "/".join(parts)
    return [rest, "target/" + rest] if rest else []


# ---- The compilers' log --------------------------------------------------------
#
# Every compile appends every header it reads to the log: a few thousand
# different lines, written a few thousand times each (LLVM's build, 3,800
# compiles: 2,300 lines, 275 MB; a quarter of its build tree). So the log
# is kept as three things beside each other: LOG, where the compilers
# write; LOG.<n>, parts of it moved aside; and LOG.set, the different
# lines of the parts folded so far. A build's headers are the lines of all
# three (logged_lines).

ROTATE = 8 << 20
ROUND = 15


def log_parts(log):
    base = os.path.basename(log) + "."
    try:
        names = os.listdir(os.path.dirname(log) or ".")
    except OSError:
        return []
    return sorted(os.path.join(os.path.dirname(log), n) for n in names
                  if n.startswith(base) and n[len(base):].isdigit())


def lines_of(path):
    try:
        with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
            # (Line by line: the log is large.)
            return {line.rstrip("\n") for line in f}
    except OSError:
        return set()


def logged_lines(log):
    """Every line the compiles of a build logged, or None without a log."""
    files = [p for p in [log + ".set"] + log_parts(log) + [log] if os.path.exists(p)]
    if not files:
        return None
    lines = set()
    for path in files:
        lines |= lines_of(path)
    return lines


def open_files():
    """The (device, inode) of every file a process has open; None where
    the system does not say so for every process."""
    held = set()
    try:
        pids = [p for p in os.listdir("/proc") if p.isdigit()]
    except OSError:
        return None
    if not pids:
        return None
    for pid in pids:
        try:
            fds = os.listdir("/proc/%s/fd" % pid)
        except FileNotFoundError:
            continue  # it ended
        except OSError:
            return None  # another user's: it cannot be asked
        for fd in fds:
            try:
                st = os.stat("/proc/%s/fd/%s" % (pid, fd))
            except OSError:
                continue
            held.add((st.st_dev, st.st_ino))
    return held


def compact_round(log, seen, quiet, rotate=ROTATE):
    """One round of compact(): move a large LOG aside, and fold into
    LOG.set the parts no compiler writes any more. A compiler that opened
    the log before it was moved goes on appending to the part, so a part
    is folded only when no process has had it open, and nothing was
    written to it, for two rounds in a row."""
    try:
        if os.path.getsize(log) > rotate:
            os.rename(log, "%s.%d" % (log, time.time_ns()))
    except OSError:
        pass
    held = open_files()
    for part in log_parts(log):
        try:
            st = os.stat(part)
        except OSError:
            continue
        state = (st.st_size, st.st_mtime_ns)
        if held is None or (st.st_dev, st.st_ino) in held:
            quiet.pop(part, None)
        elif quiet.get(part) != state:
            quiet[part] = state
        else:
            new = lines_of(part) - seen
            with open(log + ".set", "a", encoding="utf-8", errors="surrogateescape") as f:
                f.write("".join(line + "\n" for line in sorted(new)))
            seen |= new
            # (Stopped between the two, the part is folded again: the
            # same lines twice.)
            os.unlink(part)
            del quiet[part]


def compact(log, pid):
    """Beside a build: every ROUND seconds a round of compact_round, until
    process PID (the build's script) or the log's directory is gone.
    Stopped at any point it leaves every line in one of the three places;
    not run at all, the log is only large."""
    seen = lines_of(log + ".set")
    try:
        # A line it was stopped in the middle of is not the start of the next.
        with open(log + ".set", "rb+") as f:
            f.seek(0, os.SEEK_END)
            if f.tell():
                f.seek(-1, os.SEEK_END)
                if f.read(1) != b"\n":
                    f.write(b"\n")
    except OSError:
        pass
    quiet = {}
    while True:
        time.sleep(ROUND)
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return 0
        except OSError:
            pass
        if not os.path.isdir(os.path.dirname(log) or "."):
            return 0
        compact_round(log, seen, quiet)


# ---- record ------------------------------------------------------------------


def fail(message):
    print("requires: " + message, file=sys.stderr)
    sys.exit(2)


def record(args):
    piece, own, out = args["--piece"], args["--own"], args["--out"]
    lines, deps, skip, mine, others = [], Roots(), [], [], Roots()
    order, placed = [], []
    for raw in sys.stdin.read().splitlines():
        word, _, rest = raw.partition(" ")
        if word == "line":
            lines.append(rest)
            dep = rest.split(" ", 1)[0]
            if dep not in order:
                order.append(dep)
        elif word == "root":
            dep, path = rest.split(" ", 1)
            deps.add(path, dep)
            if "root %s %s" % (dep, quote(path.rstrip("/"))) not in placed:
                placed.append("root %s %s" % (dep, quote(path.rstrip("/"))))
            # (Also of a port the key leaves out on purpose: what was
            # read of it is required of it all the same.)
            if dep not in order:
                order.append(dep)
        elif word == "skip":
            dep, path = rest.split(" ", 1)
            skip.append(path.rstrip("/"))
            placed.append("skip %s %s" % (dep, quote(path.rstrip("/"))))
        elif word == "own":
            mine.append(rest.rstrip("/"))
        elif word == "other":
            port, path = rest.split(" ", 1)
            others.add(path, port)
        elif raw.strip():
            fail("bad line: " + raw)
    body = [VERSION, "piece " + piece, "own " + own] + ["line " + line for line in lines]
    if "--library" not in args:
        # A program links its dependencies whole: their key lines are all
        # it requires, and any change to one is a relink.
        write(out, body)
        return
    body += placed

    def skipped(path):
        return any(path == s or path.startswith(s + "/") for s in skip)

    # The headers the compiles read, by the port they are of.
    headers, strangers = {}, {}
    lines = logged_lines(args["--headers"]) if "--headers" in args else None
    if lines is None:
        fail("%s: no log of the headers its compiles read (myos_requires_begin)" % piece)
    for line in lines:
        for path in logged(line):
            if not os.path.isfile(os.path.join(ROOT, path)) or any(
                    path == m or path.startswith(m + "/") for m in mine):
                continue
            dep = deps.find(path)
            if dep is not None and not skipped(path):
                headers.setdefault(path, dep)
            elif others.find(path) is not None:
                strangers.setdefault(others.find(path), path)
    if strangers:
        fail("%s was compiled against what its key does not cover: %s" % (
            piece, ", ".join("%s (%s)" % kv for kv in sorted(strangers.items()))))
    if not headers and order:
        fail("%s: the log names no header of %s: its compiles were not logged" % (piece, ", ".join(order)))
    seen, asks = set(), set()
    for path, dep in sorted(headers.items()):
        data = read(path)
        scan(data, seen, asks)
        body.append("h %s %s %s %s" % (dep, quote(path), sha(data), " ".join(c.fp for c in chunks(data))))
    files = {}
    for root, dep in sorted(deps.owner.items()):
        files.setdefault(dep, []).extend(p for p in walk(root) if not skipped(p))
    # Its own installed headers are its interface: the ports over it
    # compile against them beside its dependencies' headers.
    for root in mine:
        for path in walk(root):
            if is_header(path):
                scan(read(path), seen, asks)
    body += ["i " + quote(name) for name in sorted(asks)]
    # The headers it did not read that are named as one it read, or that
    # one of those asks for (__has_include): there already. A header of
    # such a name that comes later may be found in the place of the one
    # read, or change what the one that asks declares.
    read_names = {os.path.basename(path) for path in headers}
    for dep in order:
        for path in sorted(files.get(dep, [])):
            if is_header(path) and path not in headers and (
                    os.path.basename(path) in read_names or asked(path, asks)):
                body.append("n %s %s" % (dep, quote(path)))
    # What its own archives leave undefined, and which archive of a
    # dependency defines it.
    defined, undefined = set(), set()
    for root in mine:
        for path in walk(root):
            if is_archive(path):
                defined |= symbols(path)
                undefined |= symbols(path, undefined=True)
    undefined -= defined
    for dep in order:
        for path in sorted(files.get(dep, [])):
            if is_archive(path):
                names = sorted(undefined & symbols(path))
                if names:
                    undefined -= set(names)
                    body.append("s %s %s %s" % (dep, quote(path), " ".join(names)))
    # Their other files (the pkg-config files, the data), whole: nothing
    # says which of them the build read.
    for dep in order:
        for path in sorted(files.get(dep, [])):
            full = os.path.join(ROOT, path)
            if is_header(path) or is_archive(path) or is_tool(path):
                continue
            if not os.path.islink(full) and is_program(full):
                continue
            body.append("f %s %s %s" % (dep, quote(path), file_hash(path)))
    names = Names.of(seen)
    body.append("names %d %s" % (names.bits, bytes(names.data).hex()))
    write(out, body)


def write(path, body):
    tmp = "%s.tmp.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write("\n".join(body) + "\n")
    os.replace(tmp, path)


# ---- check -------------------------------------------------------------------


def load(path):
    try:
        with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
            body = f.read().splitlines()
    except OSError:
        return None
    if not body or body[0] != VERSION:
        return None
    return body


def check(args):
    body = load(args["--record"])
    if body is None:
        print("no record of what its build required")
        return 1
    now = {}
    for raw in sys.stdin.read().splitlines():
        if raw.strip():
            dep, line = raw.split(" ", 1)
            now.setdefault(dep, []).append(line)
    was, items, names, own, piece, library = {}, [], None, "", "", False
    roots, skip, asks = {}, [], set()
    for raw in body[1:]:
        word, _, rest = raw.partition(" ")
        if word == "own":
            own = rest
        elif word == "piece":
            piece = rest
        elif word == "line":
            dep, line = rest.split(" ", 1)
            was.setdefault(dep, []).append(line)
        elif word == "root":
            dep, path = rest.split(" ", 1)
            roots.setdefault(dep, []).append(unquote(path))
        elif word == "skip":
            skip.append(unquote(rest.split(" ", 1)[1]))
        elif word in ("h", "n", "f", "s"):
            items.append((word, rest.split(" ")))
        elif word == "i":
            asks.add(unquote(rest))
        elif word == "names":
            bits, data = rest.split(" ", 1)
            names = Names(int(bits), bytes.fromhex(data))
            library = True
        else:
            print("its record has a line this check does not know: %s" % brief(raw))
            return 1
    if piece != args["--piece"]:
        print("the record is of %s" % (piece or "nothing"))
        return 1
    if library != ("--library" in args):
        print("its record is not whole")
        return 1
    if own != args["--own"]:
        print("its own sources changed")
        return 1
    if any(line.startswith("dep-hash-unknown:") for lines in now.values() for line in lines):
        print("the outputs of a port it builds against are not known")
        return 1
    if sorted(was) != sorted(now):
        print("the ports its key names changed")
        return 1
    changed = [dep for dep in was if sorted(was[dep]) != sorted(now[dep])]
    if not library:
        if changed:
            print("%s changed, which it links whole" % ", ".join(changed))
            return 1
        return 0
    cache = {}
    known = {unquote(fields[1]) for word, fields in items if word in ("h", "n")}
    read_names = {os.path.basename(unquote(fields[1])) for word, fields in items if word == "h"}
    # Every requirement, also of a port whose line is what it was: the
    # lines say where to look first, the files what is there.
    for word, fields in items:
        dep, path = fields[0], unquote(fields[1])
        if word == "n":
            continue
        full = os.path.join(ROOT, path)
        if not os.path.lexists(full):
            print("%s: %s is gone" % (dep, path))
            return 1
        if word == "h":
            data = read(path)
            if sha(data) == fields[2]:
                continue
            why = compatible(fields[3:], chunks(data), names)
            if why:
                print("%s: %s: %s" % (dep, path, why))
                return 1
        elif word == "f":
            if file_hash(path) != fields[2]:
                print("%s: %s changed" % (dep, path))
                return 1
        else:
            if path not in cache:
                cache[path] = symbols(path)
            gone = [n for n in fields[2:] if n not in cache[path]]
            if gone:
                print("%s: %s no longer defines %s" % (
                    dep, path, ", ".join(gone[:5]) + (" (and %d more)" % (len(gone) - 5) if len(gone) > 5 else "")))
                return 1
    # A header that was not there: named as one the build read, a compile
    # may now find it first; one a header the build read asks for
    # (__has_include), that header now declares something else.
    for dep in sorted(roots):
        for root in roots[dep]:
            for path in walk(root):
                if (not is_header(path) or path in known
                        or any(path == s or path.startswith(s + "/") for s in skip)):
                    continue
                if os.path.basename(path) in read_names:
                    print("%s: %s is new, and named as a header the build read" % (dep, path))
                    return 1
                if asked(path, asks):
                    print("%s: %s is new, and a header the build read asks whether it is there" % (dep, path))
                    return 1
    if changed:
        print("%s changed, and still %s what its build required" % (
            ", ".join(changed), "supplies" if len(changed) == 1 else "supply"))
    if "--restamp" in args and changed:
        # Good for the dependencies as they are now.
        keep = [raw for raw in body if not raw.startswith("line ")]
        fresh = ["line %s %s" % (dep, line) for dep in was for line in now[dep]]
        write(args["--record"], keep[:3] + fresh + keep[3:])
    return 0


def main(argv):
    if len(argv) < 2 or argv[1] not in ("record", "check", "compact", "chunks") or (
            argv[1] == "compact" and len(argv) != 4):
        print(__doc__, file=sys.stderr)
        return 2
    if argv[1] == "compact":
        return compact(argv[2], int(argv[3]))
    if argv[1] == "chunks":
        with open(argv[2], "rb") as f:
            for c in chunks(f.read()):
                print(c.fp, c.kind + (":" + c.name if c.name else ""), brief(c.text))
        return 0
    args, rest = {}, argv[2:]
    while rest:
        flag = rest.pop(0)
        if flag in ("--library", "--restamp"):
            args[flag] = True
        elif rest:
            args[flag] = rest.pop(0)
        else:
            fail("no value for " + flag)
    return record(args) or 0 if argv[1] == "record" else check(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
