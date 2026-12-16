"""Tests of scripts/requires.py: what a header may gain and still be the
header a build read, what a record's check answers for a tree that
changed under it, and the links of a build, kept and run again. `python3 scripts/requires-test.py` (scripts/test-requires.sh
runs it, with the tests of the shell side)."""
import contextlib
import importlib.util
import io
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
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


def verdict(old, new, seen=None, uses=None):
    """None when a build that read OLD can keep what it built now that the
    header is NEW, else the reason. USES: the names its own sources
    spell (every name of OLD when not given: a build that uses all of
    it); SEEN: more of them."""
    names = set(requires.IDENT.findall(old)) if uses is None else set(uses)
    names |= set(seen or ())
    if b"##" in old:
        names.add(b"##")
    why, found = requires.changes(requires.unsaid([requires.said(c) for c in requires.chunks(old)]), requires.chunks(new))
    if why:
        return why
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "base.h"), "wb") as f:
            f.write(new)
        found = {key: (name, "base.h", how, tail) for key, (name, how, tail) in found.items()}
        return requires.reach(found, [("dep", os.path.join(tmp, "base.h"))], requires.Seen([requires.Names.of(names)]))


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

    def test_a_declaration_added_of_a_name_the_build_had_seen(self):
        # Said of a type before its definition: its layout is another.
        self.differs(BASE.replace(b"struct base_point {", b"struct __attribute__((packed)) base_point;\nstruct base_point {", 1),
                     why="declares base_point")
        self.differs(BASE.replace(b"int base_add", b"struct base_point __attribute__((aligned(64)));\nint base_add"),
                     why="declares base_point")
        # An overload a call the build compiled would now take.
        self.differs(BASE.replace(b"int base_add", b"long base_add(long a, long b);\nint base_add"), why="declares base_add")
        self.differs(BASE.replace(b"int base_add", b"int (base_add)(int a);\nint base_add"), why="declares base_add")
        self.differs(BASE.replace(b"int base_add", b"extern int (*base_twice)(int);\nint base_add"), why="declares base_twice")
        self.differs(BASE.replace(b"int base_add", b"enum base_more { BASE_MORE, BASE_A2 = BASE_A, BASE_MAX };\nint base_add"),
                     why="declares BASE_MAX")
        self.differs(BASE.replace(b"int base_add", b"typedef long base_size, base_long;\nint base_add"), why="declares base_size")
        # A name of the port's own sources: theirs would now meet it.
        self.same(BASE.replace(b"int base_add", b"int base_sub(int a, int b);\nint base_add"))
        self.differs(BASE.replace(b"int base_add", b"int base_sub(int a, int b);\nint base_add"), seen=[b"base_sub"], why="declares base_sub")
        # What reads as a macro's use may declare any of the names it is given.
        self.differs(BASE.replace(b"int base_add", b"BASE_DECLARE(base_point);\nint base_add"), why="declares base_point")
        # Names it only uses: the type of a parameter or of what it
        # returns, a struct it points to, an attribute's words.
        self.same(BASE.replace(b"int base_add", b"base_size base_len(const struct base_point *p, base_size n);\nint base_add"))
        self.same(BASE.replace(b"int base_add", b"struct base_point *base_origin(void) __attribute__((const));\nint base_add"))
        self.same(BASE.replace(b"int base_add", b"typedef struct base_point base_pt;\nstruct base_line { struct base_point a, b; };\nint base_add"))
        self.same(BASE.replace(b"int base_add", b"static inline int base_sum(int a) { return base_add(a, BASE_MAX); }\nint base_add"))
        self.same(BASE.replace(b"int base_add", b"extern const base_size base_limit, base_step;\nint base_add"))
        self.same(BASE.replace(b"int base_add", b"_Static_assert(sizeof(struct base_point) == 8, \"point\");\nint base_add"))
        # A type named and nothing said of it.
        self.same(BASE.replace(b"int base_add", b"struct base_point;\nint base_add"))

    def test_the_names_a_declaration_declares(self):
        def names(text):
            return sorted(requires.declares(requires.chunks(text.encode())[0].text))
        self.assertEqual(names("ssize_t read(int fd, void *buf, size_t n);"), ["read"])
        self.assertEqual(names("void (*signal(int sig, void (*func)(int)))(int);"), ["signal"])
        self.assertEqual(names("struct s { int a; } v, *p;"), ["p", "s", "v"])
        self.assertEqual(names("typedef struct { int x; } new_t;"), ["new_t"])
        self.assertEqual(names("enum class Color : int { Red, Green = 2 };"), ["Color", "Green", "Red"])
        self.assertEqual(names("void ns::Class::method() { }"), ["method"])
        self.assertEqual(names("__attribute__((__noreturn__)) void quit(int);"), ["quit"])
        self.assertEqual(names("char *dup(const char *) ATTR_MALLOC;"), ["ATTR_MALLOC", "dup"])
        self.assertEqual(names("extern existing;"), ["existing"])
        self.assertEqual(names("enum kind which = FIRST, *other;"), ["other", "which"])
        self.assertEqual(names("enum : char { A, B } pair;"), ["A", "B", "pair"])
        # What a body holds is declared for the whole file, in C.
        self.assertEqual(names("struct a { struct b { int n; struct c { int m; } c; } b; struct later *l; };"),
                         ["a", "b", "c"])
        self.assertEqual(names("struct a { enum { RED, GREEN = 2 } c; union u { int i; } u; enum e kind; };"),
                         ["GREEN", "RED", "a", "u"])
        self.assertEqual(names("typedef struct { struct inner { int n; } i; } outer_t;"), ["inner", "outer_t"])

    def test_a_block_added_under_a_conditional(self):
        self.same(BASE.replace(b"int base_add", b"#ifdef BASE_EXTRAS\nint base_sub(int a, int b);\n#else\nextern int base_none;\n#endif\nint base_add"))

    def test_a_struct_that_changed(self):
        self.differs(BASE.replace(b"int y;", b"int y;\n    int z;"), why="it now declares base_point, a name the build had seen")
        self.differs(BASE.replace(b"int x;\n    int y;", b"int y;\n    int x;"), why="struct base_point")
        self.differs(BASE.replace(b"typedef unsigned long base_size", b"typedef unsigned int base_size"))
        self.differs(BASE.replace(b"BASE_A, BASE_B", b"BASE_A, BASE_C, BASE_B"))

    def test_what_a_header_makes_in_every_object(self):
        # Named by the build or not: a definition is in what was built.
        for text, makes in (
                ("int f(int a);", False), ("extern int x;", False), ("typedef struct s s_t;", False),
                ("struct s;", False), ("struct s { int a; };", False), ("enum e { A = 1, B };", False),
                ("struct s { int a; } __attribute__((packed));", False), ("struct s : base { int a; };", False),
                ("struct __attribute__((packed)) s { char c; };", False), ("enum e : int;", False),
                ("union u { int a; long b; };", False), ("struct s { \n#if X\n int a; \n#endif\n };", False),
                ("static inline int f(void) { return 1; }", False), ("static int f(void) { return 1; }", False),
                ("inline int f(void) { return 1; }", False), ("int f(void) { return 1; }", True),
                ("void *malloc(size_t n) __attribute__((malloc));", False), ("int f(int) NOTHROW;", False),
                ("__attribute__((noreturn)) void die(void);", False), ("_Noreturn void die(void);", False),
                ("EXPORT int f(int);", False), ("struct s f(void);", False), ("unsigned long long f(void);", False),
                ("extern \"C\" int f(void);", False), ("extern const struct ops *const default_ops;", False),
                ("_Static_assert(sizeof(int) == 4, \"x\");", False),
                ("int x;", True), ("static const int k = 5;", True), ("constexpr int k = 4;", True),
                ("struct s { int a; } v;", True), ("struct s *p;", True), ("int (*fp)(int);", True),
                ("const char *const names[] = { \"a\" };", True), ("static Init init;", True),
                ("DECLARE_THING(foo);", False), ("int (f)(int a);", False), ("int (*f(void))(int);", True),
                # Kept or run whatever names it, and the one definition of an inline.
                ("__attribute__((constructor)) static void init(void) { }", True),
                ("__attribute__((__used__)) static int f(void) { return 1; }", True),
                ("int f(void) __attribute__((alias(\"g\")));", True),
                ("extern inline int f(void) { return 1; }", True),
                ("static int used(int constructor) { return constructor; }", False)):
            cut = [c for c in requires.chunks(text.encode()) if c.kind == "p"]
            self.assertEqual((text, len(cut)), (text, 1))
            self.assertEqual((text, requires.makes(cut[0].text)), (text, makes))
        # An object every compile that reads the header constructs: of a
        # class the build does not name, which changed.
        old = b"struct base_init { int a; };\nstatic struct base_init base_at_start;\nint base_use(void);\n"
        new = old.replace(b"int a;", b"long a;")
        self.assertIn("`static struct base_init base_at_start ;` in ", verdict(old, new, uses=[b"base_use"]))
        # One that came, and one that changed.
        self.assertIn("a definition every compile that reads it makes its own came or changed",
                      verdict(old, old + b"int base_count;\n", uses=[b"base_use"]))
        self.assertIn("a definition it made its own, is gone or changed",
                      verdict(old, old.replace(b"static struct base_init", b"struct base_init"), uses=[b"base_use"]))
        # One that went, to the port's own source: the objects that read
        # the header still define it, and are linked with that port.
        moved = b"int base_version = 1;\nint base_read(void);\n"
        self.assertIn("a definition it made its own, is gone or changed",
                      verdict(moved, b"int base_read(void);\n", uses=[b"base_read"]))
        self.assertIn("a definition it made its own, is gone or changed",
                      verdict(moved, moved.replace(b"int base_version = 1;", b"extern int base_version;"), uses=[b"base_read"]))
        # (What is only declared may come.)
        self.assertIsNone(verdict(old, old + b"extern int base_count;\nstatic inline int base_one(void) { return 1; }\n",
                                  uses=[b"base_use"]))

    def test_a_declaration_the_build_does_not_use(self):
        # Two structs in one header: a build that names one of them is
        # not one that the other's layout reaches.
        wider = BASE.replace(b"int y;", b"int y;\n    int z;")
        self.assertIsNone(verdict(BASE, wider, uses=[b"base_add", b"base_kind", b"BASE_A"]))
        self.assertIn("declares base_point", verdict(BASE, wider, uses=[b"base_point"]))
        # A function whose declaration names it, and the build calls.
        self.assertIn("base_free (", verdict(BASE, wider, uses=[b"base_free"]))
        # A type the others are made of, and a macro that expands to it.
        old = (b"typedef int base_int;\nstruct base_pair { base_int a, b; };\n#define BASE_PAIR struct base_pair\n"
               b"struct base_alone { int a; };\nint base_use(void);\n")
        new = old.replace(b"typedef int", b"typedef long")
        self.assertIsNone(verdict(old, new, uses=[b"base_alone", b"base_use"]))
        self.assertIn("base_pair (", verdict(old, new, uses=[b"base_pair"]))
        self.assertIn("BASE_PAIR (", verdict(old, new, uses=[b"BASE_PAIR"]))
        # One taken away, or one of another name in its place: a build
        # that did not name it is the build it was.
        gone = old.replace(b"int base_use(void);\n", b"")
        self.assertIsNone(verdict(old, gone, uses=[b"base_alone"]))
        self.assertIn("no longer declares a name the build had seen", verdict(old, gone, uses=[b"base_use"]))
        self.assertIn("no longer declares a name the build had seen", verdict(
            old, old.replace(b"base_use", b"base_used"), uses=[b"base_use"]))
        # A #define that changed, and a conditional that tests it.
        self.assertIsNone(verdict(BASE, BASE.replace(b"BASE_MAX 16", b"BASE_MAX 32"), uses=[b"base_add"]))
        self.assertIn("defines BASE_MAX", verdict(BASE, BASE.replace(b"BASE_MAX 16", b"BASE_MAX 32"), uses=[b"BASE_MAX"]))
        tested = b"#define BASE_WIDE 0\n#if BASE_WIDE\ntypedef long base_t;\n#else\ntypedef int base_t;\n#endif\n"
        self.assertIn("`#if BASE_WIDE` in", verdict(tested, tested.replace(b"WIDE 0", b"WIDE 1"), uses=[]))
        # Where a ## pastes names, one that is gone may have been made of them.
        pasting = b"#define BASE_FN(x) base_##x\nint base_one(void);\nint base_two(void);\n"
        self.assertIn("##", verdict(pasting, pasting.replace(b"int base_two(void);\n", b""), uses=[b"BASE_FN", b"one"]))
        self.assertIn("## of what the build read could make base_one", verdict(
            pasting, pasting.replace(b"int base_one(void)", b"long base_one(void)"), uses=[b"BASE_FN", b"one"]))
        # An operator outside a class is taken by an expression that names nothing.
        cxx = b"struct base_n { int v; };\nbool operator==(const base_n &, const base_n &);\n"
        self.assertIn("gone or changed", verdict(cxx, cxx.replace(b"bool operator", b"int operator"), uses=[]))
        self.assertIn("acts on what follows", verdict(cxx, cxx + b"bool operator<(const base_n &, const base_n &);\n", uses=[]))

    def test_a_tag_declared_inside_another(self):
        # A struct declared in another's body is used by its own name: a
        # build that names it alone is one its layout reaches.
        old = (b"struct base_packet { struct base_header { int len; } h; enum { BASE_RED, BASE_GREEN } c; };\n"
               b"void base_fill(struct base_header *h);\n")
        wider = old.replace(b"int len;", b"long len;")
        self.assertIn("base_header, a name the build had seen", verdict(old, wider, uses=[b"base_header", b"base_fill"]))
        self.assertIn("BASE_GREEN, a name the build had seen",
                      verdict(old, old.replace(b"BASE_RED,", b"BASE_BLUE, BASE_RED,"), uses=[b"BASE_GREEN"]))
        self.assertIsNone(verdict(old, wider, uses=[b"base_other"]))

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

    def test_a_conditional_added_around_what_was_there(self):
        # The guard closed early and opened again: what was read is now
        # what the compiler skips, under an #ifndef that says the same.
        old = b"#ifndef G_H\n#define G_H\nstruct s { int a; };\nint f(struct s *);\n#endif\n"
        new = (b"#ifndef G_H\n#define G_H\nstruct s { long a; int b; };\n#endif\n"
               b"#ifndef G_H\nstruct s { int a; };\nint f(struct s *);\n#endif\n")
        self.assertIn("it now declares", verdict(old, new))
        # An #else, an #endif or an #if that was not there, around a declaration that was.
        self.differs(BASE.replace(b"int base_add", b"#else\nint base_add"))
        self.differs(BASE.replace(b"int base_add", b"#endif\n#ifndef BASE_H\nint base_add"))
        self.differs(BASE.replace(b"int base_add", b"#endif\nint base_add"), why="do not pair")
        self.differs(BASE.replace(b"int base_add", b"#ifdef BASE_EXTRAS\nint base_add"), why="do not pair")
        # A block under the condition of one that was there, before it or
        # after it, is only a block added.
        block = b"#ifdef __cplusplus\nextern int base_cxx;\n#endif\n"
        self.same(BASE.replace(b"#ifdef __cplusplus\nextern \"C\"", block + b"#ifdef __cplusplus\nextern \"C\"", 1))
        self.same(BASE.replace(b"#define BASE_SWAP", block + b"#define BASE_SWAP"))
        self.same(BASE.replace(b"#ifdef __cplusplus\nextern \"C\"", block + b"#ifdef __cplusplus\nextern \"C\"", 1)
                  .replace(b"#define BASE_SWAP", block + b"#define BASE_SWAP"))

    def test_a_macro_of_a_pasted_name(self):
        # No header spells __NEED_wide: one makes it of two names.
        old = b"#define NEED(x) defined(__NEED_##x)\n#if NEED(wide)\ntypedef long T;\n#else\ntypedef int T;\n#endif\n"
        self.assertIn("##", verdict(old, b"#define __NEED_wide 1\n" + old))
        self.assertIsNone(verdict(old, b"#define OTHER 1\n" + old))
        cat = b"#define CAT(a, b, c) a##b##c\n#if CAT(HAVE_, INT, 8)\nint x;\n#endif\n"
        self.assertIn("HAVE_INT8", verdict(cat, b"#define HAVE_INT8 1\n" + cat))
        # Where nothing pastes, the name is no name the build had seen.
        plain = b"#define HAVE_ 1\nint INT;\n"
        self.assertIsNone(verdict(plain, b"#define HAVE_INT 1\n" + plain))

    def test_additions_that_act_on_what_follows(self):
        for line in (b"#include <stdint.h>", b"#undef BASE_MAX", b"#pragma pack(1)", b"#error no", b"#include_next <base.h>"):
            self.differs(BASE.replace(b"typedef", line + b"\ntypedef"), why="acts on what follows")
        self.differs(BASE.replace(b"enum base_kind", b"namespace base {\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"extern \"C\" {\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"}\nenum base_kind"))
        self.differs(BASE.replace(b"enum base_kind", b"template <class T> struct base_t { T v; };\nenum base_kind"))
        # A declaration that is more than itself to the ones after it.
        self.differs(BASE.replace(b"struct base_point", b"_Pragma(\"pack(push, 1)\") extern int base_added;\nstruct base_point", 1),
                     why="acts on what follows")
        self.differs(BASE.replace(b"enum base_kind", b"using namespace other;\nenum base_kind"), why="acts on what follows")
        self.differs(BASE.replace(b"int base_add", b"int base_new(int) __asm__(\"base_new64\");\nint base_add"),
                     why="acts on what follows")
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
            # The checkout by another name than the compilers have for it.
            tmp = os.path.realpath(tempfile.mkdtemp(prefix="myos-requires-test."))
            self.addCleanup(shutil.rmtree, tmp)
            os.makedirs(os.path.join(tmp, "real/target/p"))
            os.symlink("real", os.path.join(tmp, "link"))
            requires.ROOT = os.path.join(tmp, "link")
            self.assertEqual(requires.logged(os.path.join(tmp, "real/target/p/p.h")), ["target/p/p.h"])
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
class Tree(unittest.TestCase):
    """A small checkout: a dependency under target/dep, the port's own
    outputs under target/own, its build's log under build/."""

    def setUp(self):
        self.root = os.path.realpath(tempfile.mkdtemp(prefix="myos-requires-test."))
        self.addCleanup(shutil.rmtree, self.root)
        self.old_root, requires.ROOT = requires.ROOT, self.root
        self.addCleanup(setattr, requires, "ROOT", self.old_root)
        self.dep_line = "1"
        self.put("target/quiet/share/quiet.txt", "quiet\n")

    def put(self, path, text):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if os.path.lexists(full):
            os.remove(full)
        with open(full, "w") as f:
            f.write(text)

    def get(self, path):
        with open(os.path.join(self.root, path), "rb") as f:
            return f.read()

    def compile(self, path, source, target=None):
        full = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        c = os.path.join(self.root, "t.c")
        with open(c, "w") as f:
            f.write(source)
        cc = ["clang", "--target=" + target] if target else ["cc"]
        subprocess.run(cc + ["-ffreestanding", "-fno-stack-protector", "-fPIC", "-c", c, "-o", full], check=True)

    def archive(self, path, source, target=None):
        full = os.path.join(self.root, path)
        self.compile("t.o", source, target)
        if os.path.exists(full):
            os.remove(full)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        subprocess.run(["ar", "rcs", full, os.path.join(self.root, "t.o")], check=True, stderr=subprocess.DEVNULL)

    def compiled(self, path="work/own.c", text="#include <dep.h>\nint own_v(void) { struct dep_s s = { 0 }; return dep_f(&s); }\n", flags=()):
        """A compile of the build: its source, and its line in the log
        of the compilers' runs, as clang's driver writes it."""
        self.put(path, text)
        cwd = os.path.join(self.root, "work")
        args = ["/usr/bin/clang", "-cc1", "-triple", "x86_64-unknown-none", "-fdebug-compilation-dir=" + cwd]
        for flag in flags:
            args += ["-D", flag]
        args += ["-o", "own.o", "-x", "c", os.path.relpath(os.path.join(self.root, path), cwd)]
        os.makedirs(os.path.join(self.root, "build"), exist_ok=True)
        with open(os.path.join(self.root, "build/options"), "a") as f:
            f.write("[Logging clang options]\n " + " ".join('"%s"' % a for a in args) + "\n")

    SPEC = ("image IMAGE\nline outputs-compile:dep:%s\nline outputs:quiet:%s\n"
            "root dep target/dep\nroot dep target/dep-host\nroot quiet target/quiet\n"
            "own target/own\nother other target/other\n")

    def spec(self, dep=None, quiet="1", image="IMAGE"):
        return (self.SPEC % (dep or self.dep_line, quiet)).replace("IMAGE", image)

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

    def record(self, spec=None, before=None):
        args = {"--out": os.path.join(self.root, "record"), "--piece": "own", "--own": "OWN", "--key": "KEY",
                "--build": os.path.join(self.root, "build"), "--store": os.path.join(self.root, "store")}
        if before:
            args["--before"] = os.path.join(self.root, before)
        return self.run_tool(requires.record, args, spec or self.spec())

    def check(self, dep="2", own="OWN", piece="own", spec=None, stamp=None, key=None, **more):
        args = {"--record": os.path.join(self.root, "record"), "--piece": piece, "--own": own,
                "--store": os.path.join(self.root, "store")}
        if stamp is not None:
            args["--stamp"] = stamp
        if key is not None:
            args["--key"] = key
        return self.run_tool(requires.check, args, spec or self.spec(dep, **more))

    def body(self):
        return self.get("record").decode()


class Records(Tree):
    """A record made of a small tree, checked after the tree changed."""

    def setUp(self):
        super().setUp()
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.put("target/dep/include/dep/kinds.h", "enum dep_kind { DEP_A };\n")
        self.put("target/dep/include/dep/unread.h", "struct dep_unread { int a; };\n")
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=%s/target/dep\nCflags: -I${prefix}/include\n" % self.root)
        self.put("target/dep/bin/dep-tool", "#!/bin/sh\necho 1\n")
        self.put("target/dep-host/bin/gen", "#!/bin/sh\necho 1\n")
        self.put("target/other/include/other.h", "extern int other;\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 0; }\nint dep_g(void) { return 1; }\nint dep_h(void) { return 2; }\n")
        self.archive("target/own/lib/libown.a", "int dep_f(void *s);\nint own_f(void) { return dep_f(0); }\n")
        self.put("target/own/include/own.h", "int own_f(void);\n#ifdef OWN_WIDE\nlong own_w;\n#endif\n")
        self.put("build/headers", "\n".join(os.path.join(self.root, p) for p in (
            "target/dep/include/dep.h", "target/dep/include/dep/kinds.h", "target/own/include/own.h")) + "\n/usr/include/stdio.h\n")
        self.compiled()
        self.assertEqual(self.record()[0], 0)

    def test_nothing_changed(self):
        self.assertEqual(self.check(dep="1"), (0, "reuse: nothing it was built from changed"))
        status, why = self.check()
        self.assertEqual(status, 0)
        self.assertIn("reuse: dep changed, and still supplies", why)

    def test_what_the_record_holds(self):
        body = self.body()
        self.assertNotIn(self.root, body)
        self.assertIn("\nh dep target/dep/include/dep.h ", body)
        self.assertIn("\ns dep target/dep/lib/libdep.a dep_f\n", body)
        self.assertIn("\nf dep target/dep/lib/pkgconfig/dep.pc ", body)
        # Neither a header that was not read, a build host's tool, nor
        # anything of a link: it has no program. Its own files only as
        # what its build made, to be there.
        for text in ("unread.h", "dep-host/bin/gen", "\nr ", "\no ", "\nstore ", "\nimage "):
            self.assertNotIn(text, body)
        self.assertEqual([line for line in body.split("\n") if "target/own/" in line],
                         ["m target/own/include/own.h", "m target/own/lib/libown.a"])

    def test_compatible_changes(self):
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_new(void);\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.put("target/dep/include/dep/unread.h", "struct dep_unread { long a; };\n")
        self.put("target/dep/include/dep/new.h", "struct dep_new { long a; };\n")
        self.put("target/dep-host/bin/gen", "#!/bin/sh\necho 2\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 5; }\nint dep_new(void) { return 3; }\n")
        self.assertEqual(self.check()[0], 0)
        # The CI image: the tools of the build, not what it made.
        self.assertEqual(self.check(image="ANOTHER"), (0, "reuse: nothing it was built from changed"))

    def test_a_checkout_elsewhere(self):
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/__w/myos/myos/target/dep\nCflags: -I${prefix}/include\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/__w/myos/myos/target/dep\nCflags: -I${prefix}/include -DDEP_WIDE\n")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib/pkgconfig/dep.pc changed"))

    def test_a_header_it_read_changed(self):
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { long a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertEqual(why, "recompile: dep: target/dep/include/dep.h: it now declares dep_s, a name the build had seen: "
                         "struct dep_s { long a ; } ;")
        # Whatever the port's key line says.
        self.assertEqual(self.check(dep="1")[0], 1)

    def test_a_macro_its_own_headers_test(self):
        self.put("target/dep/include/dep/kinds.h", "enum dep_kind { DEP_A };\n#define OWN_WIDE 1\n")
        status, why = self.check()
        self.assertEqual((status, "OWN_WIDE" in why), (1, True))

    def test_a_macro_only_a_source_tests(self):
        # No header spells DEP_BYTES: the source has its own number
        # where the dependency gives none.
        self.compiled("work/buf.c", "#include <dep.h>\n#ifndef DEP_BYTES\n#define DEP_BYTES 8\n#endif\nchar buf[DEP_BYTES];\n")
        self.assertEqual(self.record()[0], 0)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\n#define DEP_OTHER 64\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\n#define DEP_BYTES 64\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.assertEqual(self.check(), (
            1, "recompile: dep: target/dep/include/dep.h: it now defines DEP_BYTES, a name the build had seen"))

    def test_a_macro_a_flag_or_a_private_header_names(self):
        # A header of the port's own beside its sources, logged as the
        # compiler found it from where it ran, and a -D of the compile.
        self.put("work/private.h", "#ifdef DEP_PRIVATE\nlong own_p;\n#endif\n")
        with open(os.path.join(self.root, "build/headers"), "a") as f:
            f.write("./private.h\n")
        self.compiled("work/flag.c", "int own_flag;\n", flags=["DEP_WIDE=1"])
        self.assertEqual(self.record()[0], 0)
        self.assertNotIn("\ni *\n", self.body())
        for name in ("DEP_PRIVATE", "DEP_WIDE"):
            self.put("target/dep/include/dep/kinds.h", "enum dep_kind { DEP_A };\n#define %s 1\n" % name)
            self.assertEqual(self.check(), (
                1, "recompile: dep: target/dep/include/dep/kinds.h: it now defines %s, a name the build had seen" % name))

    def test_a_header_a_source_asks_for(self):
        self.compiled("work/ask.c", "#if __has_include(<dep/later.h>)\n#include <dep/later.h>\n#endif\nint own_ask;\n")
        self.assertEqual(self.record()[0], 0)
        self.put("target/dep/include/dep/other.h", "int dep_other;\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/include/dep/later.h", "int dep_later;\n")
        self.assertEqual(self.check(), (
            1, "recompile: dep: target/dep/include/dep/later.h is new, and a header the build read asks whether it is there"))

    def test_a_source_that_is_gone_when_the_build_ends(self):
        # A configure script's probe: what it tested is not known, so a
        # header of theirs may gain nothing; a fix in their code is still
        # only that.
        self.compiled("work/conftest.c", "int main(void) { return 0; }\n")
        os.remove(os.path.join(self.root, "work/conftest.c"))
        status, told = self.record()
        self.assertEqual(status, 0)
        self.assertIn("what its compiles saw is not all known (work/conftest.c is not there to be read)", told)
        self.assertIn("\ni *\n", self.body())
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 5; }\nint dep_g(void) { return 1; }\n")
        self.put("target/dep/include/dep.h", "// A comment.\n#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\n#define DEP_NEVER_SEEN 1\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("it now defines DEP_NEVER_SEEN, a name the build had seen (a file its compiles read was not there", why)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        self.put("target/dep/include/dep/later.h", "int dep_later;\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("target/dep/include/dep/later.h is new, and a file its compiles read was not there", why)
        # The same for compiles the list does not name whole, or at all.
        os.remove(os.path.join(self.root, "target/dep/include/dep/later.h"))
        for text in (None, ' "/usr/bin/clang" "-cc1" "-fdebug-compilation-dir=/x" "-x" "c" "cut sho\n'):
            self.put("build/options", text or "")
            if not text:
                os.remove(os.path.join(self.root, "build/options"))
            self.assertEqual(self.record()[0], 0)
            self.assertIn("\ni *\n", self.body(), text)

    def test_a_declaration_of_a_name_its_sources_use(self):
        self.compiled("work/uses.c", "#include <dep.h>\nstatic int dep_helper(void) { return 1; }\nint own_u(void) { return dep_helper(); }\n")
        self.assertEqual(self.record()[0], 0)
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\nint dep_helper(int);\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("it now declares dep_helper, a name the build had seen", why)

    @unittest.skipUnless(shutil.which("clang"), "no clang here")
    def test_a_symbol_gone_for_one_machine(self):
        # A port's archives are of every arch, each over its own libc's:
        # a function that goes from one of them is gone for that arch.
        os.remove(os.path.join(self.root, "target/own/lib/libown.a"))
        for arch in ("aarch64", "x86_64"):
            self.archive("target/dep/lib-%s/libdep.a" % arch, "int dep_f(void *s) { return 0; }\n", arch + "-unknown-none")
            self.archive("target/own/lib-%s/libown.a" % arch, "int dep_f(void *s);\nint own_f(void) { return dep_f(0); }\n",
                         arch + "-unknown-none")
        self.assertEqual(self.record()[0], 0)
        body = self.body()
        self.assertIn("\ns dep target/dep/lib-aarch64/libdep.a dep_f\n", body)
        self.assertIn("\ns dep target/dep/lib-x86_64/libdep.a dep_f\n", body)
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib-x86_64/libdep.a", "int dep_other(void) { return 0; }\n", "x86_64-unknown-none")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib-x86_64/libdep.a no longer defines dep_f"))

    @unittest.skipUnless(shutil.which("clang"), "no clang here")
    def test_a_symbol_gone_from_one_of_two_that_define_it(self):
        # Built against two libcs, with an archive for each of the same
        # machine: one that still defines a function does not stand in
        # for the other that lost it.
        os.remove(os.path.join(self.root, "target/own/lib/libown.a"))
        for libc in ("newlib", "mlibc"):
            self.archive("target/dep/lib-%s/libdep.a" % libc, "int dep_f(void *s) { return 0; }\n", "x86_64-unknown-none")
            self.archive("target/own/lib-%s/libown.a" % libc, "int dep_f(void *s);\nint own_f(void) { return dep_f(0); }\n",
                         "x86_64-unknown-none")
        self.assertEqual(self.record()[0], 0)
        body = self.body()
        self.assertIn("\ns dep target/dep/lib-newlib/libdep.a dep_f\n", body)
        self.assertIn("\ns dep target/dep/lib-mlibc/libdep.a dep_f\n", body)
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib-mlibc/libdep.a", "int dep_other(void) { return 0; }\n", "x86_64-unknown-none")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib-mlibc/libdep.a no longer defines dep_f"))
        # Nor does its own archive for one libc, which defines what that
        # libc lacks, for what the other archive leaves to the other libc.
        self.archive("target/dep/lib-mlibc/libdep.a", "int dep_f(void *s) { return 0; }\nint dep_g(void) { return 0; }\n",
                     "x86_64-unknown-none")
        self.archive("target/own/lib-newlib/libown.a", "int dep_g(void) { return 1; }\nint own_f(void) { return dep_g(); }\n",
                     "x86_64-unknown-none")
        self.archive("target/own/lib-mlibc/libown.a", "int dep_g(void);\nint own_f(void) { return dep_g(); }\n",
                     "x86_64-unknown-none")
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\ns dep target/dep/lib-mlibc/libdep.a dep_g\n", self.body())
        self.archive("target/dep/lib-mlibc/libdep.a", "int dep_f(void *s) { return 0; }\n", "x86_64-unknown-none")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib-mlibc/libdep.a no longer defines dep_g"))

    def test_a_header_gone(self):
        os.remove(os.path.join(self.root, "target/dep/include/dep/kinds.h"))
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/include/dep/kinds.h is gone"))

    def test_a_new_header_named_as_one_it_read(self):
        self.put("target/dep/include/first/kinds.h", "enum dep_kind { DEP_A };\n")
        self.assertEqual(self.check(), (
            1, "recompile: dep: target/dep/include/first/kinds.h is new, and named as a header the build read"))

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
            1, "recompile: dep: target/dep/include/dep/wide.h is new, and a header the build read asks whether it is there"))

    def test_a_symbol_gone(self):
        self.archive("target/dep/lib/libdep.a", "int dep_g(void) { return 1; }\n")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib/libdep.a no longer defines dep_f"))

    def test_an_archive_that_holds_a_dependency_s_objects(self):
        # Two archives made one: the dependency's objects as they were.
        self.compile("t1.o", "int own_g(void) { return 3; }\n")
        whole = os.path.join(self.root, "target/own/lib/libwhole.a")
        subprocess.run(["ar", "-M"], check=True, text=True, input="CREATE %s\nADDLIB %s\nADDMOD %s\nSAVE\nEND\n" % (
            whole, os.path.join(self.root, "target/dep/lib/libdep.a"), os.path.join(self.root, "t1.o")))
        self.assertEqual(self.record()[0], 0)
        self.assertRegex(self.body(), r"\ne dep target/dep/lib/libdep.a [0-9a-f]{64} target/own/lib/libwhole.a\n")
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 5; }\nint dep_g(void) { return 1; }\n")
        self.assertEqual(self.check(dep="3"), (
            1, "recompile: dep: target/dep/lib/libdep.a changed, and target/own/lib/libwhole.a holds its objects"))

    def test_a_build_nothing_watched(self):
        """The record is of the build its key names: what the stamp holds."""
        self.assertIn("key KEY", self.body().split("\n"))
        self.assertEqual(self.check(dep="1", stamp="ANOTHER", key="NOW"), (
            1, "recompile: what is here was built again with nothing watching: its record is of the build before"))
        self.assertIn("key KEY", self.body().split("\n"))
        # What serves is stamped with the key of now, and the record is of it.
        self.assertEqual(self.check(dep="1", stamp="KEY", key="NOW"), (0, "reuse: nothing it was built from changed"))
        self.assertIn("key NOW", self.body().split("\n"))
        self.assertEqual(self.check(dep="1", stamp="KEY", key="LATER")[0], 1)
        self.assertEqual(self.check(dep="1", stamp="NOW", key="LATER"), (0, "reuse: nothing it was built from changed"))

    def test_its_own_sources(self):
        self.assertEqual(self.check(dep="1", own="OTHER"), (1, "recompile: its own sources changed"))
        self.assertEqual(self.check(dep="1", piece="own:x86_64")[0], 1)

    def test_other_ports_in_the_key(self):
        status, why = self.check(spec="line outputs-compile:dep:1\nroot dep target/dep\n")
        self.assertEqual((status, why), (1, "recompile: the ports its key names changed"))
        status, why = self.check(spec=self.spec("1") + "line dep-hash-unknown:quiet\n")
        self.assertEqual((status, why), (1, "recompile: the outputs of a port it builds against are not known"))

    def test_no_record_or_one_not_understood(self):
        body = self.body()
        self.put("record", body + "later something\n")
        self.assertEqual(self.check()[0], 1)
        self.put("record", body.replace(requires.VERSION, "myos-requires 1"))
        self.assertEqual(self.check(), (1, "recompile: no record of what its build required"))
        # One cut short.
        self.put("record", "".join(line for line in body.splitlines(True) if not line.startswith("names ")))
        self.assertEqual(self.check(dep="1"), (1, "recompile: its record is not whole"))
        os.remove(os.path.join(self.root, "record"))
        self.assertEqual(self.check(dep="1"), (1, "recompile: no record of what its build required"))

    def test_the_record_follows_the_dependencies(self):
        self.assertEqual(self.check()[0], 0)
        self.assertEqual(self.check(), (0, "reuse: nothing it was built from changed"))
        # And still a record: the next change is checked against what was read.
        self.put("target/dep/include/dep.h", "struct dep_s { long a; };\n")
        self.assertEqual(self.check(dep="3")[0], 1)

    def test_a_header_of_a_port_the_key_does_not_name(self):
        # Read all the same (a port under one the key names): required
        # as the others are, by what it declared.
        self.put("build/headers", os.path.join(self.root, "target/other/include/other.h") + "\n" + os.path.join(self.root, "target/dep/include/dep.h") + "\n")
        self.compiled("work/other.c", "#include <other.h>\nint own_o(void) { return other; }\n")
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nh other target/other/include/other.h ", self.body())
        self.assertEqual(self.check()[0], 0)
        self.put("target/other/include/other.h", "extern int other;\nextern int another;\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/other/include/other.h", "extern long other;\nextern int another;\n")
        status, why = self.check()
        self.assertEqual((status, why.split(": it now declares")[0]), (1, "recompile: other: target/other/include/other.h"))

    def test_a_dependency_none_of_whose_outputs_is_here(self):
        # Nothing could be required of it: no record is written of a
        # build over it, and none speaks for one.
        shutil.rmtree(os.path.join(self.root, "target/quiet"))
        self.assertEqual(self.check(dep="1"), (1, "recompile: quiet: none of its outputs is here"))
        status, why = self.record()
        self.assertEqual(status, 2)
        self.assertIn("quiet: none of its outputs is here", why)

    def test_a_build_in_a_tree_it_kept(self):
        # The second build compiled one file again, and its log is of
        # that compile: what the first read is still required.
        before = os.path.join(self.root, "before")
        self.assertEqual(requires.carry(os.path.join(self.root, "record"), before), 0)
        self.put("build/headers", os.path.join(self.root, "target/dep/include/dep/kinds.h") + "\n")
        self.assertEqual(self.record()[0], 0)
        self.assertNotIn("\nh dep target/dep/include/dep.h ", self.body())
        self.assertEqual(self.record(before="before")[0], 0)
        self.assertIn("\nh dep target/dep/include/dep.h ", self.body())
        self.assertIn("\nh dep target/dep/include/dep/kinds.h ", self.body())
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { long a; };\n")
        self.assertEqual(self.check()[0], 1)
        # A build before of which nothing says what it read (no log, or a
        # record that cannot be read): every header, as it was.
        self.put("target/dep/include/dep.h", "#include <dep/kinds.h>\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\nint dep_g(void);\n")
        for first in ("unlogged", "unreadable"):
            os.remove(before)
            if first == "unlogged":
                os.remove(os.path.join(self.root, "build/headers"))
                self.assertEqual(self.record()[0], 0)
            else:
                self.put("record", "myos-requires 1\n")
            self.assertEqual(requires.carry(os.path.join(self.root, "record"), before), 0)
            self.put("build/headers", os.path.join(self.root, "target/dep/include/dep/kinds.h") + "\n")
            self.assertEqual(self.record(before="before")[0], 0)
            self.assertIn("\nH dep ", self.body())
            self.put("target/dep/include/dep/unread.h", "struct dep_unread { long a; };\n")
            self.assertEqual(self.check()[0], 1, first)
            self.put("target/dep/include/dep/unread.h", "struct dep_unread { int a; };\n")

    def test_the_log_of_a_build_that_did_not_end(self):
        # What it compiled is in the tree the next build goes on from.
        before = os.path.join(self.root, "before")
        self.assertEqual(requires.carry_log(os.path.join(self.root, "build/headers"), before), 0)
        self.put("build/headers", os.path.join(self.root, "target/dep/include/dep/kinds.h") + "\n")
        self.assertEqual(self.record(before="before")[0], 0)
        self.assertIn("\nh dep target/dep/include/dep.h ", self.body())
        self.assertNotIn("\nH dep ", self.body())

    def test_the_other_files_it_opened(self):
        # What the watch of the files saw opened is required as it is;
        # the others have to be there, whatever they hold.
        self.put("target/dep/share/dep/data.txt", "one\n")
        self.put("build/opens", "target/dep/share/dep/data.txt\n")
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nf dep target/dep/share/dep/data.txt ", self.body())
        self.assertIn("\ng dep target/dep/lib/pkgconfig/dep.pc\n", self.body())
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/x/target/dep\nVersion: 2\nCflags: -I${prefix}/include -DDEP_WIDE\n")
        self.assertEqual(self.check()[0], 0)
        os.remove(os.path.join(self.root, "target/dep/lib/pkgconfig/dep.pc"))
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib/pkgconfig/dep.pc is gone"))
        self.put("target/dep/lib/pkgconfig/dep.pc", "prefix=/x/target/dep\n")
        self.put("target/dep/share/dep/data.txt", "two\n")
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/share/dep/data.txt changed"))
        # A build that goes on in its tree opens what changed: what the
        # one before it opened (a configuration) is still required.
        self.put("target/dep/share/dep/data.txt", "one\n")
        before = os.path.join(self.root, "before")
        self.assertEqual(requires.carry(os.path.join(self.root, "record"), before), 0)
        self.put("build/opens", "")
        self.assertEqual(self.record(before="before")[0], 0)
        self.assertIn("\nf dep target/dep/share/dep/data.txt ", self.body())
        self.assertIn("\ng dep target/dep/lib/pkgconfig/dep.pc\n", self.body())
        # A symbolic link is read without an open; and where nothing was
        # watched, every file is taken for read.
        os.symlink("data.txt", os.path.join(self.root, "target/dep/share/dep/link.txt"))
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nf dep target/dep/share/dep/link.txt ", self.body())
        os.remove(os.path.join(self.root, "build/opens"))
        self.assertEqual(self.record()[0], 0)
        self.assertNotIn("\ng ", self.body())

    @unittest.skipUnless(sys.platform == "linux", "no inotify here")
    def test_the_watch_of_the_other_files(self):
        self.put("target/dep/share/dep/data.txt", "one\n")
        os.link(os.path.join(self.root, "target/dep/share/dep/data.txt"), os.path.join(self.root, "work/by-another-name"))
        tool = os.path.join(os.path.dirname(os.path.abspath(__file__)), "requires.py")
        with subprocess.Popen([sys.executable, "-B", tool, "opens", os.path.join(self.root, "build"), str(os.getpid())],
                              stdin=subprocess.PIPE, env=dict(os.environ, MYOS_ROOT=self.root)) as watch:
            watch.stdin.write(self.spec().encode())
            watch.stdin.close()
            for _ in range(100):
                if os.path.exists(os.path.join(self.root, "build/opens.ready")) or watch.poll() is not None:
                    break
                time.sleep(0.1)
            self.assertIsNone(watch.poll())
            with open(os.path.join(self.root, "work/by-another-name"), "rb") as f:
                f.read()
            os.stat(os.path.join(self.root, "target/dep/lib/pkgconfig/dep.pc"))
            watch.terminate()
            self.assertEqual(watch.wait(30), 0)
        self.assertEqual(requires.opens(os.path.join(self.root, "build")), {"target/dep/share/dep/data.txt"})
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nf dep target/dep/share/dep/data.txt ", self.body())
        self.assertIn("\ng dep target/dep/lib/pkgconfig/dep.pc\n", self.body())

    def test_compiles_that_were_not_logged(self):
        # No header of the dependency seen read (a build without clang,
        # or one that reads none): every one of them as it is.
        os.remove(os.path.join(self.root, "build/headers"))
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nH dep ", self.body())
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 5; }\n")
        self.assertEqual(self.check()[0], 0)
        self.put("target/dep/include/dep/unread.h", "struct dep_unread { long a; };\n")
        self.assertEqual(self.check(), (
            1, "recompile: dep: its headers changed, and nothing says which of them the build read"))


@unittest.skipUnless(shutil.which("clang"), "no clang here")
class Compiler(Tree):
    """The compiles of a build through its watch (scripts/requires-cc.py):
    what each read is kept while it is there."""

    DEP = "#define DEP_MAX 4\nstruct dep_s { int a; };\nint dep_f(struct dep_s *s);\n"

    def setUp(self):
        super().setUp()
        self.put("target/dep/include/dep.h", self.DEP)
        self.put("target/own/lib/own.txt", "own\n")
        os.makedirs(os.path.join(self.root, "build"))
        self.put("build/start", "")
        self.work = os.path.join(self.root, "target/own-build")

    def cc(self, *args, stdin=None, cwd=None):
        tool = os.path.join(os.path.dirname(os.path.abspath(__file__)), "requires-cc.py")
        env = dict(os.environ, MYOS_ROOT=self.root, MYOS_LINK_LOG=os.path.join(self.root, "build"))
        os.makedirs(cwd or self.work, exist_ok=True)
        return subprocess.run(
            [sys.executable, "-S", tool, os.path.dirname(os.path.realpath(shutil.which("clang"))),
             os.path.join(self.root, "shims/clang"), "-ffreestanding",
             "-I", os.path.join(self.root, "target/dep/include")] + list(args),
            cwd=cwd or self.work, env=env, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def probe(self, text, name="conftest.c"):
        self.put("target/own-build/" + name, text)
        return self.cc("-c", name, "-o", name[:-2] + ".o")

    def gains(self, line):
        self.put("target/dep/include/dep.h", line + "\n" + self.DEP)
        return self.check()

    def test_a_probe_that_is_gone_when_the_build_ends(self):
        # A configure script's probes, one written over the other, and a
        # header of the build's own; then the tree is removed.
        self.put("target/own-build/own.h", "#ifdef DEP_PRIVATE\nlong own_p;\n#endif\n")
        self.assertEqual(self.probe('#include <dep.h>\n#include "own.h"\n#ifdef DEP_ONE\n#error one\n#endif\n').returncode, 0)
        self.assertEqual(self.probe("#include <dep.h>\n#ifndef DEP_TWO\n#error two\n#endif\n").returncode, 1)
        shutil.rmtree(self.work)
        status, told = self.record()
        self.assertEqual(status, 0, told)
        self.assertNotIn("not all known", told)
        self.assertNotIn("\ni *\n", self.body())
        self.assertIn("\nh dep target/dep/include/dep.h ", self.body())
        # What no probe tested may come; what one did may not.
        self.assertEqual(self.gains("#define DEP_NEW 1\nint dep_new(void);")[0], 0)
        for name in ("DEP_ONE", "DEP_TWO", "DEP_PRIVATE"):
            self.assertEqual(self.gains("#define %s 1" % name), (
                1, "recompile: dep: target/dep/include/dep.h: it now defines %s, a name the build had seen" % name))

    def test_a_source_from_standard_input(self):
        got = self.cc("-x", "c", "-c", "-", "-o", "in.o", stdin=b"#include <dep.h>\n#ifdef DEP_STDIN\n#endif\nint own_in;\n")
        self.assertEqual((got.returncode, got.stderr), (0, b""))
        self.assertTrue(os.path.getsize(os.path.join(self.work, "in.o")))
        self.assertEqual(self.record()[0], 0)
        self.assertNotIn("\ni *\n", self.body())
        self.assertEqual(self.gains("#define DEP_OTHER 1")[0], 0)
        self.assertEqual(self.gains("#define DEP_STDIN 1")[0], 1)

    def test_what_the_compiler_says_and_makes_is_its_own(self):
        self.put("target/own-build/a.c", "#include <dep.h>\nint own_a(void) { return DEP_MAX; }\n")
        plain = subprocess.run(["clang", "-ffreestanding", "-I", os.path.join(self.root, "target/dep/include"),
                                "-c", "a.c", "-o", "plain.o"], cwd=self.work, check=True)
        self.assertEqual(self.cc("-c", "a.c", "-o", "watched.o").returncode, 0)
        self.assertEqual(self.get("target/own-build/plain.o"), self.get("target/own-build/watched.o"))
        got = self.cc("-c", "none.c")
        self.assertEqual(got.returncode, 1)
        self.assertIn(b"none.c", got.stderr)
        self.assertIn(b"clang", self.cc("--version").stdout)
        self.assertEqual(plain.returncode, 0)
        self.assertFalse(os.path.exists(os.path.join(self.root, "build/not-kept-cc")))
        self.assertEqual([n for n in os.listdir(os.path.join(self.root, "build")) if n.startswith("cc.")], [])

    def test_a_header_written_again_in_place(self):
        self.put("target/own-build/gen.h", "#define OWN_GEN 1\n")
        self.assertEqual(self.probe('#include "gen.h"\nint own_g;\n', "g.c").returncode, 0)
        with open(os.path.join(self.work, "gen.h"), "r+") as f:
            f.write("#define OWN_GEN 2\n#define OWN_MORE 3\n")
        status, told = self.record()
        self.assertEqual(status, 0)
        self.assertIn("not all known (target/own-build/gen.h", told)
        self.assertIn("\ni *\n", self.body())

    def carried(self):
        """Whether the record of the build requires what the build before it did."""
        self.put("before", "H *\n")
        status, told = self.record(before="before")
        self.assertEqual(status, 0, told)
        return "\nH dep " in self.body(), "\ni *\n" in self.body(), "made every directory" in told

    def test_a_build_that_started_from_nothing(self):
        # A tree the script made anew: nothing an earlier build compiled
        # or configured is in it, whatever that build read.
        self.assertEqual(self.probe("#include <dep.h>\nint own_a;\n", "a.c").returncode, 0)
        self.assertEqual(self.carried(), (False, False, True))
        self.assertEqual(self.gains("int dep_new(void);")[0], 0)

    def test_a_build_in_a_tree_that_was_there(self):
        os.makedirs(self.work)
        time.sleep(0.05)
        self.put("build/start", "")
        self.assertEqual(self.probe("#include <dep.h>\nint own_a;\n", "a.c").returncode, 0)
        self.assertEqual(self.carried(), (True, True, False))
        self.assertEqual(self.gains("int dep_new(void);")[0], 1)

    def test_objects_made_anew_beside_what_was_there(self):
        # Its sources, and a configuration with them, in a directory
        # that was there; the objects in one made anew under it.
        self.put("target/own-build/a.c", "#include <dep.h>\nint own_a;\n")
        time.sleep(0.05)
        self.put("build/start", "")
        os.makedirs(os.path.join(self.work, "obj"))
        self.assertEqual(self.cc("-c", "a.c", "-o", "obj/a.o").returncode, 0)
        self.assertEqual(self.carried(), (True, True, False))

    def test_sources_elsewhere_and_a_tree_made_anew(self):
        self.put("target/own-src/a.c", "#include <dep.h>\nint own_a;\n")
        time.sleep(0.05)
        self.put("build/start", "")
        self.assertEqual(self.cc("-c", os.path.join(self.root, "target/own-src/a.c"), "-o", "a.o").returncode, 0)
        self.assertEqual(self.carried(), (False, False, True))
        # A compile the watch did not see: nothing says where it wrote.
        with open(os.path.join(self.root, "build/headers"), "a") as f:
            f.write(os.path.join(self.root, "target/dep/include/dep.h") + "\n")
        self.assertEqual(self.carried(), (True, True, False))

    def test_an_object_an_earlier_build_left(self):
        # In a directory no compile of this build wrote to, and put in
        # the archive by an archiver nothing watches.
        old = os.path.join(self.root, "target/own-kept")
        os.makedirs(old)
        subprocess.run(["clang", "-ffreestanding", "-I", os.path.join(self.root, "target/dep/include"), "-c", "-x", "c",
                        "-", "-o", "old.o"], cwd=old, check=True, input=b"#include <dep.h>\nint own_old = DEP_MAX;\n")
        time.sleep(0.05)
        self.put("build/start", "")
        self.assertEqual(self.probe("#include <dep.h>\nint own_a;\n", "a.c").returncode, 0)
        lib = os.path.join(self.root, "target/own/lib/libown.a")
        subprocess.run(["ar", "rcsD", lib, os.path.join(self.work, "a.o")], check=True, stderr=subprocess.DEVNULL)
        self.assertEqual(self.carried(), (False, False, True))
        subprocess.run(["ar", "rcsD", lib, os.path.join(old, "old.o")], check=True, stderr=subprocess.DEVNULL)
        self.assertEqual(self.carried(), (True, True, False))

    def test_a_program_whose_link_nothing_saw(self):
        self.put("target/own-build/main.c", "#include <dep.h>\nvoid _start(void) { for (;;) { } }\n")
        self.assertEqual(self.cc("-fno-stack-protector", "-c", "main.c", "-o", "main.o").returncode, 0)
        self.assertEqual(self.carried(), (False, False, True))
        os.makedirs(os.path.join(self.root, "target/own/bin"))
        subprocess.run([LLD, "-o", os.path.join(self.root, "target/own/bin/prog"), "--entry=_start",
                        os.path.join(self.work, "main.o")], check=True)
        self.assertEqual(self.carried(), (True, True, False))


LLD = shutil.which("ld.lld")
STRIP = shutil.which("llvm-strip") or shutil.which("strip")


@unittest.skipUnless(LLD and STRIP, "no ld.lld or strip here")
class Links(Tree):
    """A program linked while its build is watched, and linked again from
    the record when what it links changed."""

    MAIN = "int dep_f(void *s);\nvoid _start(void) { volatile int x = dep_f(0); for (;;) x++; }\n"

    def setUp(self):
        super().setUp()
        self.put("target/dep/include/dep.h", "int dep_f(void *s);\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 11; }\n")
        self.put("build/headers", os.path.join(self.root, "target/dep/include/dep.h") + "\n")
        self.compiled("src/main.c", self.MAIN)
        shim = os.path.join(self.root, "target/.myos-build/bin/ld.lld")
        self.put("target/.myos-build/bin/ld.lld", "#!/bin/sh\nexec %s -B %s link \"$0\" \"$@\"\n" % (
            sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "requires.py")))
        os.chmod(shim, 0o755)
        self.env = dict(os.environ, MYOS_ROOT=self.root, MYOS_LINK_LOG=os.path.join(self.root, "build"),
                        PATH=os.path.dirname(shim) + os.pathsep + os.environ["PATH"])

    def link(self, out="target/own/bin/prog", obj="work/main.o", strip="-s", watched=True, more=(), source=None,
             libdirs=("target/dep/lib",)):
        """As a build script does: from the checkout, by relative paths."""
        self.compile(obj, source or self.MAIN)
        os.makedirs(os.path.dirname(os.path.join(self.root, out)), exist_ok=True)
        cmd = ["ld.lld" if watched else LLD, "-o", out, "--entry=_start", "-z", "max-page-size=4096", obj]
        for d in libdirs:
            cmd += ["-L", d]
        cmd += ["-ldep"] + list(more)
        subprocess.run(cmd, cwd=self.root, env=self.env, check=True)
        if strip:
            subprocess.run([STRIP, strip, os.path.join(self.root, out)], check=True)

    def fresh(self, strip="-s"):
        """What a build from scratch makes now, elsewhere."""
        self.compile("elsewhere/main.o", self.MAIN)
        out = os.path.join(self.root, "elsewhere/prog")
        subprocess.run([LLD, "-o", out, "--entry=_start", "-z", "max-page-size=4096",
                        os.path.join(self.root, "elsewhere/main.o"), "-L", os.path.join(self.root, "target/dep/lib"),
                        "-ldep"], check=True)
        if strip:
            subprocess.run([STRIP, strip, out], check=True)
        return self.get("elsewhere/prog")

    def built(self):
        self.link()
        status, told = self.record()
        self.assertEqual((status, "1 of 1 programs can be linked again" in told), (0, True), told)
        # The build's own tree goes; the store stays.
        shutil.rmtree(os.path.join(self.root, "work"))
        shutil.rmtree(os.path.join(self.root, "build"))

    def test_the_link_is_kept(self):
        self.built()
        body = self.body()
        self.assertNotIn(self.root, body)
        self.assertIn("\nstore KEY\n", body)
        self.assertIn("\nr 1 ld.lld\n", body)
        self.assertIn("\na 1 @ROOT@/work/main.o\n", body)
        self.assertIn("\na 1 -L\na 1 @ROOT@/target/dep/lib\n", body)
        self.assertRegex(body, r"\nx 1 dep [0-9a-f]{64} target/dep/lib/libdep.a\n")
        self.assertRegex(body, r"\nx 1 own [0-9a-f]{64} @ROOT@/work/main.o\n")
        self.assertRegex(body, r"\nl 1 \S*strip -s target/own/bin/prog\n")
        self.assertNotIn("\na 1 -o", body)
        self.assertEqual(len(os.listdir(os.path.join(self.root, "store"))), 1)

    def test_linked_again_when_what_it_links_changed(self):
        self.built()
        before = self.get("target/own/bin/prog")
        self.assertEqual(before, self.fresh())
        # A header it did not need to change for, and the archive as it was.
        self.put("target/dep/include/dep.h", "int dep_f(void *s);\nint dep_new(void);\n")
        self.assertEqual(self.check(), (0, "reuse: dep changed, and still supplies what its build required"))
        self.assertEqual(self.get("target/own/bin/prog"), before)
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        mode = os.stat(os.path.join(self.root, "target/own/bin/prog")).st_mode
        # (Both keys changed; the reason names the file that asked for the link.)
        status, why = self.check(dep="3", quiet="2")
        self.assertEqual((status, why), (
            0, "relink: dep, quiet changed, and still supply what its compiles required: "
               "linked target/own/bin/prog again (target/dep/lib/libdep.a changed)"))
        self.assertNotEqual(self.get("target/own/bin/prog"), before)
        self.assertEqual(self.get("target/own/bin/prog"), self.fresh())
        self.assertEqual(os.stat(os.path.join(self.root, "target/own/bin/prog")).st_mode, mode)
        # The record is of the archive as it is now.
        self.assertEqual(self.check(dep="3", quiet="2"), (0, "reuse: nothing it was built from changed"))

    def test_a_library_staged_in_a_directory_of_the_build(self):
        # The build links a copy of the dependency's archive that it made
        # in a directory of its own (TinyX and the X libraries): the link
        # is of the dependency's file all the same.
        self.put("work/stage/lib/keep", "")
        shutil.copyfile(os.path.join(self.root, "target/dep/lib/libdep.a"), os.path.join(self.root, "work/stage/lib/libdep.a"))
        self.link(libdirs=("work/stage/lib",))
        self.assertIn("1 of 1 programs can be linked again", self.record()[1])
        self.assertRegex(self.body(), r"\nx 1 dep [0-9a-f]{64} target/dep/lib/libdep.a @ROOT@/work/stage/lib/libdep.a\n")
        shutil.rmtree(os.path.join(self.root, "work"))
        shutil.rmtree(os.path.join(self.root, "build"))
        before = self.get("target/own/bin/prog")
        self.assertEqual(self.check(), (0, "reuse: dep changed, and still supplies what its build required"))
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        status, why = self.check(dep="3")
        self.assertEqual((status, why[:7]), (0, "relink:"), why)
        self.assertNotEqual(self.get("target/own/bin/prog"), before)
        self.assertEqual(self.get("target/own/bin/prog"), self.fresh())

    def test_a_library_made_anew_of_a_dependency_s_objects(self):
        # Its archive taken apart and made again with one more object: no
        # copy of theirs, and their objects as they were.
        stage = os.path.join(self.root, "work/stage")
        os.makedirs(stage)
        subprocess.run(["ar", "x", os.path.join(self.root, "target/dep/lib/libdep.a")], cwd=stage, check=True)
        self.compile("work/stage/more.o", "int stage_more(void) { return 1; }\n")
        subprocess.run(["ar", "rcs", "libdep.a"] + sorted(n for n in os.listdir(stage)), cwd=stage, check=True,
                       stderr=subprocess.DEVNULL)
        self.link(libdirs=("work/stage",))
        self.assertIn("1 of 1 programs can be linked again", self.record()[1])
        self.assertRegex(self.body(), r"\ne dep target/dep/lib/libdep.a [0-9a-f]{64} work/stage/libdep.a\n")
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        self.assertEqual(self.check(dep="3"), (
            1, "recompile: dep: target/dep/lib/libdep.a changed, and work/stage/libdep.a holds its objects"))

    def test_a_program_that_is_gone(self):
        self.built()
        os.remove(os.path.join(self.root, "target/own/bin/prog"))
        self.assertEqual(self.check(), (1, "recompile: target/own/bin/prog, a program its build made, is gone"))

    def test_not_stripped_and_other_arguments(self):
        self.put("work/version.map", "{ global: _start; local: *; };\n")
        self.link(strip=None, more=["--version-script=work/version.map", "-Map", "work/prog.map", "--gc-sections"])
        self.assertEqual(self.record()[0], 0)
        body = self.body()
        self.assertIn("\nl 1 - - target/own/bin/prog\n", body)
        self.assertIn("\na 1 --version-script=@ROOT@/work/version.map\n", body)
        self.assertNotIn("prog.map", body)
        self.assertEqual(len(os.listdir(os.path.join(self.root, "store"))), 2)

    def test_a_strip_that_rewrites_the_program_headers(self):
        # GNU strip writes the table of program headers again, inside
        # what is loaded: the program is still its link's, stripped so.
        gnu = shutil.which("strip")
        if not gnu or b"GNU" not in subprocess.run([gnu, "--version"], stdout=subprocess.PIPE).stdout:
            self.skipTest("no GNU strip here")
        self.link(strip=None)
        subprocess.run([gnu, "-s", os.path.join(self.root, "target/own/bin/prog")], check=True)
        status, told = self.record()
        self.assertEqual((status, "1 of 1 programs can be linked again" in told), (0, True), told)
        self.assertIn("\nl 1 strip -s target/own/bin/prog\n", self.body())

    def test_a_program_over_a_library_of_the_same_build(self):
        # The program comes first among the outputs, and its link reads
        # what the library's link made (rustc over its librustc_driver):
        # each of the two run again is a file of its own.
        self.compile("work/so.o", "int so_f(void) { return 5; }\n")
        subprocess.run(["ld.lld", "-shared", "-soname", "libso.so", "-o", "work/libso.so", "work/so.o"],
                       cwd=self.root, env=self.env, check=True)
        os.makedirs(os.path.join(self.root, "target/own/lib"))
        shutil.copyfile(os.path.join(self.root, "work/libso.so"), os.path.join(self.root, "target/own/lib/libso.so"))
        subprocess.run([STRIP, "-s", os.path.join(self.root, "target/own/lib/libso.so")], check=True)
        self.link(more=["work/libso.so"])
        status, told = self.record()
        self.assertEqual((status, "2 of 2 programs can be linked again" in told), (0, True), told)
        self.assertRegex(self.body(), r"\nx 2 link 1 @ROOT@/work/libso.so\n")

    def test_a_fingerprint_is_of_what_is_loaded(self):
        # A strip moves what is not loaded and says so in the table of
        # program headers (llvm-strip, the segment of RISC-V's
        # attributes): the program is still its link's. What is loaded
        # is not its to change.
        self.link(strip=None)
        prog = os.path.join(self.root, "target/own/bin/prog")
        with open(prog, "rb") as f:
            data = bytearray(f.read())
        phoff, = struct.unpack_from("<Q", data, 32)
        phentsize, phnum = struct.unpack_from("<HH", data, 54)
        loads = [struct.unpack_from("<IIQQQQQQ", data, phoff + i * phentsize) for i in range(phnum)]
        other = next(i for i, ph in enumerate(loads) if ph[0] != 1)
        moved = bytearray(data)
        struct.pack_into("<Q", moved, phoff + other * phentsize + 8, 0x7fff0)
        with open(os.path.join(self.root, "moved"), "wb") as f:
            f.write(moved)
        self.assertEqual(requires.elf(os.path.join(self.root, "moved")).print, requires.elf(prog).print)
        text = next(ph for ph in loads if ph[0] == 1 and ph[1] & 1)
        changed = bytearray(data)
        changed[text[2] + text[5] - 1] ^= 0xff
        with open(os.path.join(self.root, "changed"), "wb") as f:
            f.write(changed)
        self.assertNotEqual(requires.elf(os.path.join(self.root, "changed")).print, requires.elf(prog).print)

    def test_a_link_the_compiler_runs_itself(self):
        # clang runs the linker beside itself before one of PATH, and the
        # watch before both (COMPILER_PATH): the link is made by the
        # linker clang would have run, and for no other program.
        self.compile("work/main.o", self.MAIN)
        self.put("llvm/run.c", "#include <sys/wait.h>\n#include <unistd.h>\n"
                 "int main(int c, char **v) { int s = 1; (void)c; if (fork() == 0) { execv(v[1], v + 1); _exit(127); }\n"
                 "  wait(&s); return WIFEXITED(s) ? WEXITSTATUS(s) : 1; }\n")
        beside = os.path.join(self.root, "llvm/bin")
        os.makedirs(beside)
        self.put("llvm/bin/ld.lld", "#!/bin/sh\necho \"$2\" >>\"$0.ran\"\nexec %s \"$@\"\n" % LLD)
        os.chmod(os.path.join(beside, "ld.lld"), 0o755)
        for name in "clang-0", "make":
            subprocess.run(["cc", os.path.join(self.root, "llvm/run.c"), "-o", os.path.join(beside, name)], check=True)
            os.makedirs(os.path.join(self.root, "target/own/bin"), exist_ok=True)
            subprocess.run([os.path.join(beside, name), os.path.join(self.root, "target/.myos-build/bin/ld.lld"),
                            "-o", "target/own/bin/by-" + name, "--entry=_start", "-z", "max-page-size=4096",
                            "work/main.o", "-L", "target/dep/lib", "-ldep"], cwd=self.root, env=self.env, check=True)
        self.assertEqual(self.get("llvm/bin/ld.lld.ran"), b"target/own/bin/by-clang-0\n")
        status, told = self.record()
        self.assertEqual((status, "2 of 2 programs can be linked again" in told), (0, True), told)

    def test_a_link_that_fails_now(self):
        self.built()
        self.archive("target/dep/lib/libdep.a", "int dep_other(void) { return 1; }\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("recompile: linking target/own/bin/prog again failed:", why)
        self.assertIn("dep_f", why)

    def test_a_library_that_is_now_found_elsewhere(self):
        # Linked again, the program would be of another file than the
        # record says it reads: no link the record can speak for.
        self.put("target/dep/early/README", "nothing yet\n")
        self.link(libdirs=("target/dep/early", "target/dep/lib"))
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nr 1 ld.lld\n", self.body())
        before = self.get("target/own/bin/prog")
        self.archive("target/dep/early/libdep.a", "int dep_f(void *s) { return 77; }\n")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("no longer reads the files it read", why)
        self.assertIn("target/dep/early/libdep.a", why)
        self.assertEqual(self.get("target/own/bin/prog"), before)

    def test_a_copy_that_goes_while_a_link_reads_it(self):
        # The archive the program links is the port's copy of the
        # dependency's, shipped with its directory.
        os.makedirs(os.path.join(self.root, "target/own/sdk/lib"))
        shutil.copy(os.path.join(self.root, "target/dep/lib/libdep.a"), os.path.join(self.root, "target/own/sdk/lib/libdep.a"))
        self.link(libdirs=("target/own/sdk/lib",))
        self.assertEqual(self.record()[0], 0)
        body = self.body()
        self.assertIn("\nt dep target/dep/lib target/own/sdk/lib\n", body)
        self.assertRegex(body, r"\nx 1 self [0-9a-f]{64} \S+ target/own/sdk/lib/libdep.a\n")
        os.remove(os.path.join(self.root, "target/dep/lib/libdep.a"))
        self.put("target/dep/lib/libother.a", "!<arch>\n")
        status, why = self.check()
        self.assertEqual(status, 1)
        self.assertIn("target/own/sdk/lib/libdep.a is gone from dep", why)
        self.assertTrue(os.path.exists(os.path.join(self.root, "target/own/sdk/lib/libdep.a")))

    def test_without_the_store(self):
        self.built()
        before = self.get("target/own/bin/prog")
        shutil.move(os.path.join(self.root, "store"), os.path.join(self.root, "elsewhere-store"))
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        self.assertEqual(self.check(), (3, "store: KEY"))
        self.assertEqual(self.get("target/own/bin/prog"), before)
        # Not needed while nothing it links changed.
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 11; }\n")
        self.put("target/dep/include/dep.h", "int dep_f(void *s);\nint dep_new(void);\n")
        self.assertEqual(self.check()[0], 0)
        shutil.move(os.path.join(self.root, "elsewhere-store"), os.path.join(self.root, "store"))
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        self.assertEqual(self.check(dep="3")[0], 0)
        self.assertEqual(self.get("target/own/bin/prog"), self.fresh())
        # Nor is an object that is no longer the one the link read.
        (name,) = os.listdir(os.path.join(self.root, "store"))
        with open(os.path.join(self.root, "store", name), "ab") as f:
            f.write(b"more")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 54321; }\n")
        self.assertEqual(self.check(dep="4"), (3, "store: KEY"))
        self.assertEqual(os.listdir(os.path.join(self.root, "store")), [])

    def test_a_program_no_kept_link_makes(self):
        # Linked past the watch (a linker run by its path), or changed
        # after its link in a way no strip does.
        self.link(watched=False, source=self.MAIN.replace("x++", "x--"))
        self.link(out="target/own/bin/patched", obj="work/patched.o", strip=None)
        with open(os.path.join(self.root, "target/own/bin/patched"), "ab") as f:
            f.write(b"signed")
        status, told = self.record()
        self.assertEqual((status, "0 of 2 programs can be linked again" in told), (0, True), told)
        self.assertIn("target/own/bin/patched (its link run again makes another file, or what was done to it "
                      "after is no strip)", told)
        self.assertIn("target/own/bin/prog (no link of it was seen)", told)
        body = self.body()
        self.assertIn("\no target/own/bin/patched\no target/own/bin/prog\n", body)
        self.assertNotIn("\nr ", body)
        self.assertNotIn("\nstore ", body)
        # What only its compiles could read changed: reused. What a link
        # takes: built.
        self.put("target/dep/include/dep.h", "int dep_f(void *s);\nint dep_new(void);\n")
        self.assertEqual(self.check()[0], 0)
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        self.assertEqual(self.check(dep="3"), (
            1, "recompile: dep changed what a program links, and no link of target/own/bin/patched, target/own/bin/prog was kept"))

    def test_an_object_written_again_after_the_link(self):
        # A new file under its name: the link kept the one it read.
        self.link()
        self.compile("work/main.o", self.MAIN.replace("x++", "x--"))
        status, told = self.record()
        self.assertEqual((status, "1 of 1 programs" in told), (0, True), told)

    def test_an_object_changed_in_place_after_the_link(self):
        # The same file with other bytes: what the link read is nowhere,
        # and linking what is there does not make the program.
        self.link()
        self.compile("work/other.o", self.MAIN.replace("x++", "x--"))
        with open(os.path.join(self.root, "work/main.o"), "r+b") as f:
            f.write(self.get("work/other.o"))
            f.truncate()
        status, told = self.record()
        self.assertEqual((status, "0 of 1 programs" in told), (0, True), told)

    def test_a_link_of_a_link(self):
        # A relocatable link of the build, then the program of it.
        self.compile("work/part.o", "int dep_f(void *s);\nint part(void) { return dep_f(0); }\n")
        self.compile("work/main.o", "int part(void);\nvoid _start(void) { volatile int x = part(); for (;;) x++; }\n")
        os.makedirs(os.path.join(self.root, "target/own/bin"))
        subprocess.run(["ld.lld", "-r", "-o", "work/whole.o", "work/part.o", "target/dep/lib/libdep.a", "--whole-archive"],
                       cwd=self.root, env=self.env, check=True)
        subprocess.run(["ld.lld", "-o", "target/own/bin/prog", "--entry=_start", "work/main.o", "work/whole.o"],
                       cwd=self.root, env=self.env, check=True)
        status, told = self.record()
        self.assertEqual((status, "1 of 1 programs can be linked again" in told), (0, True), told)
        body = self.body()
        self.assertIn("\nr 1 ld.lld\n", body)
        self.assertIn("\nx 2 link 1 @ROOT@/work/whole.o\n", body)
        shutil.rmtree(os.path.join(self.root, "work"))
        before = self.get("target/own/bin/prog")
        self.archive("target/dep/lib/libdep.a", "int dep_f(void *s) { return 12345; }\n")
        self.assertEqual(self.check()[0], 0)
        self.assertNotEqual(self.get("target/own/bin/prog"), before)

    def test_a_response_file(self):
        self.compile("work/main.o", self.MAIN)
        os.makedirs(os.path.join(self.root, "target/own/bin"))
        self.put("work/args", "--entry=_start \"work/main.o\"\n-L target/dep/lib -ldep\n")
        subprocess.run(["ld.lld", "-o", "target/own/bin/prog", "@work/args"], cwd=self.root, env=self.env, check=True)
        status, told = self.record()
        self.assertEqual((status, "1 of 1 programs can be linked again" in told), (0, True), told)
        self.assertIn("\na 1 @ROOT@/work/main.o\n", self.body())

    def test_a_question_is_no_link(self):
        done = subprocess.run(["ld.lld", "--version"], cwd=self.root, env=self.env, stdout=subprocess.PIPE, check=True)
        self.assertIn(b"LLD", done.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.root, "build/links")))
        # Nor is a link that fails kept, and its status is the linker's.
        self.compile("work/main.o", self.MAIN)
        done = subprocess.run(["ld.lld", "-o", "work/prog", "work/main.o"], cwd=self.root, env=self.env,
                              stderr=subprocess.PIPE)
        self.assertEqual(done.returncode, 1)
        self.assertEqual(os.listdir(os.path.join(self.root, "build/links")) if os.path.isdir(
            os.path.join(self.root, "build/links")) else [], [])

    def test_a_program_of_the_build_machine(self):
        self.put("t-host.c", "int main(void) { return 0; }\n")
        os.makedirs(os.path.join(self.root, "target/own/bin"))
        if subprocess.run(["cc", os.path.join(self.root, "t-host.c"), "-o", os.path.join(self.root, "target/own/bin/tool")],
                          stderr=subprocess.DEVNULL).returncode != 0:
            self.skipTest("no C library to link a program of this machine")
        if requires.elf(os.path.join(self.root, "target/own/bin/tool")) is None or not requires.elf(
                os.path.join(self.root, "target/own/bin/tool")).host():
            self.skipTest("this machine's programs name no dynamic linker")
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nimage IMAGE\n", self.body())
        self.assertNotIn("\no ", self.body())
        self.assertEqual(self.check()[0], 0)
        self.assertEqual(self.check(image="ANOTHER"), (
            1, "recompile: its outputs hold programs of the build machine, built in another CI image"))


class Copies(Tree):
    """Outputs that are a dependency's files as they are."""

    def setUp(self):
        super().setUp()
        for name, text in (("a.h", "int a;\n"), ("sub/b.h", "int b;\n"), ("sub/deep/c.h", "int c;\n"), ("empty.h", "")):
            self.put("target/dep/include/" + name, text)
            self.put("target/own/sdk/include/" + name, text)
        self.put("target/dep/lib/one.txt", "one\n")
        self.put("target/dep/lib/two.txt", "two\n")
        self.put("target/own/sdk/lib/one.txt", "one\n")
        self.put("target/own/sdk/include/more/own.h", "int own;\n")
        self.put("target/own/empty.h", "")
        os.symlink("a.h", os.path.join(self.root, "target/dep/include/link.h"))
        os.symlink("a.h", os.path.join(self.root, "target/own/sdk/include/link.h"))
        self.put("build/headers", os.path.join(self.root, "target/dep/include/a.h") + "\n")
        self.compiled()
        self.assertEqual(self.record()[0], 0)

    def test_what_is_a_copy(self):
        body = self.body()
        self.assertIn("\nt dep target/dep/include target/own/sdk/include\n", body)
        self.assertRegex(body, r"\nc dep target/dep/include/sub/deep/c.h target/own/sdk/include/sub/deep/c.h [0-9a-f]{64}\n")
        self.assertRegex(body, r"\nc dep target/dep/include/empty.h target/own/sdk/include/empty.h ")
        self.assertRegex(body, r"\nc dep target/dep/include/link.h target/own/sdk/include/link.h ")
        self.assertRegex(body, r"\nc dep target/dep/lib/one.txt target/own/sdk/lib/one.txt ")
        # One file of two is no directory copied; an empty file alone is
        # no copy; its own file is its own.
        self.assertNotIn("\nt dep target/dep/lib ", body)
        self.assertNotIn(" target/own/empty.h ", body)
        self.assertEqual([line for line in body.split("\n") if "own.h" in line], ["m target/own/sdk/include/more/own.h"])
        self.assertNotIn("\nm target/own/sdk/include/a.h\n", body)
        # A file that is no header may have been read too: as it was.
        self.assertIn("\nf dep target/dep/lib/one.txt ", body)
        self.assertNotIn("\nd ", body)

    def test_copied_again(self):
        self.put("target/dep/include/sub/b.h", "int b;\nint b2;\n")
        self.put("target/dep/include/sub/new/d.h", "int d;\n")
        os.remove(os.path.join(self.root, "target/dep/include/sub/deep/c.h"))
        os.remove(os.path.join(self.root, "target/dep/include/link.h"))
        os.symlink("sub/b.h", os.path.join(self.root, "target/dep/include/link.h"))
        status, why = self.check()
        self.assertEqual((status, why), (
            0, "repackage: dep changed, and still supplies what its compiles required: copied 4 of its files anew "
               "(target/dep/include/link.h changed, target/dep/include/sub/b.h changed, "
               "target/dep/include/sub/new/d.h is new (and 1 more))"))
        self.assertEqual(self.get("target/own/sdk/include/sub/b.h"), b"int b;\nint b2;\n")
        self.assertEqual(self.get("target/own/sdk/include/sub/new/d.h"), b"int d;\n")
        self.assertFalse(os.path.exists(os.path.join(self.root, "target/own/sdk/include/sub/deep/c.h")))
        self.assertEqual(os.readlink(os.path.join(self.root, "target/own/sdk/include/link.h")), "sub/b.h")
        self.assertEqual(self.get("target/own/sdk/include/more/own.h"), b"int own;\n")
        self.assertEqual(self.check(), (0, "reuse: nothing it was built from changed"))
        # And the next change is of the copies as they are now.
        self.put("target/dep/include/sub/new/d.h", "int d;\nint d2;\n")
        self.assertEqual(self.check(dep="3")[0], 0)
        self.assertEqual(self.get("target/own/sdk/include/sub/new/d.h"), b"int d;\nint d2;\n")

    def test_a_copy_that_is_gone_is_put_back(self):
        # Its file is what it was: the copy is made again, whatever else
        # there is to do, and the port is not current without it.
        os.remove(os.path.join(self.root, "target/own/sdk/include/sub/b.h"))
        self.put("target/own/sdk/lib/one.txt", "another\n")
        self.assertEqual(self.check(dep="1"), (
            0, "repackage: put back 2 of its files that were gone or no longer a dependency's "
               "(target/own/sdk/include/sub/b.h, target/own/sdk/lib/one.txt)"))
        self.assertEqual(self.get("target/own/sdk/include/sub/b.h"), b"int b;\n")
        self.assertEqual(self.get("target/own/sdk/lib/one.txt"), b"one\n")
        self.assertEqual(self.check(dep="1"), (0, "reuse: nothing it was built from changed"))
        # Beside a file of theirs that is new: both, not the new one alone.
        os.remove(os.path.join(self.root, "target/own/sdk/include/a.h"))
        self.put("target/dep/include/sub/new/d.h", "int d;\n")
        status, why = self.check()
        self.assertEqual((status, why[:10]), (0, "repackage:"), why)
        self.assertIn("put back 1 of its files", why)
        self.assertEqual(self.get("target/own/sdk/include/a.h"), b"int a;\n")
        self.assertEqual(self.get("target/own/sdk/include/sub/new/d.h"), b"int d;\n")

    def test_a_file_of_its_own_that_is_gone(self):
        # Beside a copy to put back and a new file of the dependency's:
        # what the build made and nothing here makes again has to be
        # there, or the port is not the one the record is of.
        self.put("target/own/sdk/own.h", "int own;\n")
        self.assertEqual(self.record()[0], 0)
        self.assertIn("\nm target/own/sdk/own.h\n", self.body())
        self.assertNotIn("\nm target/own/sdk/include/a.h\n", self.body())
        os.remove(os.path.join(self.root, "target/own/sdk/own.h"))
        os.remove(os.path.join(self.root, "target/own/sdk/include/a.h"))
        self.put("target/dep/include/sub/new/d.h", "int d;\n")
        self.assertEqual(self.check(), (1, "recompile: target/own/sdk/own.h, a file its build made, is gone"))
        self.assertFalse(os.path.exists(os.path.join(self.root, "target/own/sdk/include/a.h")))
        self.put("target/own/sdk/own.h", "int own;\n")
        self.assertEqual(self.check()[:1], (0,))

    def test_a_copy_whose_file_is_gone(self):
        os.remove(os.path.join(self.root, "target/dep/lib/one.txt"))
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/lib/one.txt is gone"))
        self.put("target/dep/lib/one.txt", "one\n")
        os.remove(os.path.join(self.root, "target/dep/include/a.h"))
        self.assertEqual(self.check(), (1, "recompile: dep: target/dep/include/a.h is gone"))

    def test_a_copy_of_one_of_two_files_that_were_the_same(self):
        # The same header for two arches: the copy is of the one whose
        # path is most like its own, while nothing tells them apart.
        for arch in ("x86_64", "aarch64"):
            self.put("target/dep-%s/include/conf.h" % arch, "int conf;\n")
            self.put("target/dep-%s/include/only.h" % arch, "int only_%s;\n" % arch)
            self.put("target/own/%s/include/conf.h" % arch, "int conf;\n")
            self.put("target/own/%s/include/only.h" % arch, "int only_%s;\n" % arch)
        spec = self.spec().replace("root dep target/dep-host\n", "root dep target/dep-x86_64\nroot dep target/dep-aarch64\n")
        self.assertEqual(self.record(spec)[0], 0)
        body = self.body()
        self.assertIn("\nt dep target/dep-x86_64 target/own/x86_64\n", body)
        self.assertIn("\nt dep target/dep-aarch64 target/own/aarch64\n", body)
        self.assertIn("\nd dep target/dep-aarch64/include/conf.h target/own/x86_64/include/conf.h\n", body)
        # Changed the same in both: copied again, each from its own.
        for arch in ("x86_64", "aarch64"):
            self.put("target/dep-%s/include/conf.h" % arch, "int conf;\nint more;\n")
        spec = spec.replace("dep:1", "dep:2")
        self.assertEqual(self.check(spec=spec)[0], 0)
        self.assertEqual(self.get("target/own/aarch64/include/conf.h"), b"int conf;\nint more;\n")
        # Apart: which of the two each was a copy of was never known.
        self.put("target/dep-aarch64/include/conf.h", "int conf;\nint arm;\n")
        status, why = self.check(spec=spec.replace("dep:2", "dep:3"))
        self.assertEqual(status, 1)
        self.assertIn("were the same file and no longer are", why)

    def test_a_new_file_where_the_port_has_its_own(self):
        self.put("target/dep/include/more/own.h", "int theirs;\n")
        self.assertEqual(self.check(), (
            1, "recompile: dep: target/dep/include/more/own.h is new, and target/own/sdk/include/more/own.h is another file"))
        self.assertEqual(self.get("target/own/sdk/include/more/own.h"), b"int own;\n")


if __name__ == "__main__":
    unittest.main()
