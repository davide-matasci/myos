#!/usr/bin/env python3
"""What a port's build required of the ports under it, and whether they
still supply it (docs/ports.md, "Requirement records").

  requires.py record --out FILE --piece PIECE --own HASH --key KEY [--build DIR --store DIR --before FILE] <SPEC
  requires.py check --record FILE --piece PIECE --own HASH [--store DIR] <SPEC
  requires.py link TOOL ARG...
  requires.py opens DIR PID <SPEC
  requires.py compact LOG PID
  requires.py carry RECORD FILE
  requires.py carry-log LOG FILE
  requires.py chunks FILE

`record` writes the record of a build that has just ended. Of each port
its key names: the headers its compiles read, each as the list of its
declarations with the names they declare; the symbols its archives
leave to them; their other files, whole the ones the build opened; the
names its build named in its own files (its sources, its headers, its
flags) and the headers they ask for. What the compiles read is what
their compiler kept in DIR as each ran (scripts/requires-cc.py: the
sources, the headers, the objects made); a compile by another compiler
is read from clang's logs there (CC_PRINT_HEADERS, CC_PRINT_OPTIONS),
where its files still are. Of
its own outputs: every link
that made a program of them (`link`, below, kept each in DIR), proved
by running it again, with the inputs that are the port's own kept in
the store; the files that are copies of a dependency's; the programs
no kept link makes; every other file it made, which has to be there
for the record to speak. SPEC says what is whose: `line KEYLINE` (a
dependency as the port's key has it), `root PIECE PATH` (an output of
a port the key names), `own PATH` (an output of the port itself),
`other PORT PATH` (an output of any other port), `image HASH` (the CI
image, as the key has it).
`check` reads the record of an artifact and the same SPEC as it is now,
and says in one line what the artifact needs, the reason after it:
`reuse` (what it required is all still there), `relink` or `repackage`
(it is, and the programs that link a changed file were linked again
from the store, the copies of a changed file copied again and those
that were gone put back: done, and the record is of the dependencies
as they are now), exit 0; `recompile`
with the requirement that fails, exit 1; exit 3 when the links need a
store that is not there. Paths are relative to the checkout (MYOS_ROOT);
a record says nothing of the machine it was made on.
`link` stands where a build finds its linker (the name it is run by is
TOOL's): it runs the linker, and where a build is being recorded
(MYOS_LINK_LOG) keeps what the link read and how it was run.
`opens` runs beside a build (while process PID lives) and writes to DIR
which of the dependencies' other files were opened: see watch_opens().
`compact` runs beside a build (while process PID lives) and keeps the
compilers' log small: see compact().
`carry` adds to FILE what RECORD requires of headers and other files,
before a build that replaces it: a build in a tree it kept compiles
what changed, and its log is of those compiles alone (`record --before
FILE` requires both, unless the build is seen to have started from
nothing: from_nothing()). `carry-log` does the same with the log of a
build that did not end with a record.
"""
import hashlib
import json
import os
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import time

# The first line of a record. Another number when what a record holds, or
# how it is compared, changes: the records there are then none (a build).
VERSION = "myos-requires 7"
ROOT = os.environ.get("MYOS_ROOT", os.getcwd())

# ---- A header as its declarations -------------------------------------------
#
# A header is cut into chunks: a preprocessor directive, or a declaration
# at file scope (up to its `;`, or the `}` of a function's body). A header
# whose chunks came, went or changed still gives a build what it read, as
# long as the build used nothing of them: see changes() and reach().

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
# What makes a declaration more than itself to the ones after it: a
# template (it may specialize one already used), a pragma said as an
# operator (`_Pragma("pack(1)")`), a name brought in from elsewhere
# (`using`), another name for a symbol (an `asm` label); and an operator
# declared outside a class (operator_at_top()), which an expression takes
# without a name.
ACTS = {"template", "_Pragma", "using", "asm", "__asm", "__asm__"}
OPENS = {"if", "ifdef", "ifndef"}


class Chunk:
    """One chunk of a header. kind: `p` a declaration with its end, `u`
    tokens a directive or the end of the file cut short, `c` a conditional
    directive, `d` a #define (name: the macro's), `x` anything else that
    acts on what follows it (another directive, a linkage or namespace
    brace, a declaration with one of ACTS)."""

    __slots__ = ("fp", "kind", "name", "text")

    def __init__(self, context, kind, text, name=""):
        self.kind, self.name, self.text = kind, name, text
        self.fp = hashlib.sha256(("%s\0%s\0%s" % (context, kind, text)).encode("utf-8", "surrogateescape")).hexdigest()[:12]


def operator_at_top(toks):
    """Whether the declaration of TOKS declares an operator outside the
    braces of a class: `a == b` takes it and names nothing (one inside
    them is taken of an object of the class, which something names)."""
    depth = 0
    for t in toks:
        if t == "{":
            depth += 1
        elif t == "}":
            depth -= 1
        elif t == "operator" and depth <= 0:
            return True
    return False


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
            if kind == "p" and (not ACTS.isdisjoint(toks) or operator_at_top(toks)):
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


def word_of(chunk):
    """The directive of a conditional chunk (`ifdef`, `else`, ...)."""
    return chunk.text[1:].split(" ", 1)[0] if chunk.kind == "c" else ""


def pasted(name, seen):
    """Whether NAME can be made with `##` of two or three names the build
    had seen (after the first, of a number too): a header that pastes
    may test or expand a name no header spells."""
    def part(text, first):
        return text in seen or (not first and text.isdigit())

    for a in range(1, len(name)):
        if not part(name[:a], True):
            continue
        if part(name[a:], False):
            return True
        for b in range(a + 1, len(name)):
            if part(name[a:b], False) and part(name[b:], False):
                return True
    return False


# The attributes that put a function or an object in every object file
# whose compile reads it, named there or not.
KEEPS = frozenset(w for a in ("constructor", "destructor", "used", "retain", "alias", "ifunc") for w in (a, "__%s__" % a))


def makes(text):
    """Whether the declaration TEXT may put something in every object
    whose compile reads it, named there or not: a function with its body
    that is neither static nor inline, a variable that is defined (in
    C++ one may be constructed when the program starts, and it names
    what its type is made of). Not so a typedef, a prototype, an
    `extern`, an assertion, a struct, union or enum by itself, and a
    function that is static or inline, which is in an object only when
    something there names it (but one an attribute keeps or runs:
    `constructor`, `used`, `alias`). A macro said by itself (`DECLARE(x);`)
    reads as a prototype and is taken for a declaration, as the ones the
    headers here are full of are (GLib's): what it declares is asked by
    its names, as a prototype's is."""
    toks = [t for t in text.split(" ") if t and not t.startswith("\n")]
    top, depth = [], 0
    for i, t in enumerate(toks):
        # (A name in parentheses of its own, before its parameters, is
        # the name: `int (f)(int);`.)
        if not depth and t == "(" and toks[i + 2:i + 4] == [")", "("]:
            top.append(toks[i + 1])
            depth += 1
        elif t in CLOSES:
            if not depth:
                top.append(t)
            depth += 1
        elif t in (")", "]", "}"):
            depth = max(0, depth - 1)
        elif not depth:
            top.append(t)
    words = [t for t in top if t not in ("(", "[", "{", ";")]
    if not words or "typedef" in words or words[0] in ("static_assert", "_Static_assert"):
        return False
    # (Said to be kept, run or another symbol's name: in the object
    # whatever names it.)
    if KEEPS & set(toks) and {"__attribute__", "__attribute", "["} & set(toks):
        return True
    if text.endswith("}"):
        # (`extern inline` is the one definition of C99's inline, and
        # none at all to GNU C before it: nothing says which is meant.)
        if "extern" in words and {"inline", "__inline", "__inline__"} & set(words):
            return True
        return not {"static", "inline", "__inline", "__inline__", "constexpr", "consteval"} & set(words)
    if "=" in words:
        return True
    if "extern" in words:
        return False
    # What stands before the first parentheses that are not an
    # attribute's: a name, for a prototype (a type, for a variable that
    # holds a function's address).
    for i, t in enumerate(top):
        if t == "(" and i and top[i - 1] not in TAKES:
            name = top[i - 1]
            return not (IDENT.fullmatch(name.encode("utf-8", "surrogateescape")) and name not in WORDS)
    # No parentheses: a tag by itself (`struct s;`, `struct s { ... };`,
    # `enum e { ... } __attribute__((...));`), or a variable.
    for i, t in enumerate(top):
        if t in TAGS:
            rest = top[i + 1:]
            if "{" in rest:
                rest = rest[rest.index("{") + 1:]
            elif ":" in rest:
                return False  # (`enum e : int;`)
            rest = [r for r in rest if r not in WORDS and r not in TAKES and r not in ("(", "[", "{", ";")]
            # (Without its braces, the first of them is the tag's name.)
            return bool(rest if "{" in top[i + 1:] else rest[1:])
    return True


def nh(name):
    """A name as a record holds it, and as the names a build saw are
    kept by (Names): eight hex digits. (Two names of one hash are taken
    for one, which only costs a rebuild.)"""
    if isinstance(name, str):
        name = name.encode("utf-8", "surrogateescape")
    return hashlib.blake2b(name, digest_size=4).hexdigest()


def said(chunk):
    """A chunk as an `h` line holds it: its fingerprint, and for a
    declaration or a #define `=` and the names it declares (nh), which
    say who a change to it reaches (changes(), reach()). A chunk that
    acts on what follows it, and a definition every compile that reads
    it makes its own (makes(): the object holds it, named or not), is
    its fingerprint alone: it may neither change nor go."""
    if chunk.kind == "d":
        names = [chunk.name]
    elif chunk.kind == "p" and not makes(chunk.text):
        names = declares(chunk.text)
    else:
        return chunk.fp
    return chunk.fp + "=" + ",".join(sorted(nh(n) for n in names))


def unsaid(fields):
    """The chunks of an `h` line: [(fingerprint, the names it declares or
    None)]."""
    out = []
    for field in fields:
        fp, eq, names = field.partition("=")
        out.append((fp, tuple(n for n in names.split(",") if n) if eq else None))
    return out


def changes(old, new):
    """What became of a header whose chunks were OLD (unsaid()), now that
    they are NEW: (None, {the hash of a name: (the name or None, what
    became of it)}) for the names whose declarations were added, changed
    or taken away, or (the reason, None) when the header changed in a way
    no name tells the reach of. The old chunks that are still there are
    so in order and under the same conditionals; between them a
    declaration or a #define may have come, gone or changed (to the
    compiles that use none of its names it is the header it was:
    reach()), and a conditional around added chunks alone changes
    nothing that was there. Any other directive, a linkage or namespace
    brace, a declaration that acts on the ones after it (ACTS) and tokens
    without their end may neither come nor go; nor may a definition come
    that every compile reading the header makes its own (makes())."""
    # Each conditional of NEW with its #endif.
    close, stack = {}, []
    for j, c in enumerate(new):
        word = word_of(c)
        if word in OPENS:
            stack.append(j)
        elif word and not stack:
            return "its conditionals do not pair: %s" % brief(c.text), None
        elif word == "endif":
            close[stack.pop()] = j
    if stack:
        return "its conditionals do not pair: %s" % brief(new[stack[-1]].text), None
    added, gone = [], []

    def find(i, fp):
        """Where FP is in OLD from I on, past chunks that may go (their
        names are known); None when it is not there before one that may
        not."""
        while i < len(old) and old[i][0] != fp and old[i][1] is not None:
            i += 1
        return i if i < len(old) and old[i][0] == fp else None

    def follow(j, end, i, take):
        """NEW[j:end] against OLD from I: the I after it, or None when a
        branch of the conditional they are in was not there. A
        conditional is one that was there as a whole (its #if, what was
        under it, its #else and its #endif are the old ones, in order)
        or an added one, nothing under which is taken for an old chunk
        (TAKE false): a chunk says under which conditions it stands, not
        which #if of two that say the same it is under, and an old
        declaration under an added #if may be one the compiler no
        longer reads."""
        while j < end:
            c = new[j]
            word = word_of(c)
            at = find(i, c.fp) if take else None
            if word in OPENS:
                k = close[j]
                if at is not None:
                    marks = len(added), len(gone)
                    gone.extend(old[i:at])
                    got = follow(j + 1, k, at + 1, True)
                    last = find(got, new[k].fp) if got is not None else None
                    if last is not None:
                        gone.extend(old[got:last])
                        i, j = last + 1, k + 1
                        continue
                    del added[marks[0]:]
                    del gone[marks[1]:]
                added.append(c)
                follow(j + 1, k, i, False)
                added.append(new[k])
                j = k + 1
                continue
            if at is not None:
                gone.extend(old[i:at])
                i = at + 1
            elif word and take:
                return None
            else:
                added.append(c)
            j += 1
        return i

    gone.extend(old[follow(0, len(new), 0, True):])
    if any(names is None for _, names in gone):
        return "a declaration the build read, or a definition it made its own, is gone or changed%s" % near(
            [fp for fp, _ in old], new), None
    found = {}
    for c in added:
        if c.kind in ("x", "u"):
            return "an addition that acts on what follows it: %s" % brief(c.text), None
        if c.kind == "d":
            found[nh(c.name)] = (c.name, "it now defines %s" % c.name, "")
        elif c.kind == "p":
            if makes(c.text):
                return "a definition every compile that reads it makes its own came or changed: %s" % brief(c.text), None
            for name in sorted(declares(c.text)):
                found.setdefault(nh(name), (name, "it now declares %s" % name, ": %s" % brief(c.text)))
    for _, names in gone:
        for name in names:
            found.setdefault(name, (None, "it no longer declares a name", ""))
    return None, found


class Read:
    """The headers a build read, as they are now: who names what."""

    def __init__(self, headers):
        self.headers = headers  # [(dependency, path)]
        self.ids, self.hashes, self.cut = {}, {}, {}

    def names(self, path):
        """The identifiers in header PATH."""
        if path not in self.ids:
            try:
                self.ids[path] = set(IDENT.findall(read(path)))
            except OSError:
                self.ids[path] = set()
        return self.ids[path]

    def naming(self, name):
        """(dependency, path, chunk, the hashes of the names in it) of
        every chunk that names the name of hash NAME."""
        for dep, path in self.headers:
            if path not in self.hashes:
                self.hashes[path] = {nh(i) for i in self.names(path)}
            if name not in self.hashes[path]:
                continue
            if path not in self.cut:
                self.cut[path] = [(c, {nh(i) for i in IDENT.findall(c.text.encode("utf-8", "surrogateescape"))})
                                  for c in chunks(read(path))]
            for c, inside in self.cut[path]:
                if name in inside:
                    yield dep, path, c, inside

    def __contains__(self, name):
        if isinstance(name, str):
            name = name.encode("utf-8", "surrogateescape")
        return any(name in self.names(path) for _, path in self.headers)


def reach(found, headers, used):
    """Whether a change to the declarations of the names FOUND ({hash:
    (name or None, the header, what became of it, the declaration)})
    reaches what a build compiled: None, or the reason. USED: the names
    in the build's own sources and headers and in its flags (Seen).
    HEADERS: the headers it read ([(dependency, path)], as they are now).
    A name reaches the build when the build's own files spell it; when a
    conditional, a directive or a declaration that acts on what follows
    it in a header it read does, or a definition every compile that
    reads the header makes its own (makes()); when a declaration or a
    #define of such
    a header does, by the names that one declares in turn (a struct that
    holds the one that changed, a macro that expands to it); or when a
    `##` of the names the build read could make it, where one pastes."""
    def told(entry, more):
        return "%s: %s%s%s" % (entry[1], entry[2], entry[3], more)

    for key in sorted(found):
        if used.has(key):
            name, where, how, tail = found[key]
            return "%s: %s%s%s" % (where, how, ", a name the build had seen" if name else " the build had seen", tail)
    read_ = Read(headers)
    work, done = sorted(found), set()
    while work:
        key = work.pop()
        for dep, path, c, inside in read_.naming(key):
            if (path, c.fp) in done:
                continue
            done.add((path, c.fp))
            if c.kind == "x" and re.match(r"#include (<|\")", c.text):
                continue  # (a header's name is no name)
            if c.kind in ("c", "x", "u") or (c.kind == "p" and makes(c.text)):
                return told(found[key], "; `%s` in %s names it" % (brief(c.text), path))
            for name in [c.name] if c.kind == "d" else sorted(declares(c.text)):
                new = nh(name)
                if new in found:
                    continue
                found[new] = (name,) + found[key][1:]
                if used.has(new):
                    return told(found[key], "; %s (%s), a name the build had seen, is declared with it" % (name, path))
                work.append(new)
    if used.has(nh("##")):
        class Parts:
            def __contains__(self, name):
                return name in used or name in read_

        parts = Parts()
        for key in sorted(found):
            name = found[key][0]
            if name is None:
                return told(found[key], "; a ## of what the build read may have made it")
            if pasted(name, parts):
                return told(found[key], "; a ## of what the build read could make %s" % name)
    return None


# The words of a declaration that are no name it declares: the specifiers
# and qualifiers of C and C++, and the words an attribute or an assertion
# is said with (what those take is in parentheses). TYPES: the ones that
# are a type by themselves.
TYPES = frozenset("""
    auto bool char char8_t char16_t char32_t decltype double float int long short signed typeof typeof_unqual
    unsigned void wchar_t _Bool _Complex __int128 __float128 __typeof__ __typeof __builtin_va_list
""".split())
WORDS = TYPES | frozenset("""
    alignas class const consteval constexpr constinit enum explicit extern final friend inline mutable noexcept
    override register restrict static static_assert struct thread_local throw typedef typename union virtual
    volatile _Alignas _Atomic _Imaginary _Noreturn _Static_assert _Thread_local __attribute__ __attribute
    __declspec __extension__ __inline __inline__ __restrict __restrict__ __const __const__ __volatile__
    __signed__ __thread
""".split())
TAGS = {"struct", "union", "enum", "class"}
TAKES = {"alignas", "decltype", "noexcept", "static_assert", "throw", "typeof", "typeof_unqual", "_Alignas", "_Atomic",
         "_Static_assert", "__attribute__", "__attribute", "__declspec", "__typeof__", "__typeof"}
CLOSES = {"(": ")", "[": "]", "{": "}"}


def declares(text):
    """The names the declaration TEXT (a chunk's) may declare, or declare
    again: never fewer than it does. A declaration that names nothing
    the build had seen adds to what was there; one that names a type, a
    function or an object the build knew may change it (a `packed` said
    of a struct before its definition, an overload a call now takes), and
    nothing here tells which. They are the words outside parentheses and
    braces that are no specifier: less the first of two or more where no
    specifier says the type (`size_t f(void);`: a typedef's name is the
    type), the names a parenthesized declarator holds (`(*f)(int)`,
    `(getc)(FILE *)`), the tag a `struct` defines or is alone with, an
    enum's enumerators, the tags and enumerators a body holds (`struct
    a { struct b { int n; } b; enum { RED } c; };` declares b and RED
    for the whole file in C), and every word of what reads as a macro's
    use (`DECLARE(x);`). `struct s;` alone says nothing of s."""
    toks = [(m.lastgroup, m.group(m.lastgroup)) for m in TOKEN.finditer(text)
            if m.lastgroup not in ("ws", "nl", "comment")]
    if len(toks) == 3 and toks[0][1] in ("struct", "union", "class") and toks[1][0] == "id" and toks[2][1] == ";":
        return set()

    def end(i):
        """The index of what closes the bracket at I (the last token's
        when nothing does)."""
        depth = 0
        for j in range(i, len(toks)):
            if toks[j][1] in CLOSES:
                depth += 1
            elif toks[j][1] in (")", "]", "}"):
                depth -= 1
                if not depth:
                    return j
        return len(toks) - 1

    def plain(j):
        return j < len(toks) and toks[j][0] == "id" and toks[j][1] not in WORDS

    def past_attributes(j):
        while j < len(toks) and (toks[j][1] == "[" or (
                toks[j][0] == "id" and toks[j][1] in WORDS and toks[j][1] not in TAGS)):
            j = end(j) + 1 if toks[j][1] == "[" else j + 1
            if j < len(toks) and toks[j][1] == "(" and toks[j - 1][0] == "id":
                j = end(j) + 1
        return j

    names, units, typed = set(), [], False

    def tag(i, stop):
        """The tag at I and, of an enum, its enumerators: the index past
        the tag's name (past an enum's body)."""
        tok = toks[i][1]
        j = past_attributes(i + 1)
        if tok == "enum" and j < len(toks) and toks[j][1] in ("class", "struct"):
            j = past_attributes(j + 1)
        if plain(j):
            after = past_attributes(j + 1)
            if after < len(toks) and toks[after][1] in ("{", ";", ":"):
                names.add(toks[j][1])
            j += 1
        if tok == "enum":
            if j < stop and toks[j][1] == ":":  # (the type under it)
                while j < stop and toks[j][1] not in ("{", ";"):
                    j += 1
            if j < stop and toks[j][1] == "{":
                close, depth = end(j), 0
                for k in range(j + 1, close):
                    if toks[k][1] in CLOSES:
                        depth += 1
                    elif toks[k][1] in (")", "]", "}"):
                        depth -= 1
                    elif not depth and toks[k][0] == "id" and toks[k - 1][1] in ("{", ","):
                        names.add(toks[k][1])
                j = close + 1
        return j

    def walk(i, stop):
        nonlocal typed
        while i < stop:
            kind, tok = toks[i]
            if tok == "=":
                # An initializer: what it names it uses.
                while i < stop and toks[i][1] not in (",", ";"):
                    i = end(i) + 1 if toks[i][1] in CLOSES else i + 1
            elif tok == "(":
                close = end(i)
                first = toks[i + 1][1] if i + 1 < len(toks) else ""
                after = bool(i) and (plain(i - 1) or toks[i - 1][1] == ")")
                if i and toks[i - 1][1] in TAKES:
                    pass
                elif first in ("*", "&", "&&", "^") or (not after and (first == "(" or (close == i + 2 and plain(i + 1)))):
                    walk(i + 1, close)
                elif i and plain(i - 1) and not typed and len(units) == 1:
                    # `NAME(...)` with nothing before it: a macro's use.
                    names.update(t for k, t in toks[i + 1:close] if k == "id" and t not in WORDS)
                    names.add(toks[i - 1][1])
                i = close + 1
            elif tok == "{":
                # What a body holds is said with it: in C a tag or an
                # enumerator declared inside a struct is one of the file,
                # and is used without a word of the struct around it.
                close = end(i)
                for k in range(i + 1, close):
                    if toks[k][0] == "id" and toks[k][1] in TAGS:
                        tag(k, close)
                i = close + 1
            elif tok == "[":
                i = end(i) + 1
            elif kind != "id":
                i += 1
            elif tok in TAGS:
                typed = True
                i = tag(i, stop)
            elif tok in WORDS:
                typed = typed or tok in TYPES
                i += 1
            elif i + 1 < len(toks) and toks[i + 1][1] == "::":
                i += 2  # (the scope a name is of)
            else:
                units.append(tok)
                i += 1

    walk(0, len(toks))
    return names | set(units if typed or len(units) < 2 else units[1:])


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
            for b in f._bits(nh(n)):
                f.data[b >> 3] |= 1 << (b & 7)
        return f

    def _bits(self, key):
        """The bits of the name of hash KEY (nh: a record holds a name a
        header declares by it, and asks with it)."""
        a = int(key, 16)
        b = ((a * 0x9E3779B97F4A7C15) >> 24) & 0xFFFFFFFF | 1
        return [(a + i * b) % self.bits for i in range(self.K)]

    def has(self, key):
        return all(self.data[b >> 3] & (1 << (b & 7)) for b in self._bits(key))

    def __contains__(self, name):
        return self.has(nh(name))


class Seen:
    """The names a record's build saw in its own files (its sources, its
    headers, its flags): those of its filters (the build's, and one of
    each build before it in the tree it kept), or every name (EVERY)
    where a file a compile read was not there to be read."""

    def __init__(self, filters, every=False):
        self.filters, self.every = filters, every

    def has(self, key):
        return self.every or any(f.has(key) for f in self.filters)

    def __contains__(self, name):
        return self.has(nh(name))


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
    names asked; `*` among them: not all are known, so any may be): by
    its name under any directory."""
    parts = path.split("/")
    return "*" in asks or any("/".join(parts[i:]) in asks for i in range(1, len(parts)))


def scan(data, seen, asks, own=True):
    """What the bytes of a file a compile read say to a build: its
    identifiers, to SEEN, when the file is the build's OWN (a source, a
    header of its tree: a change to a declaration of one of those names
    reaches it, reach(); a dependency's header is asked again as it is
    then); `##` where it pastes names (pasted()); and the headers it asks
    whether are there, to ASKS."""
    if own:
        seen.update(IDENT.findall(data))
    if b"##" in data:
        seen.add(b"##")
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


def machine(path):
    """The machine the objects of the archive (or object) PATH are for,
    as its first ELF member says it; None when it holds none."""
    try:
        with open(os.path.join(ROOT, path), "rb") as f:
            for at, _ in members(path):
                f.seek(at)
                head = f.read(20)
                if len(head) == 20 and head[:4] == b"\x7fELF":
                    return int.from_bytes(head[18:20], "little" if head[5] == 1 else "big")
    except OSError:
        pass
    return None


def members(path):
    """Where the members of the archive PATH lie in it: [(offset, size)].
    A file that is no archive (an object) is its one member."""
    full, out = os.path.join(ROOT, path), []
    try:
        with open(full, "rb") as f:
            if f.read(8) != b"!<arch>\n":
                return [(0, os.path.getsize(full))]
            while True:
                head = f.read(60)
                if len(head) < 60 or head[58:60] != b"`\n":
                    break
                name, size, at = head[:16].rstrip(), int(head[48:58]), f.tell()
                # (BSD's long names are the first bytes of the member.)
                skip = int(name[3:]) if name.startswith(b"#1/") else 0
                if name not in (b"/", b"//", b"/SYM64/") and size > skip:
                    out.append((at + skip, size - skip))
                f.seek(at + size + (size & 1))
    except (OSError, ValueError):
        pass
    return out


def part_hash(path, at, size):
    h = hashlib.sha256()
    with open(os.path.join(ROOT, path), "rb") as f:
        f.seek(at)
        while size > 0:
            block = f.read(min(size, 1 << 20))
            if not block:
                break
            h.update(block)
            size -= len(block)
    return h.hexdigest()


def embedded(own, theirs):
    """The archives and objects among THEIRS (a dependency's) one of whose
    members is, byte for byte, a member of an archive among OWN:
    {theirs: the archive that holds it}. Members are compared by size
    first, so that only the candidates are read."""
    sizes = {}
    for path in own:
        for at, size in members(path):
            sizes.setdefault(size, []).append((path, at))
    hashed, found = {}, {}
    for path in theirs:
        for at, size in members(path):
            if size not in sizes:
                continue
            if size not in hashed:
                hashed[size] = {part_hash(p, a, size): p for p, a in sizes[size]}
            holder = hashed[size].get(part_hash(path, at, size))
            if holder is not None:
                found[path] = holder
                break
    return found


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
        if not path.startswith(root):
            # (The checkout by another name: through a symbolic link.)
            path, root = os.path.realpath(path), os.path.realpath(ROOT).rstrip("/") + "/"
        return [path[len(root):]] if path.startswith(root) else []
    parts = os.path.normpath(line).split("/")
    while parts and parts[0] == "..":
        parts.pop(0)
    rest = "/".join(parts)
    return [rest, "target/" + rest] if rest else []


# ---- The compilers' log --------------------------------------------------------
#
# Every compile appends every header it reads to the log: a few thousand
# different lines, written a few thousand times each, hundreds of
# megabytes for a large build. So the log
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




# ---- The sources of a build ------------------------------------------------------
#
# The headers of a dependency say what they declare; what a compile makes
# of them is also in the file it compiles and in the port's own headers
# beside it: a source that tests a macro no header of theirs spells
# (`#ifndef DEP_BYTES`, and its own number), or asks whether a header is
# there. clang's driver writes every command it runs to a second log
# (CC_PRINT_OPTIONS): a compile's names its source, the directory it ran
# in and the macros its flags define.

ARG = r'"(?:[^"\\]|\\.)*"'
COMMAND = re.compile(r"\s*(?:%s\s*)*" % ARG)
INPUT = re.compile(r'"-x" "[A-Za-z+-]+" (%s)' % ARG)
DIRECTORY = re.compile(r'"-fdebug-compilation-dir=((?:[^"\\]|\\.)*)"')
FLAG = re.compile(r'"-[DU]" (%s)' % ARG)


def unarg(text):
    return re.sub(r"\\(.)", r"\1", text[1:-1] if text.startswith('"') else text)


def compiles(log):
    """What LOG says of the compiles of a build: (the directories they
    ran in, their sources as they were named, the names their flags
    define, whether every line was read); None without a log. A compile
    is a line of clang's own run (`-cc1`); the others are the links and
    the assembler's."""
    cwds, sources, names, whole = set(), set(), set(), True
    try:
        f = open(log, "r", encoding="utf-8", errors="surrogateescape")
    except OSError:
        return None
    with f:
        for line in f:
            if '"-cc1"' not in line:
                continue
            where, what = DIRECTORY.search(line), INPUT.findall(line)
            if not COMMAND.fullmatch(line) or where is None or len(what) != 1 or unarg(what[0]) == "-":
                whole = False  # (cut short, or read from standard input)
                continue
            cwds.add(unarg(where.group(1)))
            sources.add(os.path.join(unarg(where.group(1)), unarg(what[0])))
            for flag in FLAG.findall(line):
                names.update(IDENT.findall(unarg(flag).encode("utf-8", "surrogateescape")))
    return cwds, sources, names, whole


def kept_headers(build):
    """The headers the compiler of a watched build kept
    (scripts/requires-cc.py): [(ident, path)]; an ident `-` is of a
    header outside the checkout, which is read where it is."""
    out = []
    for line in sorted(lines_of(os.path.join(build, "headers.kept"))):
        ident, _, path = line.partition(" ")
        if path:
            out.append((ident, path))
    return out


def kept_file(build, ident):
    """Where the header of IDENT was kept, or None when what is there is
    no longer what the compile read (written again in place since)."""
    place = os.path.join(build, "hdr", ident)
    try:
        st = os.stat(place)
    except OSError:
        return None
    return place if ident.split(".", 2)[2] == "%d.%d" % (st.st_mtime_ns, st.st_size) else None


def saw(build, theirs=()):
    """What the compiles of the build watched in BUILD read, their
    sources and every header: (the names in the build's own of them and
    in their flags, the headers they ask whether are there, a file of
    them that could not be read). THEIRS: the headers that are a
    dependency's (scan()). The last is None when each was read; else
    nothing says what the build saw. The compiler of a watched build
    keeps what each compile read as it reads it (scripts/requires-cc.py:
    a configure script's probe, a build tree its script removes); a
    compile by another compiler, or by one run by its path, is read here
    when the build has ended, where its files still are."""
    seen, asks, lost = set(), set(), None
    lines = logged_lines(os.path.join(build, "headers"))
    kept = kept_headers(build)
    got = compiles(os.path.join(build, "options"))
    if os.path.exists(os.path.join(build, "not-kept-cc")):
        lost = "a compile its watch could not keep"
    if got is None:
        return seen, asks, lost or ("the list of its compiles" if lines or kept else None)
    cwds, sources, flags, whole = got
    seen |= flags
    if not whole:
        lost = lost or "a line of the list of its compiles"
    paths = {os.path.normpath(p) for p in sources}
    for line in lines or ():
        if os.path.isabs(line):
            paths.add(os.path.normpath(line))
            continue
        found = [p for p in (os.path.normpath(os.path.join(cwd, line)) for cwd in cwds) if os.path.isfile(p)]
        found = found or [p for p in (os.path.join(ROOT, q) for q in logged(line)) if os.path.isfile(p)]
        if not found:
            lost = lost or line
        paths.update(found)
    places = {p: p for p in paths}
    for ident, path in kept:
        place = path if ident == "-" else kept_file(build, ident)
        if place is None:
            lost = lost or rel(path) or path
        else:
            places[place] = path
    for place in sorted(places):
        try:
            with open(place, "rb") as f:
                scan(f.read(), seen, asks, places[place] not in theirs)
        except OSError:
            lost = lost or rel(places[place]) or places[place]
    return seen, asks, lost


def made(path):
    """When a directory was made (nanoseconds), or None where the system
    does not say (statx's birth time)."""
    try:
        import ctypes  # pylint: disable=import-outside-toplevel
        buf = ctypes.create_string_buffer(256)
        if ctypes.CDLL(None, use_errno=True).statx(-100, os.fsencode(path), 0, 0x800, buf) != 0:
            return None
        if not int.from_bytes(buf.raw[0:4], "little") & 0x800:
            return None
        return int.from_bytes(buf.raw[80:88], "little", signed=True) * 10 ** 9 + int.from_bytes(buf.raw[88:92], "little")
    except (OSError, AttributeError, ImportError):
        return None


def kept_links(build):
    """The links a watched build kept (keep_link), in the order they ran."""
    try:
        names = sorted(os.listdir(os.path.join(build, "links")))
    except OSError:
        names = []
    caps = []
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(os.path.join(build, "links", name), "r", encoding="utf-8", errors="surrogateescape") as f:
                cap = json.load(f)
        except (OSError, ValueError):
            continue
        cap["name"] = name
        caps.append(cap)
    return caps


def from_nothing(build, spec, mine=(), copies=()):
    """Whether the build watched in BUILD started from nothing: every
    directory its compiles wrote to, and every one its links read a file
    of its own from, was made after it began, and every object in what
    it made (MINE, its outputs, but the COPIES of a dependency's files;
    what its links read) is one its compiles wrote. Then no object an
    earlier build compiled is in what it made, whatever carried it there
    (an archiver nothing watches), nor a file an earlier build generated
    beside its objects (a configuration), and its record is of itself
    alone; a build that goes on in a tree it kept compiles what changed,
    and requires what the builds before it did too (record --before).
    Not so when a compile read a file of the build's own from an older
    directory that holds one of those (sources beside a kept
    configuration, their objects in a directory made anew); when a
    compile was not seen by the build's compiler (nothing says where it
    wrote while the build ran, nor what it made); and where the system
    does not say when a directory was made. (A program among its outputs
    whose link was not seen is of objects nothing names: record().)"""
    try:
        start = os.stat(os.path.join(build, "start")).st_mtime_ns
    except OSError:
        return False
    wrote, read_ = {}, {}
    try:
        names = os.listdir(os.path.join(build, "dir"))
    except OSError:
        names = []
    for name in names:
        for line in lines_of(os.path.join(build, "dir", name)):
            kind, when, path = (line.split("\t", 2) + ["", ""])[:3]
            (wrote if kind == "w" else read_)[path] = int(when) if when.isdigit() else None
    kept = os.path.join(build, "src") + os.sep
    got = compiles(os.path.join(build, "options"))
    if got is not None and (not got[3] or any(not p.startswith(kept) for p in got[1])):
        return False
    if os.path.exists(os.path.join(build, "not-kept-cc")) or logged_lines(os.path.join(build, "headers")):
        return False
    links = kept_links(build)
    # (What a kept link made is the build's too: an object of objects,
    # `ld -r`, a library a later link reads.)
    linked = {cap["out"] for cap in links}
    held = []
    for cap in links:
        for path, ident in cap["inputs"]:
            inside = rel(path)
            if inside is None or (not spec.mine(inside) and (spec.roots.find(inside) or spec.others.find(inside))):
                continue
            wrote[os.path.dirname(path)] = (cap.get("dirs") or {}).get(os.path.dirname(path))
            if path not in linked:
                held.append(os.path.join(build, "in", ident))
    if not wrote or any(when is None or when < start for when in wrote.values()):
        return False
    old = [d for d, when in read_.items() if when is None or when < start]
    if any(w.startswith(d + os.sep) for d in old for w in wrote):
        return False
    try:
        objects = set(os.listdir(os.path.join(build, "obj")))
    except OSError:
        objects = set()
    objects |= {cap["sha"] for cap in links}
    held += [os.path.join(ROOT, p) for p in sorted(mine)
             if is_archive(p) and p not in copies and not os.path.islink(os.path.join(ROOT, p))]
    for path in dict.fromkeys(held):
        try:
            with open(path, "rb") as f:
                head = f.read(8)
        except OSError:
            return False
        # (What a link read that is no object: a script of the linker's.)
        if not head.startswith((b"\x7fELF", b"!<arch>\n", b"!<thin>\n", b"BC\xc0\xde")):
            continue
        if any(part_hash(path, at, size) not in objects for at, size in members(path)):
            return False
    return True


# ---- The other files a build read -----------------------------------------------
#
# A dependency's headers are read by the compiles, which say so, and its
# archives by the links. Its other files (a pkg-config file, a script, its
# data) are read by anything: a build is asked nothing, and the files are
# watched instead (inotify: every open of one, by whichever name). Beside
# a build, as compact() is; without it, or where a file could not be
# watched, nothing says which were read, and all are taken for read.

IN_OPEN, IN_Q_OVERFLOW, IN_IGNORED = 0x20, 0x4000, 0x8000


def other_files(spec):
    """Of the dependencies' files, those that neither a compile nor a
    link says it read: [(dependency, path)]."""
    out = []
    for dep, paths in sorted(spec.files().items()):
        out += [(dep, path) for path in sorted(paths) if not is_header(path) and not is_archive(path)]
    return out


def watch_opens(build, pid):
    """Beside a build: BUILD/opens.ready once every file of other_files()
    is watched, and when the build's script (process PID) is gone or this
    one is asked to end, BUILD/opens: the files that were opened. No
    BUILD/opens when one of them could not be watched, or an open was
    lost."""
    import ctypes  # pylint: disable=import-outside-toplevel
    import select  # pylint: disable=import-outside-toplevel
    import signal  # pylint: disable=import-outside-toplevel

    spec = Spec(sys.stdin.read())
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
    if fd < 0:
        return 1
    watched, whole = {}, True
    for _, path in other_files(spec):
        full = os.path.join(ROOT, path)
        if os.path.islink(full) or not os.path.isfile(full):
            continue  # (a link is taken for read: record())
        wd = libc.inotify_add_watch(fd, os.fsencode(full), IN_OPEN)
        if wd < 0:
            whole = False
            break
        watched.setdefault(wd, []).append(path)
    opened, ended = set(), []
    signal.signal(signal.SIGTERM, lambda *_: ended.append(1))

    def drain():
        nonlocal whole
        while True:
            try:
                data = os.read(fd, 1 << 16)
            except (BlockingIOError, InterruptedError):
                return
            at = 0
            while at + 16 <= len(data):
                wd, mask, _, size = struct.unpack_from("iIII", data, at)
                at += 16 + size
                if mask & (IN_Q_OVERFLOW | IN_IGNORED):
                    whole = False  # (an open was lost, or the file was put there anew)
                opened.update(watched.get(wd, ()))

    with open(os.path.join(build, "opens.ready"), "w", encoding="utf-8") as f:
        f.write("%d\n" % len(watched))
    while not ended:
        try:
            select.select([fd], [], [], 1.0)
        except InterruptedError:
            pass
        drain()
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            break
        except OSError:
            pass
        if not os.path.isdir(build):
            return 0
    drain()
    if whole:
        write(os.path.join(build, "opens"), sorted(quote(p) for p in opened))
    return 0


def opens(build):
    """The dependencies' other files the build watched in BUILD opened,
    or None when nothing says."""
    try:
        with open(os.path.join(build, "opens"), "r", encoding="utf-8", errors="surrogateescape") as f:
            return {unquote(line) for line in f.read().splitlines() if line}
    except OSError:
        return None


# ---- Programs ------------------------------------------------------------------

MACHINES = {62: "x86_64", 183: "aarch64", 243: "riscv64"}
# The dynamic linker a myos program names (docs/mlibc.md); a program that
# names another is the build machine's.
LD_SO = "/lib/ld.so"


class Elf:
    """A program or shared object: its machine, the dynamic linker it
    names, and a fingerprint of what it loads."""

    def __init__(self, machine, interp, print_):
        self.machine, self.interp, self.print = machine, interp, print_

    def host(self):
        return self.interp is not None and self.interp != LD_SO


def elf(full):
    """FULL as a program or shared object (ELF64, little endian), or None.
    The fingerprint is of its PT_LOAD segments, less the file's header
    and the table of program headers, which say where things are in the
    file: llvm-strip rewrites the header (where the section table is)
    and the sections no segment holds, and with them the place in the
    file of a segment that is not loaded (RISC-V's attributes, after
    what it took out), and leaves what is loaded as it was, so a program
    it stripped has the fingerprint of the link that made it."""
    try:
        with open(full, "rb") as f:
            head = f.read(64)
            if len(head) < 64 or head[:6] != b"\x7fELF\x02\x01":
                return None
            kind, machine = struct.unpack_from("<HH", head, 16)
            if kind not in (2, 3):
                return None
            phoff, = struct.unpack_from("<Q", head, 32)
            phentsize, phnum = struct.unpack_from("<HH", head, 54)
            f.seek(phoff)
            table = f.read(phentsize * phnum)
            interp, h = None, hashlib.sha256()
            holes = sorted(((0, 64), (phoff, phoff + phentsize * phnum)))
            for i in range(phnum):
                ptype, flags, offset, vaddr, _, filesz, memsz, _ = struct.unpack_from(
                    "<IIQQQQQQ", table, i * phentsize)
                if ptype == 3:
                    f.seek(offset)
                    interp = f.read(filesz).rstrip(b"\0").decode("utf-8", "surrogateescape")
                elif ptype == 1:
                    h.update(struct.pack("<QQQI", vaddr, filesz, memsz, flags))
                    at, end = offset, offset + filesz
                    for lo, hi in holes + [(end, end)]:
                        left = min(max(lo, at), end) - at
                        f.seek(at)
                        while left > 0:
                            block = f.read(min(left, 1 << 20))
                            if not block:
                                break
                            h.update(block)
                            left -= len(block)
                        at = max(at, min(hi, end))
    except (OSError, struct.error):
        return None
    return Elf(machine, interp, h.hexdigest())


def raw_hash(full):
    """A file by its bytes (a symbolic link by where it leads)."""
    if os.path.islink(full):
        return sha(b"link:" + os.fsencode(os.readlink(full)))
    h = hashlib.sha256()
    with open(full, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def same_bytes(a, b):
    try:
        if os.path.getsize(a) != os.path.getsize(b):
            return False
        with open(a, "rb") as fa, open(b, "rb") as fb:
            while True:
                x, y = fa.read(1 << 20), fb.read(1 << 20)
                if x != y:
                    return False
                if not x:
                    return True
    except OSError:
        return False


def qw(word):
    """A word (a path, an argument) as one field of a record's line."""
    return quote(word) if word else "%"


def uqw(field):
    return "" if field == "%" else unquote(field)


# ---- The links of a build --------------------------------------------------------
#
# A build finds its linker by name, and while it is recorded the name
# leads here first (myos_port_hook puts target/.myos-build/bin before
# the rest of PATH, and cargo's linker of the myos targets there): link()
# runs the linker that is next in PATH with one more argument, lld's
# --dependency-file, which lists every file the link read, and then
# keeps in MYOS_LINK_LOG the arguments, the files (a hard link each, so
# that an object the build removes or writes anew is still what the link
# read) and what the output is. Nothing here changes what the link makes,
# and a link is never failed for what could not be kept.

# The linker's arguments that write a file beside the output (or print
# one): not said again when a link is run again.
WRITES = ("Map", "reproduce", "why-extract", "dependency-file", "thinlto-cache-dir")


def find_tool(name, skip=None):
    """The program NAME in PATH, past the directory SKIP."""
    for d in os.environ.get("PATH", "").split(os.pathsep):
        path = os.path.join(d or ".", name)
        if os.path.isfile(path) and os.access(path, os.X_OK) and os.path.realpath(d or ".") != skip:
            return path
    return None


def beside_caller(name):
    """The program NAME beside the clang that ran this one, if a clang
    did: its driver runs the linker beside itself before one of PATH,
    and the watch, which it finds before both, runs the one it would
    have run. (Linux's /proc; elsewhere PATH's.)"""
    try:
        exe = os.readlink("/proc/%d/exe" % os.getppid())
    except OSError:
        return None
    path = os.path.join(os.path.dirname(exe), name)
    if os.path.basename(exe).startswith("clang") and os.path.isfile(path) and os.access(path, os.X_OK):
        return path
    return None


def shims():
    return os.path.realpath(os.path.join(ROOT, "target", ".myos-build", "bin"))


def linker(name):
    """The linker a kept link is run again with: NAME as a build finds
    it; rust-lld (rustc runs its own, which is in no PATH) from the
    toolchain of the checkout, or else the system's lld, which it is."""
    path = find_tool(name, shims())
    if path is None and name == "rust-lld":
        try:
            sysroot = subprocess.run(["rustc", "--print", "sysroot"], cwd=ROOT, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, check=True).stdout.decode().strip()
            lib = os.path.join(sysroot, "lib", "rustlib")
            for host in sorted(os.listdir(lib)):
                if os.access(os.path.join(lib, host, "bin", "rust-lld"), os.X_OK):
                    return os.path.join(lib, host, "bin", "rust-lld")
        except (OSError, subprocess.CalledProcessError):
            pass
        path = find_tool("ld.lld", shims())
    return path


def response_files(args):
    """ARGs with the response files among them (@file) read out."""
    out = []
    for a in args:
        if a.startswith("@") and os.path.isfile(a[1:]):
            with open(a[1:], "r", encoding="utf-8", errors="surrogateescape") as f:
                out += response_files(shlex.split(f.read()))
        else:
            out.append(a)
    return out


def depfile(path):
    """What lld's dependency file says: the output, and every file the
    link read (names as Make has them: a space and a # after a
    backslash, a $ twice)."""
    with open(path, "r", encoding="utf-8", errors="surrogateescape") as f:
        rule = f.read().split("\n\n", 1)[0].replace("\\\n", "\n")
    words = [re.sub(r"\\(.)", r"\1", w).replace("$$", "$") for w in re.findall(r"(?:\\.|[^\s\\])+", rule)]
    if not words or not words[0].endswith(":"):
        raise ValueError("no rule in the dependency file")
    return words[0][:-1], words[1:]


def absolute(cwd, path):
    return os.path.normpath(os.path.join(cwd, path))


def said_again(words, cwd, inputs, out):
    """The arguments of a link as they are said to run it again from
    anywhere: without the output and what else it writes, and with the
    files it read and the directories it searched by their whole path."""
    kept, i = [], 0
    while i < len(words):
        w = words[i]
        i += 1
        if w in ("-o", "--output") or w.lstrip("-") in WRITES and w.startswith("-"):
            i += 1
            continue
        if w.startswith("--output=") or (w.startswith("-") and w.lstrip("-").split("=", 1)[0] in WRITES):
            continue
        if w.startswith("-o") and not w.startswith("--") and absolute(cwd, w[2:]) == out:
            continue
        if w in ("-M", "--print-map"):
            continue
        prev = kept[-1] if kept else ""
        if w.startswith("-L") and len(w) > 2:
            if os.path.isdir(absolute(cwd, w[2:])):
                w = "-L" + absolute(cwd, w[2:])
        elif prev in ("-L", "--library-path"):
            if os.path.isdir(absolute(cwd, w)):
                w = absolute(cwd, w)
        elif w.startswith("-") and "=" in w:
            head, path = w.split("=", 1)
            full = absolute(cwd, path)
            if path and (full in inputs or (head == "--library-path" and os.path.isdir(full))):
                w = head + "=" + full
        elif w and absolute(cwd, w) in inputs:
            w = absolute(cwd, w)
        kept.append(w)
    return kept


def keep_link(log, tool, real, words, dep):
    cwd = os.getcwd()
    target, read_ = depfile(dep)
    out = absolute(cwd, target)
    inputs = []
    os.makedirs(os.path.join(log, "in"), exist_ok=True)
    os.makedirs(os.path.join(log, "links"), exist_ok=True)
    for path in dict.fromkeys(absolute(cwd, p) for p in read_):
        st = os.stat(path)
        ident = "%d.%d.%d.%d" % (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
        place = os.path.join(log, "in", ident)
        if not os.path.exists(place):
            try:
                os.link(path, place)
            except OSError:
                # (Another file system, or a file that is not ours to link.)
                tmp = "%s.tmp.%d" % (place, os.getpid())
                shutil.copyfile(path, tmp)
                os.utime(tmp, ns=(st.st_atime_ns, st.st_mtime_ns))
                os.replace(tmp, place)
        inputs.append([path, ident])
    program = elf(out)
    info = {
        "tool": tool, "real": real, "out": out, "sha": raw_hash(out),
        "print": program.print if program else None,
        "args": said_again(words, cwd, {p for p, _ in inputs}, out), "inputs": inputs,
        # (When the directories it read from were made: from_nothing().)
        "dirs": {d: made(d) for d in {os.path.dirname(p) for p, _ in inputs} if rel(d + "/") is not None},
    }
    name = os.path.join(log, "links", "%020d.%d.json" % (time.time_ns(), os.getpid()))
    with open(name + ".tmp", "w", encoding="utf-8", errors="surrogateescape") as f:
        json.dump(info, f)
    os.replace(name + ".tmp", name)


def link(argv):
    name, args = os.path.basename(argv[0]), argv[1:]
    # (MYOS_LINK_REAL: the linker a build script runs by its path,
    # myos_watched_linker.)
    real = (os.environ.pop("MYOS_LINK_REAL", None) or beside_caller(name)
            or find_tool(name, os.path.realpath(os.path.dirname(argv[0]))))
    if real is None:
        print("%s: no %s in PATH past this one" % (argv[0], name), file=sys.stderr)
        return 127
    log, words = os.environ.get("MYOS_LINK_LOG"), None
    if log and os.path.isdir(log):
        try:
            words = response_files(args)
        except (OSError, ValueError):
            words = None
    # lld's ELF linker alone, and a link, not a question (--version).
    if (words is None or (name == "rust-lld" and words[:2] != ["-flavor", "gnu"])
            or any(w.lstrip("-").split("=", 1)[0] in ("dependency-file", "version", "help", "v") and w.startswith("-")
                   for w in words)):
        os.execv(real, [real] + args)
    dep = os.path.join(log, "dep.%d.%d" % (os.getpid(), time.time_ns()))
    status = subprocess.call([real] + args + ["--dependency-file=" + dep])
    if status == 0:
        try:
            keep_link(log, name, real, words, dep)
        except Exception as e:  # pylint: disable=broad-except
            # The build goes on: its record has one link less.
            try:
                with open(os.path.join(log, "not-kept"), "a", encoding="utf-8", errors="surrogateescape") as f:
                    f.write("%s: %r\n" % (" ".join(args[:40]), e))
            except OSError:
                pass
    try:
        os.unlink(dep)
    except OSError:
        pass
    return status if status >= 0 else 128 - status


def to_token(text):
    """TEXT with the checkout's path as a name for it: a record is of no
    machine."""
    return re.sub(re.escape(ROOT.rstrip("/")) + r"(?=/|$)", "@ROOT@", text)


def from_token(text):
    return text.replace("@ROOT@", ROOT.rstrip("/"))


def run_link(tool, words, inputs, out, tmp, reads=None):
    """Run a kept link again into OUT. WORDS are its arguments
    (said_again), INPUTS the files it read: {where it found one: the file
    to give it now}. A file that is no longer where it was (an object of
    the build, kept in the store) is given by a link in a directory of
    TMP shaped like the one it was in, which is searched before it.
    The linker's complaint, or None when it made OUT; READS, a list,
    gets the files it read this time, by where the first link would
    have found them."""
    shadow = tempfile.mkdtemp(prefix="shadow.", dir=tmp)
    for was, now in inputs.items():
        if now != was:
            place = shadow + was
            os.makedirs(os.path.dirname(place), exist_ok=True)
            os.symlink(now, place)
    args, prev = [], ""
    for w in words:
        if w.startswith("-L") and len(w) > 2:
            if os.path.isdir(shadow + w[2:]):
                args.append("-L" + shadow + w[2:])
        elif prev in ("-L", "--library-path"):
            if os.path.isdir(shadow + w):
                args += [shadow + w, prev]
        elif w.startswith("-") and "=" in w:
            head, path = w.split("=", 1)
            if path.startswith("/") and os.path.lexists(shadow + path):
                if head == "--library-path":
                    args.append(head + "=" + shadow + path)
                else:
                    w = head + "=" + shadow + path
        elif w.startswith("/") and os.path.lexists(shadow + w):
            w = shadow + w
        args.append(w)
        prev = w
    flavor = args[:2] if args[:1] == ["-flavor"] else []
    rest, dep = os.path.join(shadow, "args"), os.path.join(shadow, "dep")
    with open(rest, "w", encoding="utf-8", errors="surrogateescape") as f:
        f.write("\n".join('"%s"' % re.sub(r'(["\\])', r"\\\1", a)
                          for a in args[len(flavor):] + ["-o", out, "--dependency-file=" + dep]) + "\n")
    done = subprocess.run([tool] + flavor + ["@" + rest], cwd=shadow, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    why = None
    if done.returncode != 0 or not os.path.isfile(out):
        text = done.stdout.decode("utf-8", "replace").strip().splitlines()
        why = brief(text[0] if text else "the linker failed (%d)" % done.returncode)
    elif reads is not None:
        try:
            for path in depfile(dep)[1]:
                path = absolute(shadow, path)
                if path != rest:
                    reads.append(path[len(shadow):] if path.startswith(shadow + "/") else path)
        except (OSError, ValueError) as e:
            why = "what it read is not known: %s" % e
    shutil.rmtree(shadow, ignore_errors=True)
    return why


# What a build does to a program after its link: nothing, or a strip.
STRIPS = ("triple", "llvm-strip", "strip")
STRIP_FLAGS = ("-s", "--strip-debug", "--strip-unneeded", "-")


def strip_tool(kind, machine):
    if kind == "triple":
        path = os.path.join(ROOT, "target", "newlib-bin", "%s-unknown-myos-strip" % MACHINES.get(machine, "none"))
        return path if os.access(path, os.X_OK) else None
    return shutil.which(kind)


def strip(raw, out, kind, flag, machine):
    """OUT: RAW after the strip KIND FLAG (`-`: none). False when it
    cannot be done here."""
    shutil.copyfile(raw, out)
    if kind == "-":
        return True
    tool = strip_tool(kind, machine)
    if tool is None:
        return False
    done = subprocess.run([tool] + ([flag] if flag != "-" else []) + [out], stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    return done.returncode == 0


def which_strip(raw, installed, machine, tmp):
    """The step that makes the installed program of the link's output:
    (kind, flag), or None when none of the ones known does."""
    if same_bytes(raw, installed):
        return ("-", "-")
    out = os.path.join(tmp, "stripped")
    for kind in STRIPS:
        for flag in STRIP_FLAGS:
            if strip(raw, out, kind, flag, machine) and same_bytes(out, installed):
                return (kind, flag)
    return None


# ---- A record ------------------------------------------------------------------
#
#   myos-requires 4
#   piece PIECE
#   own HASH                    what the port is built from beside the ports under it
#   key KEY                     the key its outputs are stamped with: the build's, then the one of
#                               each time they were found to serve (a stamp with another key is of
#                               a build nothing watched, and the record is not of what is here)
#   store KEY                   the key its store of objects was made at (the registry's name for it)
#   image HASH                  its outputs hold programs of the build machine, built in this CI image
#   line KEYLINE                a dependency as the key had it: `outputs[-FLAVOUR]:PIECE:HASH`
#   h DEP PATH HASH CHUNK...    a header its compiles read, as its declarations
#   H DEP HASH                  the headers of a port none of which was seen read, or of which
#                               an earlier build in the tree read nobody knows what: all of them
#   i NAME                      a header one of those asks for (__has_include)
#   n DEP PATH                  a header not read, named as one read or asked for
#   s DEP PATH NAME...          symbols its archives leave to an archive of a dependency (to each
#                               archive of their machine that defines them)
#   f DEP PATH HASH             another file of a dependency
#   e DEP PATH HASH OWN         an archive of a dependency whose objects the archive OWN holds
#   names BITS HEX              the names the build saw
#   r ID TOOL                   a link that makes a program, proved by running it again
#   a ID WORD                   its arguments, in order
#   x ID dep HASH PATH          a file it read: of a dependency,
#   x ID own HASH WAS           of the build (in the store by HASH; WAS: where the link found it),
#   x ID self HASH WAS PATH     one of the port's outputs,
#   x ID link ID2 WAS           the output of the link ID2
#   l ID STRIP FLAG PATH        a program it makes: its output after the strip (`- -`: none)
#   c DEP FROM TO HASH          an output that is a copy of a dependency's file
#   d DEP FROM TO               ... which another of their files was too: the same file while it is
#   t DEP FROM TO               ... every file under a directory of a dependency, under a directory
#   o PATH                      a program no kept link makes
#   k DEP HASH                  for those: the archives, objects and shared objects of a dependency
#   m PATH                      a file its build made that is no copy: there while the record speaks


class Input:
    def __init__(self, kind, was, digest="", ref=None, place=None):
        self.kind, self.was, self.sha, self.ref, self.place = kind, was, digest, ref, place


class Recipe:
    def __init__(self, tool, words):
        self.id, self.tool, self.words, self.inputs, self.outs = None, tool, words, [], []
        self.real, self.name = None, None


class Record:
    def __init__(self):
        self.piece = self.own = self.key = self.store = self.image = ""
        self.lines, self.compile, self.recipes = [], [], {}
        self.copies, self.same, self.trees, self.opaque, self.links, self.made = [], [], [], [], {}, []

    def body(self):
        body = [VERSION, "piece " + self.piece, "own " + self.own]
        if self.key:
            body.append("key " + self.key)
        if self.store:
            body.append("store " + self.store)
        if self.image:
            body.append("image " + self.image)
        body += ["line " + line for line in self.lines] + self.compile
        for rid in sorted(self.recipes):
            r = self.recipes[rid]
            body.append("r %d %s" % (rid, r.tool))
            body += ["a %d %s" % (rid, qw(w)) for w in r.words]
            for x in r.inputs:
                if x.kind == "dep":
                    body.append("x %d dep %s %s" % (rid, x.sha, qw(x.ref)) + (
                        "" if x.was == "@ROOT@/" + x.ref else " " + qw(x.was)))
                elif x.kind == "own":
                    body.append("x %d own %s %s" % (rid, x.sha, qw(x.was)))
                elif x.kind == "self":
                    body.append("x %d self %s %s %s" % (rid, x.sha, qw(x.was), qw(x.ref)))
                else:
                    body.append("x %d link %d %s" % (rid, x.ref, qw(x.was)))
            body += ["l %d %s %s %s" % (rid, kind, flag, qw(path)) for kind, flag, path in r.outs]
        body += ["c %s %s %s %s" % (dep, qw(frm), qw(to), digest) for dep, frm, to, digest in self.copies]
        body += ["d %s %s %s" % (dep, qw(frm), qw(to)) for dep, frm, to in self.same]
        body += ["t %s %s %s" % (dep, qw(frm), qw(to)) for dep, frm, to in self.trees]
        body += ["o " + qw(path) for path in self.opaque]
        body += ["k %s %s" % (dep, self.links[dep]) for dep in sorted(self.links)]
        body += ["m " + qw(path) for path in self.made]
        return body

    @staticmethod
    def parse(body):
        """The record of BODY's lines, or the line that is not known."""
        rec = Record()
        for raw in body[1:]:
            word, _, rest = raw.partition(" ")
            fields = rest.split(" ")
            try:
                if word == "piece":
                    rec.piece = rest
                elif word == "own":
                    rec.own = rest
                elif word == "key":
                    rec.key = rest
                elif word == "store":
                    rec.store = rest
                elif word == "image":
                    rec.image = rest
                elif word == "line":
                    rec.lines.append(rest)
                elif word in ("h", "H", "i", "n", "s", "f", "g", "e", "names"):
                    rec.compile.append(raw)
                elif word == "r":
                    rec.recipes[int(fields[0])] = Recipe(fields[1], [])
                elif word == "a":
                    rec.recipes[int(fields[0])].words.append(uqw(fields[1]))
                elif word == "x":
                    r, kind = rec.recipes[int(fields[0])], fields[1]
                    if kind == "dep":
                        was = uqw(fields[4]) if len(fields) > 4 else "@ROOT@/" + uqw(fields[3])
                        r.inputs.append(Input(kind, was, fields[2], uqw(fields[3])))
                    elif kind == "own":
                        r.inputs.append(Input(kind, uqw(fields[3]), fields[2]))
                    elif kind == "self":
                        r.inputs.append(Input(kind, uqw(fields[3]), fields[2], uqw(fields[4])))
                    elif kind == "link" and int(fields[2]) in rec.recipes:
                        r.inputs.append(Input(kind, uqw(fields[3]), "", int(fields[2])))
                    else:
                        return raw
                elif word == "l":
                    rec.recipes[int(fields[0])].outs.append((fields[1], fields[2], uqw(fields[3])))
                elif word == "c":
                    rec.copies.append((fields[0], uqw(fields[1]), uqw(fields[2]), fields[3]))
                elif word == "d":
                    rec.same.append((fields[0], uqw(fields[1]), uqw(fields[2])))
                elif word == "t":
                    rec.trees.append((fields[0], uqw(fields[1]), uqw(fields[2])))
                elif word == "o":
                    rec.opaque.append(uqw(rest))
                elif word == "k":
                    rec.links[fields[0]] = fields[1]
                elif word == "m":
                    rec.made.append(uqw(rest))
                else:
                    return raw
            except (IndexError, KeyError, ValueError):
                return raw
        return rec


class Spec:
    """What is whose, as the caller says it on stdin (the module's text)."""

    def __init__(self, text):
        self.lines, self.roots, self.own, self.others, self.image = [], Roots(), [], Roots(), ""
        self.order = []
        for raw in text.splitlines():
            word, _, rest = raw.partition(" ")
            if word == "line":
                self.lines.append(rest)
                if piece_of(rest) and piece_of(rest) not in self.order:
                    self.order.append(piece_of(rest))
            elif word == "root":
                dep, path = rest.split(" ", 1)
                self.roots.add(path, dep)
                if dep not in self.order:
                    self.order.append(dep)
            elif word == "own":
                self.own.append(rest.rstrip("/"))
            elif word == "other":
                port, path = rest.split(" ", 1)
                self.others.add(path, port)
            elif word == "image":
                self.image = rest
            elif raw.strip():
                fail("bad line: " + raw)

    def files(self):
        """{dependency: the files of its outputs}."""
        files = {}
        for root, dep in sorted(self.roots.owner.items()):
            files.setdefault(dep, []).extend(walk(root))
        return files

    def mine(self, path):
        return any(path == m or path.startswith(m + "/") for m in self.own)


def piece_of(line):
    """The piece a key line is of (`outputs[-FLAVOUR]:PIECE:HASH`)."""
    fields = line.split(":")
    return ":".join(fields[1:-1]) if len(fields) >= 3 and fields[0].startswith("outputs") else ""


def tree_hash(paths, one=file_hash):
    return sha("".join("%s %s\n" % (one(p), p) for p in sorted(paths)).encode("utf-8", "surrogateescape"))


def link_files(paths):
    """Of a dependency's files, the ones a link takes whole: archives,
    objects, shared objects."""
    return [p for p in paths if not is_tool(p) and (
        is_archive(p) or (not os.path.islink(os.path.join(ROOT, p)) and is_program(os.path.join(ROOT, p))))]


def rel(path):
    """PATH relative to the checkout, or None when it is not under it."""
    root = ROOT.rstrip("/") + "/"
    return path[len(root):] if path.startswith(root) else None


# ---- record ------------------------------------------------------------------


def fail(message):
    print("requires: " + message, file=sys.stderr)
    sys.exit(2)


class Links:
    """The links a build kept (keep_link), and which of them make the
    port's programs. A link is kept in the record when running it again
    here, from the files it read, gives the program that is installed:
    as it is, or after a strip."""

    def __init__(self, build, spec, mine, store, tmp):
        self.build, self.spec, self.mine, self.store, self.tmp = build, spec, mine, store, tmp
        self.caps, self.by_print, self.by_sha, self.by_name = [], {}, {}, {}
        self.recipes, self.raws, self.kept, self.hashes, self.stored = {}, {}, [], {}, 0
        self.why = {}  # {a program no kept link makes: why not}
        self.by_content = {}
        for path, digest in mine.items():
            self.by_content.setdefault(digest, path)
        # What a link may read of the dependencies, by size: a build that
        # stages a library of theirs in a directory of its own (TinyX, the
        # X libraries) links the copy.
        self.theirs, self.their_hashes = {}, {}
        for dep, paths in sorted(spec.files().items()):
            for path in link_files(paths):
                if not os.path.islink(os.path.join(ROOT, path)):
                    self.theirs.setdefault(os.path.getsize(os.path.join(ROOT, path)), []).append(path)
        self.same = []  # [(a dependency's file, the copy a link read)]: required as it is
        for cap in kept_links(build):
            self.caps.append(cap)
            if cap["print"]:
                self.by_print.setdefault(cap["print"], []).append(cap)
            self.by_sha.setdefault(cap["sha"], []).append(cap)
            self.by_name.setdefault(os.path.basename(cap["out"]), []).append(cap)

    def recipe(self, cap):
        """The link CAP with every file it read placed (a dependency's,
        the port's own output, another link's output, the build's own),
        or None when one of them is no longer what the link read."""
        name = cap["name"]
        if name in self.recipes:
            return self.recipes[name]
        self.recipes[name] = None
        r = Recipe(cap["tool"], cap["args"])
        r.real, r.name = cap["real"], name
        for was, ident in cap["inputs"]:
            place = os.path.join(self.build, "in", ident)
            try:
                st = os.stat(place)
            except OSError:
                return None
            if ident.split(".", 2)[2] != "%d.%d" % (st.st_mtime_ns, st.st_size):
                return None  # written again in place since
            if ident not in self.hashes:
                self.hashes[ident] = raw_hash(place)
            digest, path = self.hashes[ident], rel(was)
            earlier = [c for c in self.by_sha.get(digest, []) if c["name"] < name]
            if path is not None and not self.spec.mine(path) and (
                    self.spec.roots.find(path) or self.spec.others.find(path)):
                r.inputs.append(Input("dep", was, digest, path))
                continue
            sub = self.recipe(earlier[-1]) if earlier else None
            if sub is not None:
                r.inputs.append(Input("link", was, digest, sub))
            elif path is not None and self.mine.get(path) == digest:
                r.inputs.append(Input("self", was, digest, path))
            elif digest in self.by_content:
                r.inputs.append(Input("self", was, digest, self.by_content[digest]))
            else:
                staged = self.staged(st.st_size, digest, path or was)
                if staged:
                    # A dependency's file under another name: the link
                    # reads theirs. (Of two of them that are that file,
                    # the one most alike in its path; the others have to
                    # stay what they are, as nothing says it is not
                    # theirs.)
                    r.inputs.append(Input("dep", was, digest, staged[0]))
                    self.same += [(other, path or was) for other in staged[1:]]
                else:
                    r.inputs.append(Input("own", was, digest, place=place))
        self.recipes[name] = r
        return r

    def staged(self, size, digest, path):
        """The files of the dependencies that are, byte for byte and under
        its name, the file of SIZE and DIGEST a link read at PATH: the
        most alike first. (Under its name: an empty archive of the
        build's own is no copy of every empty archive there is.)"""
        found = []
        for theirs in self.theirs.get(size, ()):
            if os.path.basename(theirs) != os.path.basename(path):
                continue
            if theirs not in self.their_hashes:
                self.their_hashes[theirs] = raw_path_hash(theirs)
            if self.their_hashes[theirs] == digest:
                found.append(theirs)
        return sorted(found, key=lambda c: alike(c, path), reverse=True)

    def raw(self, r):
        """What running R again makes: a file, or None."""
        if r.name in self.raws:
            return self.raws[r.name]
        self.raws[r.name] = None
        inputs = {}
        for x in r.inputs:
            if x.kind in ("dep", "self"):
                now = os.path.join(ROOT, x.ref)
            elif x.kind == "own":
                now = x.place
            else:
                now = self.raw(x.ref)
                if now is None or raw_hash(now) != x.sha:
                    return None
            inputs[x.was] = now
        # (By the link's own name: one whose output this one reads was run
        # again on the way here, and is not to be written over.)
        out = os.path.join(self.tmp, "raw." + r.name)
        if run_link(r.real, r.words, inputs, out, self.tmp) is None:
            self.raws[r.name] = out
        return self.raws[r.name]

    def keep(self, r):
        """R in the record: the links whose output it reads first, and
        its own objects in the store."""
        if r.id is not None:
            return
        for x in r.inputs:
            if x.kind == "link":
                self.keep(x.ref)
        r.id = len(self.kept) + 1
        self.kept.append(r)
        for x in r.inputs:
            if x.kind == "own":
                dest = os.path.join(self.store, x.sha)
                if not os.path.exists(dest):
                    os.makedirs(self.store, exist_ok=True)
                    # (The same file where it can be: a large build's
                    # objects are not on the disk twice. What is linked
                    # again is what its name says, or nothing: check.)
                    try:
                        os.link(x.place, dest + ".tmp")
                    except OSError:
                        shutil.copyfile(x.place, dest + ".tmp")
                    os.replace(dest + ".tmp", dest)
                    self.stored += 1

    def program(self, path, made):
        """The link that makes the installed program PATH, kept; False
        when no link the build kept does."""
        full = os.path.join(ROOT, path)
        # (A strip that rewrites what is loaded too, as GNU strip does
        # the table of program headers, leaves another fingerprint: then
        # the links of a file of the program's name. Either way a link
        # is the program's when it makes it, byte for byte.)
        caps = self.by_print.get(made.print) or self.by_name.get(os.path.basename(path), [])
        self.why[path] = "no link of it was seen"
        for cap in reversed(caps[-3:]):
            r = self.recipe(cap)
            raw = self.raw(r) if r is not None else None
            step = which_strip(raw, full, made.machine, self.tmp) if raw is not None else None
            if step is not None:
                self.keep(r)
                r.outs.append((step[0], step[1], path))
                del self.why[path]
                return True
            self.why[path] = ("a file its link read was written again before the build ended" if r is None
                              else "its link does not run again as it ran" if raw is None
                              else "its link run again makes another file, or what was done to it after is no strip")
        return False


def size_key(path):
    full = os.path.join(ROOT, path)
    return -1 if os.path.islink(full) else os.path.getsize(full)


def alike(a, b):
    """How much the paths A and B are of the same place: the directories
    they end with in common, then the words the rest have in common
    (`x11-libs-x86_64` and `x11-dev-x86_64`, not `x11-libs-aarch64`)."""
    a, b, tail = a.split("/"), b.split("/"), 0
    while tail < min(len(a), len(b)) and a[-1 - tail] == b[-1 - tail]:
        tail += 1
    wa = set(re.split(r"[^A-Za-z0-9]+", "/".join(a[:len(a) - tail])))
    wb = set(re.split(r"[^A-Za-z0-9]+", "/".join(b[:len(b) - tail])))
    return (tail, len(wa & wb) / (len(wa | wb) or 1))


def find_copies(mine, files):
    """The outputs that are a dependency's file as it is, under its name:
    {output: (dependency, its file, hash)}, and, where more than one of
    their files is that, the others: {output: [(dependency, file)]} (the
    copy is of the one most alike in its path; nothing says it is not
    of another, so they have to stay the same file: check). An empty
    file only beside another that is copied between the same two
    directories."""
    names = {os.path.basename(path) for path in mine}
    cands, hashes, copies, others = {}, {}, {}, {}
    for dep in sorted(files):
        for path in files[dep]:
            if os.path.basename(path) in names:
                cands.setdefault((os.path.basename(path), size_key(path)), []).append((dep, path))
    for to, digest in mine.items():
        same = []
        for dep, frm in cands.get((os.path.basename(to), size_key(to)), ()):
            if frm not in hashes:
                hashes[frm] = raw_hash(os.path.join(ROOT, frm))
            if hashes[frm] == digest:
                same.append((dep, frm))
        if same:
            same.sort(key=lambda c: alike(c[1], to), reverse=True)
            copies[to] = (same[0][0], same[0][1], digest)
            others[to] = same[1:]
    solid = {(os.path.dirname(frm), os.path.dirname(to))
             for to, (_, frm, _) in copies.items() if size_key(to) != 0}
    copies = {to: c for to, c in copies.items()
              if size_key(to) != 0 or (os.path.dirname(c[1]), os.path.dirname(to)) in solid}
    return copies, {to: others[to] for to in copies if others[to]}


def find_trees(copies, roots):
    """The directories of a dependency every file under which is copied
    to the same place under one directory of the outputs (which may
    hold more): [(dependency, its directory, the output's)], each the
    highest that is so. A file that comes to such a directory later is
    copied too (check)."""
    memo = {}

    def mirrored(d, o):
        """Whether D is so copied to O, and how many files."""
        if (d, o) not in memo:
            memo[(d, o)] = (False, 0)
            count, full = 0, os.path.join(ROOT, d)
            try:
                entries = sorted(os.listdir(full))
            except OSError:
                return memo[(d, o)]
            for e in entries:
                if os.path.isdir(os.path.join(full, e)) and not os.path.islink(os.path.join(full, e)):
                    ok, n = mirrored(d + "/" + e, o + "/" + e)
                    if not ok:
                        return memo[(d, o)]
                    count += n
                elif copies.get(o + "/" + e, ("", ""))[1] != d + "/" + e:
                    return memo[(d, o)]
                else:
                    count += 1
            memo[(d, o)] = (True, count)
        return memo[(d, o)]

    trees = set()
    for to, (dep, frm, _) in copies.items():
        d, o = os.path.dirname(frm), os.path.dirname(to)
        if not d or not o or not mirrored(d, o)[0]:
            continue
        while (os.path.basename(d) == os.path.basename(o) and os.path.dirname(o)
               and roots.find(os.path.dirname(d)) == dep and mirrored(os.path.dirname(d), os.path.dirname(o))[0]):
            d, o = os.path.dirname(d), os.path.dirname(o)
        trees.add((dep, d, o))
    return sorted(trees)


def record(args, given=None):
    """(GIVEN: the ports it was given, when it starts again for a build
    that turns out not to have started from nothing.)"""
    piece, out = args["--piece"], args["--out"]
    kept_tree = given is not None
    given = sys.stdin.read() if given is None else given
    spec = Spec(given)
    rec = Record()
    rec.piece, rec.own, rec.lines = piece, args["--own"], list(spec.lines)
    build, store = args.get("--build"), args.get("--store")
    files = spec.files()

    # The headers the compiles read, by the port they are of: one the
    # key names, or another (a port under one of those, whose headers
    # theirs bring), required the same.
    for dep in spec.order:
        if not files.get(dep):
            fail("%s: none of its outputs is here, and nothing can be required of it" % dep)
    # The headers the build before this one read (carry): a build in a
    # tree it kept compiles what changed, and only those compiles are in
    # the log. `H DEP` there (`*`: every port): what was read of it is
    # not known, and all its headers are required as they are.
    read_, whole = [], set()
    seen, asks, earlier, opened_before = set(), set(), set(), set()
    for line in (logged_lines(os.path.join(build, "headers")) if build else None) or ():
        read_ += logged(line)
    for _, path in kept_headers(build) if build else ():
        read_ += logged(path)
    # (Nothing of them for a build that started from nothing.)
    mine = {}
    for root in spec.own:
        for path in walk(root):
            mine[path] = raw_hash(os.path.join(ROOT, path))
    copies, others = find_copies(mine, files)
    alone = bool(build and args.get("--before")) and not kept_tree and from_nothing(build, spec, mine, copies)
    for raw in sorted(lines_of(args["--before"])) if args.get("--before") and not alone else ():
        word, _, rest = raw.partition(" ")
        if word == "h":
            read_.append(unquote(rest))
        elif word == "H":
            whole.add(rest)
        elif word == "i":
            asks.add(unquote(rest))
        elif word == "f":
            opened_before.add(unquote(rest))
        elif word == "names":
            earlier.add(raw)
    headers, strangers = {}, {}
    for path in read_:
        if not os.path.isfile(os.path.join(ROOT, path)) or spec.mine(path):
            continue
        dep = spec.roots.find(path)
        if dep is not None:
            headers.setdefault(path, dep)
        elif spec.others.find(path) is not None:
            strangers.setdefault(path, spec.others.find(path))
    for path, dep in sorted(list(headers.items()) + list(strangers.items())):
        data = read(path)
        scan(data, seen, asks, False)
        rec.compile.append("h %s %s %s %s" % (dep, quote(path), sha(data), " ".join(said(c) for c in chunks(data))))
    # What its compiles saw beside those: their own sources and headers,
    # and their flags. Where one of them could not be read, or the build
    # before left no record, nothing says which names the build saw or
    # which headers it asked for: all of them (`i *`).
    theirs = {os.path.join(ROOT, path) for path in list(headers) + list(strangers)}
    more, more_asks, lost = saw(build, theirs) if build else (set(), set(), None)
    seen |= more
    asks |= more_asks
    if lost or "*" in whole:
        asks.add("*")
    # A port none of whose headers was seen read: the build read none
    # (a Rust program's), or by a compiler that does not say (any but
    # clang). Nothing tells the two apart, so all of them are required
    # as they are; and those of a port the build before left so.
    for dep in spec.order:
        own = [p for p in files.get(dep, []) if is_header(p)]
        if own and (dep not in headers.values() or dep in whole or "*" in whole):
            rec.compile.append("H %s %s" % (dep, tree_hash(own)))
    # Its own installed headers are its interface: the ports over it
    # compile against them beside its dependencies' headers. (But a copy
    # of a dependency's file, which is copied anew when that one changes:
    # its names are the dependency's.)
    for path in sorted(mine):
        if is_header(path) and path not in copies and not os.path.islink(os.path.join(ROOT, path)):
            scan(read(path), seen, asks)
    rec.compile += ["i " + quote(name) for name in sorted(asks)]
    # The headers it did not read that are named as one it read, or that
    # one of those asks for (__has_include): there already. A header of
    # such a name that comes later may be found in the place of the one
    # read, or change what the one that asks declares.
    read_names = {os.path.basename(path) for path in headers}
    for dep in spec.order:
        for path in sorted(files.get(dep, [])):
            if is_header(path) and path not in headers and (
                    os.path.basename(path) in read_names or asked(path, asks)):
                rec.compile.append("n %s %s" % (dep, quote(path)))
    # What its own archives leave undefined, and which archives of a
    # dependency define it: those of the same machine (a port's archives
    # are of every arch, and each arch's are linked with its own libc),
    # every one of them (a port built against two libcs has an archive
    # for each, and nothing says which of them one is linked with: a
    # symbol that goes from either is gone for the archive that needs it
    # there).
    # (What one of its archives leaves to another of its own is not
    # taken off: the other may be the one for another libc, which does
    # not define what this libc's does.)
    undefined = {}
    for path in sorted(mine):
        if is_archive(path) and not os.path.islink(os.path.join(ROOT, path)):
            undefined.setdefault(machine(path), set()).update(symbols(path, undefined=True) - symbols(path))
    for dep in spec.order:
        for path in sorted(files.get(dep, [])):
            if not is_archive(path) or not any(undefined.values()):
                continue
            theirs, of, names = symbols(path), machine(path), set()
            for m in undefined:
                if m is None or of is None or m == of:
                    names |= undefined[m] & theirs
            if names:
                rec.compile.append("s %s %s %s" % (dep, quote(path), " ".join(sorted(names))))

    # An archive of its own that holds objects of a dependency's (two
    # archives made one, x11-dev's libX11.a) holds them as they were:
    # that archive of the dependency is required as it is.
    archives = [p for p in sorted(mine) if p.endswith(".a") and p not in copies
                and not os.path.islink(os.path.join(ROOT, p))]
    for dep in spec.order if archives else ():
        theirs = [p for p in sorted(files.get(dep, []))
                  if is_archive(p) and not os.path.islink(os.path.join(ROOT, p))]
        for path, holder in sorted(embedded(archives, theirs).items()):
            rec.compile.append("e %s %s %s %s" % (dep, quote(path), raw_path_hash(path), quote(holder)))

    # The programs among its outputs, and the links that make them.
    tmp = tempfile.mkdtemp(prefix="requires.", dir=os.path.dirname(os.path.abspath(out)))
    try:
        links = Links(build or "", spec, mine, store or "", tmp)
        hosts = 0
        for path in sorted(mine):
            full = os.path.join(ROOT, path)
            made = None if os.path.islink(full) or path in copies else elf(full)
            if made is None:
                continue
            if made.host():
                hosts += 1
            elif not (build and store and links.program(path, made)):
                rec.opaque.append(path)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    # (A program whose link was not seen, or of the build machine's own
    # linker: nothing says which objects it is of, and the build is not
    # known to have started from nothing.)
    if alone and (rec.opaque or hosts):
        return record(args, given)
    # An object or archive of the build's own that a kept link read and
    # that holds a dependency's objects (their archive made anew in a
    # directory of the build's, an object taken out of it) holds them as
    # they were, as an archive among the outputs does; so does a copy of
    # one of two files of theirs that are the same.
    holders = {x.place: rel(x.was) or x.was for r in links.kept for x in r.inputs if x.kind == "own"}
    for dep in spec.order if holders else ():
        theirs = [p for p in sorted(files.get(dep, []))
                  if is_archive(p) and not os.path.islink(os.path.join(ROOT, p))]
        for path, holder in sorted(embedded(sorted(holders), theirs).items()):
            rec.compile.append("e %s %s %s %s" % (dep, quote(path), raw_path_hash(path), quote(holders[holder])))
    for path, holder in sorted(set(links.same)):
        rec.compile.append("e %s %s %s %s" % (spec.roots.find(path), quote(path), raw_path_hash(path), quote(holder)))
    linked = set()
    for r in links.kept:
        rec.recipes[r.id] = r
        r.words = [to_token(w) for w in r.words]
        for x in r.inputs:
            x.was = to_token(x.was)
            if x.kind == "link":
                x.ref = x.ref.id
            elif x.kind == "dep":
                linked.add(x.ref)
    rec.key = args["--key"]
    if links.stored or any(x.kind == "own" for r in links.kept for x in r.inputs):
        rec.store = args["--key"]
    if hosts:
        rec.image = spec.image
    rec.copies = sorted((dep, frm, to, digest) for to, (dep, frm, digest) in copies.items())
    rec.same = sorted((dep, frm, to) for to, more in others.items() for dep, frm in more)
    rec.trees = find_trees(copies, spec.roots)
    # The rest of what it made: there while the record speaks for it.
    rec.made = sorted(path for path in mine if path not in copies)
    if rec.opaque:
        rec.links = {dep: tree_hash(link_files(files.get(dep, [])), raw_path_hash) for dep in spec.order}

    # Their other files (the pkg-config files, the data): whole, the ones
    # the build opened (`f`; and the ones a build before it in its tree
    # did: what a configuration read is not read twice); the others have
    # to be there (`g`). All of them whole where nothing says which were
    # opened (no watch, or a build before it that left no record), and a
    # symbolic link, which is read without an open.
    opened = opens(build) if build else None
    for dep in spec.order:
        for path in sorted(files.get(dep, [])):
            full = os.path.join(ROOT, path)
            if is_header(path) or is_archive(path) or is_tool(path) or path in headers or path in linked:
                continue
            if not os.path.islink(full) and is_program(full):
                continue
            if (opened is None or path in opened or path in opened_before or "*" in whole
                    or "*" in opened_before or os.path.islink(full)):
                rec.compile.append("f %s %s %s" % (dep, quote(path), file_hash(path)))
            else:
                rec.compile.append("g %s %s" % (dep, quote(path)))
    names = Names.of(seen)
    rec.compile += sorted(earlier | {"names %d %s" % (names.bits, bytes(names.data).hex())})
    write(out, rec.body())
    told, kept = [], sum(len(r.outs) for r in links.kept)
    if kept or rec.opaque:
        told.append("%d of %d programs can be linked again" % (kept, kept + len(rec.opaque)))
    if rec.opaque:
        told.append("not %s" % ", ".join("%s (%s)" % (path, links.why.get(path, "its build was not watched"))
                                         for path in rec.opaque[:3])
                    + (" (and %d more)" % (len(rec.opaque) - 3) if len(rec.opaque) > 3 else ""))
    if rec.copies:
        told.append("%d files are copies of a dependency's" % len(rec.copies))
    if lost:
        told.append("what its compiles saw is not all known (%s is not there to be read): "
                    "a header of a dependency may gain nothing" % lost)
    if alone:
        told.append("it made every directory it compiled and linked in, and every object in what it made: "
                    "nothing of the build before it is required")
    others_ = [raw[0] for raw in rec.compile if raw.startswith(("f ", "g "))]
    if opened is not None and others_:
        told.append("%d of the %d other files of its dependencies opened" % (others_.count("f"), len(others_)))
    print("; ".join(["%d headers read" % (len(headers) + len(strangers))] + told))


def carry(record_, out):
    """To OUT: the headers RECORD_ requires, the names its build saw and
    the other files it opened, for the record of the build that replaces
    it (record --before). One that cannot be read says nothing of what
    its build read: every port's headers and files, whole."""
    body = load(record_)
    rec = Record.parse(body) if body is not None else None
    lines = ["H *"]
    if isinstance(rec, Record):
        lines = []
        for raw in rec.compile:
            fields = raw.split(" ")
            if fields[0] == "h":
                lines.append("h " + fields[2])
            elif fields[0] == "H":
                lines.append("H " + fields[1])
            elif fields[0] == "f":
                lines.append("f " + fields[2])
            elif fields[0] in ("i", "names"):
                lines.append(raw)
    with open(out, "a", encoding="utf-8", errors="surrogateescape") as f:
        f.write("".join(line + "\n" for line in lines))
    return 0


def carry_log(log, out):
    """To OUT: the headers the compiles of a build logged (LOG), what
    they saw beside them (saw()) and the other files it opened (opens()),
    for the record of the build that goes on from its tree."""
    build = os.path.dirname(log)
    said_ = list(logged_lines(log) or ()) + [path for _, path in kept_headers(build)]
    lines = sorted({"h " + quote(path) for line in said_ for path in logged(line)
                    if os.path.isfile(os.path.join(ROOT, path))})
    seen, asks, lost = saw(build)
    names = Names.of(seen)
    lines += ["i " + quote(name) for name in sorted(asks | ({"*"} if lost else set()))]
    opened = opens(build)
    lines += ["f " + quote(path) for path in sorted(opened if opened is not None else ["*"])]
    lines.append("names %d %s" % (names.bits, bytes(names.data).hex()))
    with open(out, "a", encoding="utf-8", errors="surrogateescape") as f:
        f.write("".join(line + "\n" for line in lines))
    return 0


def raw_path_hash(path):
    return raw_hash(os.path.join(ROOT, path))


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


def say(verdict, why):
    print("%s: %s" % (verdict, why))
    return 0 if verdict in ("reuse", "relink", "repackage") else 1


def some(items, limit=3):
    items = list(items)
    return ", ".join(items[:limit]) + (" (and %d more)" % (len(items) - limit) if len(items) > limit else "")


def compiled(rec, spec):
    """Whether what the compiles of REC's build took of its dependencies
    is all still there: None, or the requirement that fails."""
    items, asks, filters = [], set(), []
    for raw in rec.compile:
        word, _, rest = raw.partition(" ")
        if word == "i":
            asks.add(unquote(rest))
        elif word == "names":
            bits, data = rest.split(" ", 1)
            filters.append(Names(int(bits), bytes.fromhex(data)))
        else:
            items.append((word, rest.split(" ")))
    if not filters:
        return "its record is not whole"
    names = Seen(filters, "*" in asks)
    unseen = " (a file its compiles read was not there when the build ended: every name counts as seen)"
    files, cache, found = spec.files(), {}, {}
    known = {unquote(fields[1]) for word, fields in items if word in ("h", "n")}
    read_names = {os.path.basename(unquote(fields[1])) for word, fields in items if word == "h"}
    # Every requirement, also of a port whose line is what it was: the
    # lines say where to look first, the files what is there.
    for word, fields in items:
        dep = fields[0]
        if word == "n":
            continue
        if word == "H":
            if tree_hash([p for p in files.get(dep, []) if is_header(p)]) != fields[1]:
                return "%s: its headers changed, and nothing says which of them the build read" % dep
            continue
        path = unquote(fields[1])
        if not os.path.lexists(os.path.join(ROOT, path)):
            return "%s: %s is gone" % (dep, path)
        if word == "h":
            data = read(path)
            if sha(data) != fields[2]:
                why, changed = changes(unsaid(fields[3:]), chunks(data))
                if why:
                    return "%s: %s: %s" % (dep, path, why)
                for key, (name, how, tail) in changed.items():
                    found.setdefault(key, (name, "%s: %s" % (dep, path), how, tail))
        elif word == "g":
            pass  # (there: it was not opened)
        elif word == "f":
            if file_hash(path) != fields[2]:
                return "%s: %s changed" % (dep, path)
        elif word == "e":
            if raw_path_hash(path) != fields[2]:
                return "%s: %s changed, and %s holds its objects" % (dep, path, unquote(fields[3]))
        else:
            if path not in cache:
                cache[path] = symbols(path)
            gone = [n for n in fields[2:] if n not in cache[path]]
            if gone:
                return "%s: %s no longer defines %s" % (dep, path, some(gone, 5))
    # The declarations that came, went or changed in the headers it read:
    # whether the build used one of their names.
    if found:
        why = reach(found, [(fields[0], unquote(fields[1])) for word, fields in items if word == "h"], names)
        if why:
            return why + (unseen if names.every and "had seen" in why else "")
    # A header that was not there: named as one the build read, a compile
    # may now find it first; one a header the build read asks for
    # (__has_include), that header now declares something else.
    for dep in sorted(files):
        for path in files[dep]:
            if not is_header(path) or path in known:
                continue
            if os.path.basename(path) in read_names:
                return "%s: %s is new, and named as a header the build read" % (dep, path)
            if asked(path, asks):
                return "%s: %s is new, and %s" % (dep, path, (
                    "a file its compiles read was not there when the build ended: one may ask whether it is there"
                    if "*" in asks else "a header the build read asks whether it is there"))
    return None


def copy_file(src, dst):
    """DST: SRC as it is (a symbolic link as one), in the place of what
    was there, with that file's mode when there was one."""
    tmp = "%s.tmp.%d" % (dst, os.getpid())
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if os.path.islink(src):
        os.symlink(os.readlink(src), tmp)
    else:
        shutil.copyfile(src, tmp)
        shutil.copymode(dst if os.path.isfile(dst) and not os.path.islink(dst) else src, tmp)
    os.replace(tmp, dst)


def check(args):
    body = load(args["--record"])
    if body is None:
        return say("recompile", "no record of what its build required")
    spec = Spec(sys.stdin.read())
    rec = Record.parse(body)
    if not isinstance(rec, Record):
        return say("recompile", "its record has a line this check does not know: %s" % brief(rec))
    if rec.piece != args["--piece"]:
        return say("recompile", "the record is of %s" % (rec.piece or "nothing"))
    if rec.own != args["--own"]:
        return say("recompile", "its own sources changed")
    # (--stamp: the key its stamp holds; --key: the key of now, the
    # record's when the answer is that what is here serves.)
    if "--stamp" in args and rec.key != args["--stamp"]:
        return say("recompile", "what is here was built again with nothing watching: its record is of the build before")
    key = args.get("--key", rec.key)
    if any(line.startswith("dep-hash-unknown:") for line in spec.lines):
        return say("recompile", "the outputs of a port it builds against are not known")
    was = {piece_of(line): line for line in rec.lines}
    now = {piece_of(line): line for line in spec.lines}
    if "" in was or "" in now or sorted(was) != sorted(now):
        return say("recompile", "the ports its key names changed")
    changed = [dep for dep in was if was[dep] != now[dep]]
    files = spec.files()
    for dep in sorted(now):
        if not files.get(dep):
            return say("recompile", "%s: none of its outputs is here" % dep)
    if rec.image and rec.image != spec.image:
        return say("recompile", "its outputs hold programs of the build machine, built in another CI image")
    why = compiled(rec, spec)
    if why:
        return say("recompile", why)

    # What it links and what it copies, of the files as they are now.
    hashes = {}

    def now_hash(path):
        if path not in hashes:
            full = os.path.join(ROOT, path)
            hashes[path] = raw_hash(full) if os.path.lexists(full) else None
        return hashes[path]

    recopy, remove, add, restore = [], [], [], []
    copied = {to: frm for _, frm, to, _ in rec.copies}
    for dep, frm, to in rec.same:
        if to in copied and now_hash(frm) != now_hash(copied[to]):
            return say("recompile", "%s: %s and %s were the same file and no longer are: nothing says which of them "
                       "%s is a copy of" % (dep, frm, copied[to], to))
    for dep, frm, to, digest in rec.copies:
        if now_hash(frm) is None:
            if not any(d == dep and frm.startswith(tree + "/") for d, tree, _ in rec.trees):
                return say("recompile", "%s: %s is gone, which %s is a copy of" % (dep, frm, to))
            remove.append((dep, frm, to, digest))
        elif now_hash(frm) != digest:
            recopy.append((dep, frm, to, digest))
        elif now_hash(to) != digest:
            # The copy is gone, or no longer the file: made again.
            restore.append((dep, frm, to, digest))
    for dep, tree, under in rec.trees:
        for frm in files.get(dep, []):
            if frm.startswith(tree + "/") and under + frm[len(tree):] not in copied:
                to = under + frm[len(tree):]
                if os.path.lexists(os.path.join(ROOT, to)):
                    return say("recompile", "%s: %s is new, and %s is another file" % (dep, frm, to))
                add.append((dep, frm, to, now_hash(frm)))
    if rec.opaque:
        for dep in sorted(set(rec.links) | set(spec.order)):
            if rec.links.get(dep) != tree_hash(link_files(files.get(dep, [])), raw_path_hash):
                return say("recompile", "%s changed what a program links, and no link of %s was kept" % (
                    dep, some(rec.opaque, 2)))
    for path in [path for rid in sorted(rec.recipes) for _, _, path in rec.recipes[rid].outs] + rec.opaque:
        if not os.path.lexists(os.path.join(ROOT, path)):
            return say("recompile", "%s, a program its build made, is gone" % path)
    # The rest of what its build made, which nothing here can make again
    # (a header of its own, an archive, a data file): a port with one
    # missing is not the one the record is of, whatever its script's own
    # test looks at.
    for path in rec.made:
        if not os.path.lexists(os.path.join(ROOT, path)):
            return say("recompile", "%s, a file its build made, is gone" % path)
    going = {to for _, _, to, _ in remove}
    for rid in sorted(rec.recipes):
        for x in rec.recipes[rid].inputs:
            if x.kind == "self" and x.ref in going:
                return say("recompile", "%s is gone from %s, and the link of %s read it" % (
                    x.ref, some(d for d, _, t, _ in remove if t == x.ref), some(o[2] for o in rec.recipes[rid].outs)))
    # (A copy that changes is read from where it is copied from.)
    fresh = {to: os.path.join(ROOT, frm) for _, frm, to, _ in recopy}
    changing, dirty, more = set(fresh), [], True
    # (One that is put back is what it was, read from there too.)
    fresh.update((to, os.path.join(ROOT, frm)) for _, frm, to, _ in restore)
    causes = set()  # the dependencies' files that changed under a link
    while more:
        more = False
        for rid in sorted(rec.recipes):
            r, again = rec.recipes[rid], False
            for x in r.inputs:
                if x.kind == "dep":
                    if now_hash(x.ref) is None:
                        return say("recompile", "%s is gone, which the link of %s read" % (
                            x.ref, some(o[2] for o in r.outs)))
                    if now_hash(x.ref) != x.sha:
                        again = True
                        causes.add(x.ref)
                elif x.kind == "link":
                    again = again or x.ref in dirty
                elif x.kind == "self" and x.ref in changing:
                    again = True
                    if x.ref in copied and x.ref in fresh:
                        causes.add(copied[x.ref])
            if again and rid not in dirty:
                dirty.append(rid)
                changing.update(path for _, _, path in r.outs)
                more = True
    dirty.sort()
    if not dirty and not recopy and not remove and not add and not restore:
        if changed or rec.key != key:
            rec.lines, rec.key = list(spec.lines), key
            write(args["--record"], rec.body())
        if changed:
            return say("reuse", "%s changed, and still %s what its build required" % (
                some(changed, 6), "supplies" if len(changed) == 1 else "supply"))
        return say("reuse", "nothing it was built from changed")

    # The links to run: the ones that read a changed file, and the ones
    # whose output those read.
    run = set(dirty)
    for rid in sorted(rec.recipes, reverse=True):
        if rid in run:
            run.update(x.ref for x in rec.recipes[rid].inputs if x.kind == "link")
    # (An object of the store is the bytes it is named after, or it is
    # not there: one written since is not linked.)
    store = args.get("--store") or ""
    lacking = set()
    for x in {x.sha: x for rid in run for x in rec.recipes[rid].inputs if x.kind == "own"}.values():
        kept = os.path.join(store, x.sha)
        if not os.path.isfile(kept):
            lacking.add(x.sha)
        elif raw_hash(kept) != x.sha:
            os.unlink(kept)
            lacking.add(x.sha)
    if lacking:
        print("store: %s" % rec.store)
        return 3
    tmp = tempfile.mkdtemp(prefix="requires.", dir=os.path.dirname(os.path.abspath(args["--record"])))
    try:
        raws, made_new = {}, {}
        for rid in sorted(run):
            r, inputs = rec.recipes[rid], {}
            tool = linker(r.tool)
            if tool is None:
                return say("recompile", "no %s here to link %s again" % (r.tool, some(o[2] for o in r.outs)))
            for x in r.inputs:
                if x.kind == "dep":
                    now_ = os.path.join(ROOT, x.ref)
                elif x.kind == "own":
                    now_ = os.path.join(store, x.sha)
                elif x.kind == "link":
                    now_ = raws[x.ref]
                elif x.ref in fresh:
                    now_ = fresh[x.ref]
                elif x.ref in changing or now_hash(x.ref) != x.sha:
                    # (One of its programs that a later link makes: not
                    # a thing a build here does.)
                    return say("recompile", "%s is not the file that was linked" % x.ref)
                else:
                    now_ = os.path.join(ROOT, x.ref)
                inputs[from_token(x.was)] = now_
            raws[rid], reads = os.path.join(tmp, "raw.%d" % rid), []
            why = run_link(tool, [from_token(w) for w in r.words], inputs, raws[rid], tmp, reads)
            if why:
                return say("recompile", "linking %s again failed: %s" % (some(o[2] for o in r.outs) or "an object", why))
            # (A library that is now found before the one that was read,
            # or one that no longer is: another link than the record's.)
            other = sorted(set(reads) ^ set(inputs))
            if other:
                return say("recompile", "the link of %s no longer reads the files it read: %s" % (
                    some(o[2] for o in r.outs) or "an object", some(rel(p) or p for p in other)))
            if rid not in dirty:
                continue
            made = elf(raws[rid])
            for kind, flag, path in r.outs:
                fresh[path] = made_new[path] = os.path.join(tmp, "out.%d" % len(made_new))
                if not strip(raws[rid], fresh[path], kind, flag, made.machine if made else 0):
                    return say("recompile", "no %s here to strip %s" % (kind, path))
        # From here on the outputs change: a failure leaves no record of
        # what they are, and the port is built.
        try:
            for path, new in made_new.items():
                shutil.copymode(os.path.join(ROOT, path), new)
                os.replace(new, os.path.join(ROOT, path))
            for dep, frm, to, _ in recopy + add + restore:
                copy_file(os.path.join(ROOT, frm), os.path.join(ROOT, to))
            for dep, frm, to, _ in remove:
                os.unlink(os.path.join(ROOT, to))
        except OSError as e:
            os.unlink(args["--record"])
            return say("recompile", "its outputs could not be written: %s" % e)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    hashes.clear()
    for rid in dirty:
        for x in rec.recipes[rid].inputs:
            if x.kind in ("dep", "self"):
                x.sha = now_hash(x.ref)
    gone = {to for _, _, to, _ in remove}
    rec.copies = sorted((dep, frm, to, now_hash(frm)) for dep, frm, to, _ in rec.copies + add if to not in gone)
    rec.same = [x for x in rec.same if x[2] not in gone]
    rec.lines, rec.key = list(spec.lines), key
    write(args["--record"], rec.body())
    # What was done, each with the files of the dependencies that asked
    # for it.
    told = []
    if dirty:
        programs = [path for rid in dirty for _, _, path in rec.recipes[rid].outs]
        told.append("linked %s again%s" % (some(programs), " (%s changed)" % some(sorted(causes)) if causes else ""))
    if recopy or add or remove:
        told.append("copied %d of its files anew (%s)" % (len(recopy) + len(add) + len(remove), some(
            ["%s changed" % frm for _, frm, _, _ in recopy] + ["%s is new" % frm for _, frm, _, _ in add]
            + ["%s is gone" % frm for _, frm, _, _ in remove])))
    if restore:
        told.append("put back %d of its files that were gone or no longer a dependency's (%s)" % (
            len(restore), some(to for _, _, to, _ in restore)))
    if not (dirty or recopy or add or remove or changed):
        return say("repackage", ", ".join(told))
    return say("relink" if dirty else "repackage", "%s changed, and still %s what its compiles required: %s" % (
        some(changed, 6) or "a dependency", "supplies" if len(changed) == 1 else "supply", ", ".join(told)))


def main(argv):
    if len(argv) >= 2 and argv[1] == "link" and len(argv) >= 3:
        return link(argv[2:])
    if len(argv) < 2 or argv[1] not in ("record", "check", "compact", "opens", "carry", "carry-log", "chunks") or (
            argv[1] in ("compact", "opens", "carry", "carry-log") and len(argv) != 4):
        print(__doc__, file=sys.stderr)
        return 2
    if argv[1] == "compact":
        return compact(argv[2], int(argv[3]))
    if argv[1] == "opens":
        return watch_opens(argv[2], int(argv[3]))
    if argv[1] == "carry":
        return carry(argv[2], argv[3])
    if argv[1] == "carry-log":
        return carry_log(argv[2], argv[3])
    if argv[1] == "chunks":
        with open(argv[2], "rb") as f:
            for c in chunks(f.read()):
                print(said(c), c.kind + (":" + c.name if c.name else ""), brief(c.text))
        return 0
    args, rest = {}, argv[2:]
    while rest:
        flag = rest.pop(0)
        if not rest:
            fail("no value for " + flag)
        args[flag] = rest.pop(0)
    return record(args) or 0 if argv[1] == "record" else check(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
