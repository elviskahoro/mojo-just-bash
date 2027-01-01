"""Expansion engine checks (issue #2)."""

from std.testing import TestSuite, assert_equal, assert_true

from just_bash.interpreter import exec_script, expand_word
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def _fields(raw: String) -> List[String]:
    var st = ShellState()
    st.env.set("X", "hello world")
    return expand_word(st, raw)


def test_variables() raises:
    assert_equal(_run("X=foo; echo $X"), "foo\n")
    assert_equal(_run("X=foo; echo ${X}"), "foo\n")
    assert_equal(_run("false; echo $?"), "1\n")
    assert_equal(_run("echo ${UNSET:-def}"), "def\n")
    assert_equal(_run("X=; echo ${X:-def}"), "def\n")
    assert_equal(_run("X=v; echo ${X:+alt}"), "alt\n")
    assert_equal(_run("echo ${UNSET-def2}"), "def2\n")
    assert_equal(_run("X=abcdef; echo ${#X}"), "6\n")
    assert_equal(_run("X=/a/b/c.txt; echo ${X##*/}"), "c.txt\n")
    assert_equal(_run("X=/a/b/c.txt; echo ${X%.txt}"), "/a/b/c\n")


def test_quotes_and_escapes() raises:
    assert_equal(_run("X=foo; echo '$X'"), "$X\n")
    assert_equal(_run('X=foo; echo "$X"'), "foo\n")
    assert_equal(_run("echo a\\ b"), "a b\n")
    assert_equal(_run('echo "a\\$b"'), "a$b\n")
    assert_equal(_run("echo '' x"), " x\n")


def test_tilde_subst_arith() raises:
    assert_equal(_run("echo ~"), "/home/user\n")
    assert_equal(_run("echo ~/f"), "/home/user/f\n")
    assert_equal(_run("echo $(echo inner)"), "inner\n")
    assert_equal(_run("echo $(echo $(echo deep))"), "deep\n")
    assert_equal(_run("echo $(echo ')')"), ")\n")
    assert_equal(_run("echo $((2 + 3 * 4))"), "14\n")
    assert_equal(_run("X=5; echo $((X + 1))"), "6\n")
    assert_equal(_run("echo $((2 ** 3))"), "8\n")


def test_splitting_and_glob() raises:
    var f = _fields("$X")
    assert_equal(len(f), 2)
    assert_equal(f[0], "hello")
    assert_equal(f[1], "world")
    var q = _fields('"$X"')
    assert_equal(len(q), 1)
    assert_equal(q[0], "hello world")
    var st = ShellState()
    _ = st.fs.write_file("/home/user/a.txt", "x")
    _ = st.fs.write_file("/home/user/b.txt", "y")
    _ = st.fs.write_file("/home/user/c.md", "z")
    var g = expand_word(st, "*.txt")
    assert_equal(len(g), 2)
    assert_equal(g[0], "a.txt")
    assert_equal(g[1], "b.txt")
    var none = expand_word(st, "*.zzz")
    assert_equal(len(none), 1)
    assert_equal(none[0], "*.zzz")


def test_nounset_fails_loudly() raises:
    var st = ShellState()
    var r = exec_script(st, "set -u; echo $NOPE")
    assert_equal(r.exit_code, 1)
    assert_true(r.stderr.find("unbound variable").or_else(-1) >= 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
