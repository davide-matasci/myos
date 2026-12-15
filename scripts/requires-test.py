"""Tests of scripts/requires.py: what a header may gain and still be the
header a build read, and what a record's check answers for a tree that
changed under it. `python3 scripts/requires-test.py` (scripts/test-requires.sh
runs it, with the tests of the shell side)."""
import contextlib
import importlib.util
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location(
    "requires", os.path.join(os.path.dirname(os.path.abspath(__file__)), "requires.py"))
requires = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(requires)

BASE = b"""/* A header. */
#ifndef BASE_H
#define BASE_H
#include <stddef.h>
#define BASE_MAX 16
typedef unsigned long base_size;
struct base_point {
    int x;
    int y;
};
enum base_kind { BASE_A, BASE_B };
int base_add(int a, int b);
static inline int base_twice(int a) { return a + a; }
#ifdef __cplusplus
extern "C" {
#endif
void base_free(struct base_point *p);
#ifdef __cplusplus
}
#endif
#define BASE_SWAP(a, b) do { \\
    int t = (a); (a) = (b); (b) = t; \\
} while (0)
#endif
"""


def verdict(old, new, seen=None):
    """None when a build that read OLD can keep what it built now that the
    header is NEW, else the reason."""
    names = requires.Names.of(set(requires.IDENT.findall(old)) | set(seen or ()))
    return requires.compatible([c.fp for c in requires.chunks(old)], requires.chunks(new), names)


class Headers(unittest.TestCase):
    def same(self, new, seen=None):
        self.assertIsNone(verdict(BASE, new, seen))

    def differs(self, new, seen=None, why=""):
        got = verdict(BASE, new, seen)
        self.assertIsNotNone(got)
        self.assertIn(why, got)

    def test_itself(self):
        self.same(BASE)

    def test_comments_and_spacing_are_not_declarations(self):
        self.same(BASE.replace(b"/* A header. */", b"// Another comment.\n\n").replace(b"int base_add(int a, int b);", b"int   base_add( int a,\n  int b );"))

    def test_a_declaration_added(self):
        self.same(BASE.replace(b"int base_add", b"int base_sub(int a, int b);\nint base_add"))
        self.same(BASE.replace(b"enum base_kind", b"struct base_box { long w, h; };\nenum base_kind"))
        self.same(BASE.replace(b"void base_free", b"void base_new(void);\nvoid base_free"))
        self.same(BASE.replace(b"static inline", b"static inline int base_thrice(int a) { return 3 * a; }\nstatic inline"))

    def test_a_block_added_under_a_conditional(self):
        self.same(BASE.replace(b"int base_add", b"#ifdef BASE_EXTRAS\nint base_sub(int a, int b);\n#else\nextern int base_none;\n#endif\nint base_add"))

    def test_a_struct_that_changed(self):
        self.differs(BASE.replace(b"int y;", b"int y;\n    int z;"), why="gone or changed")
        self.differs(BASE.replace(b"int x;\n    int y;", b"int y;\n    int x;"), why="struct base_point")
        self.differs(BASE.replace(b"typedef unsigned long base_size", b"typedef unsigned int base_size"))
        self.differs(BASE.replace(b"BASE_A, BASE_B", b"BASE_A, BASE_C, BASE_B"))

    def test_a_declaration_gone_or_moved(self):
        self.differs(BASE.replace(b"int base_add(int a, int b);\n", b""))
        self.differs(BASE.replace(b"int base_add(int a, int b);", b"long base_add(long a, long b);"))
        # After the inline function that may call it: no longer the header that was read.
        moved = BASE.replace(b"int base_add(int a, int b);\n", b"").replace(b"#ifdef __cplusplus\nextern", b"int base_add(int a, int b);\n#ifdef __cplusplus\nextern", 1)
        self.differs(moved)

    def test_inline_code_that_changed(self):
        self.differs(BASE.replace(b"return a + a;", b"return 2 * a;"))
        self.differs(BASE.replace(b"int t = (a);", b"long t = (a);"))

    def test_a_macro(self):
        self.differs(BASE.replace(b"BASE_MAX 16", b"BASE_MAX 32"))
        # A new one changes nothing that was there...
        self.same(BASE.replace(b"typedef", b"#define BASE_MIN 1\ntypedef"))
        # ...unless the build had seen its name: it would now expand.
        self.differs(BASE.replace(b"typedef", b"#define base_size long\ntypedef"), why="base_size")
        self.differs(BASE.replace(b"typedef", b"#define BASE_EXTRAS 1\ntypedef"), seen=[b"BASE_EXTRAS"], why="BASE_EXTRAS")
        self.differs(BASE.replace(b"typedef", b"#define BASE_F(x) x\ntypedef"), seen=[b"BASE_F"])

    def test_a_declaration_moved_under_a_conditional(self):
        self.differs(BASE.replace(b"int base_add(int a, int b);", b"#ifdef BASE_EXTRAS\nint base_add(int a, int b);\n#endif"))
        self.differs(BASE.replace(b"#ifndef BASE_H", b"#ifndef BASE_H_"))

    def test_additions_that_act_on_what_follows(self):
        for line in (b"#include <stdint.h>", b"#undef BASE_MAX", b"#pragma pack(1)", b"#error no", b"#include_next <base.h>"):
            self.differs(BASE.replace(b"typedef", line + b"\ntypedef"), why="acts on what follows")
        self.differs(BASE.replace(b"enum base_kind", b"namespace base {\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"extern \"C\" {\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"}\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"template <class T> struct base_t { T v; };\nenum base_kind"))
        # Tokens with no end of their own: they would run into the next declaration.
        self.differs(BASE.replace(b"#ifdef __cplusplus\nextern", b"__attribute__((packed))\n#ifdef __cplusplus\nextern", 1))

    def test_a_directive_inside_a_declaration_is_part_of_it(self):
        old = b"struct s {\n    int a;\n#ifdef WIDE\n    long b;\n#endif\n};\n"
        self.assertEqual([c.kind for c in requires.chunks(old)], ["p"])
        self.assertIsNotNone(verdict(old, old.replace(b"#ifdef WIDE", b"#ifndef WIDE")))
        self.assertIsNone(verdict(old, old + b"struct t { int a; };\n"))

    def test_chunks_of_a_function_and_an_initializer(self):
        kinds = [(c.kind, c.name) for c in requires.chunks(
            b"int f(void) { return 1; }\nint g(void);\nstatic const int t[] = { 1, 2 };\n#define M(x) x\nint")]
        self.assertEqual(kinds, [("p", ""), ("p", ""), ("p", ""), ("d", "M"), ("u", "")])

    def test_literals_and_continuations(self):
        a = b'const char *s = "a;b}{";\nconst char c = \';\';\n#define LONG 1 + \\\n  2\nint after;\n'
        self.assertEqual([c.kind for c in requires.chunks(a)], ["p", "p", "d", "p"])
        self.assertIsNotNone(verdict(a, a.replace(b"a;b}{", b"a;c}{")))
        raw = b'const char *r = R"x(a;"b)x";\nint after;\n'
        self.assertEqual([c.kind for c in requires.chunks(raw)], ["p", "p"])


class NamesFilter(unittest.TestCase):
    def test_every_name_added_is_found(self):
        names = ["name%d" % i for i in range(5000)]
        f = requires.Names.of(names)
        self.assertTrue(all(n in f for n in names))
        again = requires.Names(f.bits, bytes(f.data))
        self.assertTrue(all(n in again for n in names) and b"name7" in again)
        strangers = sum(("other%d" % i) in f for i in range(5000))
        self.assertLess(strangers, 250)


class Paths(unittest.TestCase):
    def test_quote(self):
        for path in ("target/a b/c%d.h", "target/plain.h", "target/tab\there"):
            self.assertNotIn(" ", requires.quote(path))
            self.assertEqual(requires.unquote(requires.quote(path)), path)

    def test_logged(self):
        root = requires.ROOT
        try:
            requires.ROOT = "/checkout"
            self.assertEqual(requires.logged("/checkout/target/p/include/p.h"), ["target/p/include/p.h"])
            self.assertEqual(requires.logged("/checkout/target/b/../p/include/p.h"), ["target/p/include/p.h"])
            self.assertEqual(requires.logged("/usr/include/stdio.h"), [])
            self.assertIn("target/p/include/p.h", requires.logged("../../p/include/p.h"))
            self.assertIn("target/p/include/p.h", requires.logged("../../target/p/include/p.h"))
            # From a build directory below another one, and back up through it.
            self.assertIn("target/p/include/p.h", requires.logged("../sub/../../p/include/./p.h"))
            self.assertEqual(requires.logged("../.."), [])
        finally:
            requires.ROOT = root


class Log(unittest.TestCase):
    """The compilers' log, kept small while they write it."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="myos-requires-test.")
        self.addCleanup(shutil.rmtree, self.dir)
        self.log = os.path.join(self.dir, "headers")

    def append(self, *lines):
        with open(self.log, "a") as f:
            f.write("".join(line + "\n" for line in lines))

    def test_no_log(self):
        self.assertIsNone(requires.logged_lines(self.log))

    def test_a_round_folds_what_nobody_writes(self):
        seen, quiet = set(), {}
        self.append("a.h", "b.h", "a.h")
        requires.compact_round(self.log, seen, quiet, rotate=1)
        self.assertFalse(os.path.exists(self.log))
        part, = requires.log_parts(self.log)
        # A compiler that had the log open goes on writing to the part.
        with open(part, "a") as late:
            self.append("c.h")
            for _ in range(3):
                requires.compact_round(self.log, seen, quiet, rotate=1 << 30)
            self.assertTrue(os.path.exists(part))
            late.write("late.h\n")
        if requires.open_files() is None:
            self.skipTest("this system does not say which files are open")
        # Free, but written since it was last looked at: not this round.
        requires.compact_round(self.log, seen, quiet, rotate=1 << 30)
        self.assertTrue(os.path.exists(part))
        requires.compact_round(self.log, seen, quiet, rotate=1 << 30)
        self.assertFalse(os.path.exists(part))
        with open(self.log + ".set") as f:
            self.assertEqual(f.read(), "a.h\nb.h\nlate.h\n")
        self.assertEqual(requires.logged_lines(self.log), {"a.h", "b.h", "c.h", "late.h"})
        # The next part adds what is new.
        self.append("a.h", "d.h")
        for _ in range(3):
            requires.compact_round(self.log, seen, quiet, rotate=1)
        with open(self.log + ".set") as f:
            self.assertEqual(f.read(), "a.h\nb.h\nlate.h\nc.h\nd.h\n")
        self.assertEqual(requires.log_parts(self.log), [])

    def test_every_place_is_read(self):
        with open(self.log + ".set", "w") as f:
            f.write("set.h\ncut-sh")  # stopped in the middle of a line
        with open(self.log + ".12", "w") as f:
            f.write("part.h\n")
        with open(self.log + ".tmp", "w") as f:
            f.write("not-a-part.h\n")
        self.append("live.h")
        self.assertEqual(requires.logged_lines(self.log), {"set.h", "cut-sh", "part.h", "live.h"})

    def test_it_ends_with_the_build(self):
        child = subprocess.Popen([sys.executable, "-c", "pass"])
        child.wait()
        # (compact() sleeps a round before it looks.)
        rounds, requires.ROUND = requires.ROUND, 0
        self.addCleanup(setattr, requires, "ROUND", rounds)
        with open(self.log + ".set", "w") as f:
            f.write("set.h\ncut-sh")
        self.assertEqual(requires.compact(self.log, child.pid), 0)
        # A line it was stopped in is not the start of the next one.
        with open(self.log + ".set") as f:
            self.assertEqual(f.read(), "set.h\ncut-sh\n")


@unittest.skipUnless(shutil.which("cc") and shutil.which("ar") and shutil.which("nm"), "needs cc, ar and nm")
class Records(unittest.TestCase):
    """A record made of a small tree, checked after the tree changed."""

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="myos-requires-test.")
        self.addCleanup(shutil.rmtree, self.root)
        self.old_root, requires.ROOT = requires.ROOT, self.root
        self.addCleanup(setattr, requires, "ROOT", self.old_root)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.put("target/dep/include/dep/kinds.h", "enum dep_kind { DEP_A };\n")
        self.put("target/dep/include/dep/unread.h", "struct dep_unread { int a; };\n")
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=%s/target/dep\nCflags: -I${prefix}/include\n" % self.root)
        self.put("target/dep/bin/dep-tool", "#!/bin/sh\necho 1\n")
        self.put("target/dep-host/bin/gen", "#!/bin/sh\necho 1\n")
        self.put("target/dep/plugin/only-linked.h", "int only_linked;\n")
        self.put("target/other/include/other.h", "int other;\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 0; }\nint dep_g(void) { return 1; }\nint dep_h(void) { return 2; }\n")
        self.archive("target/own/lib/libown.a", "int dep_f(void *s);\nint own_f(void) { return dep_f(0); }\n")
        self.put("target/own/include/own.h", "int own_f(void);\n#ifdef OWN_WIDE\nlong own_w;\n#endif\n")
        self.put("log", "\n".join(os.path.join(self.root, p) for p in (
            "target/dep/include/dep.h", "target/dep/include/dep/kinds.h", "target/own/include/own.h")) + "\n/usr/include/stdio.h\n")
        self.record()

    def put(self, path, text):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)

    def archive(self, path, source):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        c = os.path.join(self.root, "t.c")
        with open(c, "w") as f:
            f.write(source)
        subprocess.run(["cc", "-c", c, "-o", c[:-2] + ".o"], check=True)
        if os.path.exists(full):
            os.remove(full)
        subprocess.run(["ar", "rcs", full, c[:-2] + ".o"], check=True, stderr=subprocess.DEVNULL)

    SPEC = ("line dep outputs-compile:dep:1\nline quiet outputs:quiet:1\n"
            "root dep target/dep\nroot dep target/dep-host\nskip dep target/dep/plugin\n"
            "own target/own\nother other target/other\nother dep target/dep\n")

    def run_tool(self, fn, args, stdin):
        out, old = io.StringIO(), sys.stdin
        sys.stdin = io.StringIO(stdin)
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
                try:
                    status = fn(args) or 0
                except SystemExit as e:
                    status = e.code
        finally:
            sys.stdin = old
        return status, out.getvalue().strip()

    def record(self, library=True, spec=None):
        args = {"--out": os.path.join(self.root, "record"), "--piece": "own", "--own": "OWN",
                "--headers": os.path.join(self.root, "log")}
        if library:
            args["--library"] = True
        return self.run_tool(requires.record, args, spec or self.SPEC)

    def check(self, dep="2", quiet="1", own="OWN", piece="own", restamp=False):
        args = {"--record": os.path.join(self.root, "record"), "--piece": piece, "--own": own, "--library": True}
        if restamp:
            args["--restamp"] = True
        return self.run_tool(requires.check, args, "dep outputs-compile:dep:%s\nquiet outputs:quiet:%s\n" % (dep, quiet))

    def test_nothing_changed(self):
        self.assertEqual(self.check(dep="1"), (0, ""))
        status, why = self.check()
        self.assertEqual(status, 0)
        self.assertIn("dep changed, and still supplies", why)

    def test_what_the_record_holds(self):
        with open(os.path.join(self.root, "record")) as f:
            body = f.read()
        self.assertNotIn(self.root, body)
        self.assertIn("\nh dep target/dep/include/dep.h ", body)
        self.assertIn("\ns dep target/dep/lib/libdep.a dep_f\n", body)
        self.assertIn("\nf dep target/dep/lib/pkgconfig/dep.pc ", body)
        # Neither a header (read or not), a build host's tool, nor what is only linked.
        for path in ("unread.h", "dep-host/bin/gen", "only-linked.h", "target/own/"):
            self.assertNotIn(path, body.replace("root dep target/dep-host", ""))

    def test_compatible_changes(self):
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_new(void);\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.put("target/dep/include/dep/unread.h", "struct dep_unread { long a; };\n")
        self.put("target/dep/include/dep/new.h", "struct dep_new { long a; };\n")
        self.put("target/dep-host/bin/gen", "#!/bin/sh\necho 2\n")
        self.put("target/dep/plugin/only-linked.h", "long only_linked;\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 5; }\nint dep_new(void) { return 3; }\n")
        self.assertEqual(self.check()[0], 0)

    def test_a_checkout_elsewhere(self):
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/__w/myos/myos/target/dep\nCflags: -I${prefix}/include\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/__w/myos/myos/target/dep\nCflags: -I${prefix}/include -DDEP_WIDE\n")
        self.assertEqual(self.check(), (1, "dep: target/dep/lib/pkgconfig/dep.pc changed"))

    def test_a_header_it_read_changed(self):
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { long a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("dep: target/dep/include/dep.h: a declaration the build read is gone or changed", why)
        self.assertIn("(now there: struct dep_s { long a", why)
        # Whatever the port's key line says.
        self.assertEqual(self.check(dep="1")[0], 1)

    def test_a_macro_its_own_headers_test(self):
        self.put("target/dep/include/dep/kinds.h", "enum dep_kind { DEP_A };\n#define OWN_WIDE 1\n")
        status, why = self.check()
        self.assertEqual((status, "OWN_WIDE" in why), (1, True))

    def test_a_header_gone(self):
        os.remove(os.path.join(self.root, "target/dep/include/dep/kinds.h"))
        self.assertEqual(self.check(), (1, "dep: target/dep/include/dep/kinds.h is gone"))

    def test_a_new_header_named_as_one_it_read(self):
        self.put("target/dep/include/first/kinds.h", "enum dep_kind { DEP_A };\n")
        self.assertEqual(self.check(), (1, "dep: target/dep/include/first/kinds.h is new, and named as a header the build read"))

    def test_one_that_was_there_is_not_new(self):
        self.put("target/dep/include/second/dep.h", "int second;\n")
        self.record()
        self.put("target/dep/include/second/dep.h", "long second;\n")
        self.assertEqual(self.check()[0], 0)

    def test_a_new_header_one_it_read_asks_for(self):
        # dep.h declares one thing or another by whether a header is there.
        asks = ("#include <dep/kinds.h>\n#if __has_include(<dep/wide.h>) && __has_include( \"narrow.h\" )\ntypedef long dep_t;\n"
                "#else\ntypedef int dep_t;\n#endif\nint dep_f(void *s);\n")
        self.put("target/dep/include/dep.h", asks)
        self.put("target/dep/include/dep/narrow.h", "int narrow;\n")
        self.record()
        # One that was there is not new, whatever it holds now.
        self.put("target/dep/include/dep/narrow.h", "long narrow;\n")
        self.put("target/dep/include/dep/broad.h", "int broad;\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/include/dep/wide.h", "int wide;\n")
        self.assertEqual(self.check(), (
            1, "dep: target/dep/include/dep/wide.h is new, and a header the build read asks whether it is there"))

    def test_a_symbol_gone(self):
        self.archive("target/dep/lib/libdep.a", "int dep_g(void) { return 1; }\n")
        self.assertEqual(self.check(), (1, "dep: target/dep/lib/libdep.a no longer defines dep_f"))

    def test_its_own_sources(self):
        self.assertEqual(self.check(dep="1", own="OTHER")[0], 1)
        self.assertEqual(self.check(dep="1", piece="own:x86_64")[0], 1)

    def test_other_ports_in_the_key(self):
        args = {"--record": os.path.join(self.root, "record"), "--piece": "own", "--own": "OWN", "--library": True}
        status, why = self.run_tool(requires.check, args, "dep outputs-compile:dep:1\n")
        self.assertEqual((status, why), (1, "the ports its key names changed"))
        status, why = self.run_tool(requires.check, args, "dep outputs-compile:dep:1\nquiet dep-hash-unknown:quiet\n")
        self.assertEqual(status, 1)

    def test_no_record_or_one_not_understood(self):
        with open(os.path.join(self.root, "record")) as f:
            body = f.read()
        self.put("record", body + "later something\n")
        self.assertEqual(self.check()[0], 1)
        self.put("record", body.replace("myos-requires 1", "myos-requires 0"))
        self.assertEqual(self.check(), (1, "no record of what its build required"))
        # A library's record cut short reads as a program's: not whole.
        self.put("record", "".join(line for line in body.splitlines(True) if not line.startswith("names ")))
        self.assertEqual(self.check(dep="1"), (1, "its record is not whole"))
        os.remove(os.path.join(self.root, "record"))
        self.assertEqual(self.check(dep="1"), (1, "no record of what its build required"))

    def test_restamp(self):
        self.assertEqual(self.check(restamp=True)[0], 0)
        self.assertEqual(self.check(), (0, ""))
        # And still a record: the next change is checked against what was read.
        self.put("target/dep/include/dep.h", "struct dep_s { long a; };\n")
        self.assertEqual(self.check(dep="3")[0], 1)

    def test_a_header_of_a_port_the_key_does_not_cover(self):
        self.put("log", os.path.join(self.root, "target/other/include/other.h") + "\n" + os.path.join(self.root, "target/dep/include/dep.h") + "\n")
        status, why = self.record()
        self.assertEqual(status, 2)
        self.assertIn("other (target/other/include/other.h)", why)
        self.put("log", os.path.join(self.root, "target/dep/plugin/only-linked.h") + "\n")
        self.assertEqual(self.record()[0], 2)

    def test_compiles_that_were_not_logged(self):
        self.put("log", "/usr/include/stdio.h\n")
        status, why = self.record()
        self.assertEqual(status, 2)
        self.assertIn("were not logged", why)
        os.remove(os.path.join(self.root, "log"))
        self.assertEqual(self.record()[0], 2)

    def test_a_program_links_its_dependencies_whole(self):
        self.assertEqual(self.record(library=False, spec="line dep outputs:dep:1\nline quiet outputs:quiet:1\n")[0], 0)
        args = {"--record": os.path.join(self.root, "record"), "--piece": "own", "--own": "OWN"}
        self.assertEqual(self.run_tool(requires.check, args, "dep outputs:dep:1\nquiet outputs:quiet:1\n"), (0, ""))
        self.assertEqual(self.run_tool(requires.check, args, "dep outputs:dep:2\nquiet outputs:quiet:1\n"),
                         (1, "dep changed, which it links whole"))
        # Nor is it a library's record.
        args["--library"] = True
        self.assertEqual(self.run_tool(requires.check, args, "dep outputs:dep:1\nquiet outputs:quiet:1\n"),
                         (1, "its record is not whole"))


if __name__ == "__main__":
    unittest.main()
