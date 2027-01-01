"""Builtins checks (issue #4)."""

from std.testing import TestSuite, assert_equal, assert_true

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_echo_cd_pwd() raises:
    assert_equal(_run("echo -n hi"), "hi")
    assert_equal(_run(r"echo -e 'a\nb'"), "a\nb\n")
    var st = ShellState()
    _ = st.fs.make_dir("/home/user/sub", True)
    var r = exec_script(st, "cd sub; pwd; cd -; pwd")
    assert_equal(r.stdout, "/home/user/sub\n/home/user\n/home/user\n")
    assert_equal(st.cwd, "/home/user")
    assert_equal(st.env.get("PWD"), "/home/user")
    var st2 = ShellState()
    _ = exec_script(st2, "cd /tmp; cd; pwd")
    assert_equal(st2.cwd, "/home/user")
    var st3 = ShellState()
    var r3 = exec_script(st3, "cd /nonexistent")
    assert_equal(r3.exit_code, 1)


def test_export_unset_alias() raises:
    var st = ShellState()
    var r = exec_script(st, "export FOO=bar; echo $FOO; unset FOO; echo ${FOO:-gone}")
    assert_equal(r.stdout, "bar\ngone\n")
    var st2 = ShellState()
    var r2 = exec_script(st2, "alias ll='echo aliased'; ll")
    assert_equal(r2.stdout, "aliased\n")
    var st3 = ShellState()
    var r3 = exec_script(st3, "alias x='echo hi'; unalias x; x")
    assert_equal(r3.exit_code, 127)


def test_test_builtin() raises:
    var st = ShellState()
    _ = st.fs.write_file("/home/user/f.txt", "data")
    assert_equal(exec_script(st, "test -f f.txt; echo $?").stdout, "0\n")
    assert_equal(exec_script(st, "test -d f.txt; echo $?").stdout, "1\n")
    assert_equal(exec_script(st, "[ -e f.txt ]; echo $?").stdout, "0\n")
    assert_equal(_run("test -z ''; echo $?"), "0\n")
    assert_equal(_run("test -n x; echo $?"), "0\n")
    assert_equal(_run("test abc = abc; echo $?"), "0\n")
    assert_equal(_run("test abc != def; echo $?"), "0\n")
    assert_equal(_run("test 3 -gt 2; echo $?"), "0\n")
    assert_equal(_run("test 2 -ge 3; echo $?"), "1\n")
    assert_equal(_run("[ x = x ]; echo $?"), "0\n")
    assert_equal(_run("test ! -e /nope; echo $?"), "0\n")


def test_true_false_exit_set() raises:
    assert_equal(_run("true; echo $?"), "0\n")
    assert_equal(_run("false; echo $?"), "1\n")
    assert_equal(_run(":; echo $?"), "0\n")
    var st = ShellState()
    var r = exec_script(st, "echo before; exit 3; echo after")
    assert_equal(r.stdout, "before\n")
    assert_equal(r.exit_code, 3)
    var st2 = ShellState()
    var r2 = exec_script(st2, "set -u; echo $MISSING_VAR_XYZ")
    assert_equal(r2.exit_code, 1)
    var st3 = ShellState()
    _ = exec_script(st3, "set -e")
    assert_true(st3.errexit)
    _ = exec_script(st3, "set +e")
    assert_equal(st3.errexit, False)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
