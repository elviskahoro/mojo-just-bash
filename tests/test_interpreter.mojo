"""Executor checks (issue #3)."""

from std.testing import TestSuite, assert_equal, assert_true

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_pipeline_and_redirect() raises:
    var st = ShellState()
    var r = exec_script(st, "echo hello | tr a-z A-Z > out.txt; cat out.txt")
    assert_equal(r.stdout, "HELLO\n")
    assert_equal(r.exit_code, 0)
    assert_equal(st.fs.read_file("/home/user/out.txt"), "HELLO\n")


def test_and_or_and_negation() raises:
    assert_equal(_run("true && echo yes"), "yes\n")
    assert_equal(_run("false && echo no; echo done"), "done\n")
    assert_equal(_run("false || echo fb"), "fb\n")
    assert_equal(_run("! false; echo $?"), "0\n")
    assert_equal(_run("! true; echo $?"), "1\n")


def test_pipefail() raises:
    var st = ShellState()
    var r = exec_script(st, "set -o pipefail; false | true; echo code=$?")
    assert_equal(r.stdout, "code=1\n")
    var st2 = ShellState()
    var r2 = exec_script(st2, "false | true; echo code=$?")
    assert_equal(r2.stdout, "code=0\n")


def test_redirects() raises:
    var st = ShellState()
    _ = exec_script(st, "echo one > f.txt; echo two >> f.txt; cat < f.txt")
    assert_equal(st.fs.read_file("/home/user/f.txt"), "one\ntwo\n")
    var st2 = ShellState()
    var r = exec_script(st2, "nosuchcmd 2> err.txt; cat err.txt")
    assert_equal(r.stdout, "bash: nosuchcmd: command not found\n")
    var st3 = ShellState()
    var r3 = exec_script(st3, "echo out >&2")
    assert_equal(r3.stdout, "")
    assert_equal(r3.stderr, "out\n")
    var st4 = ShellState()
    var r4 = exec_script(st4, "cat < missing.txt")
    assert_equal(r4.exit_code, 1)
    assert_true(r4.stderr.find("No such file").or_else(-1) >= 0)


def test_assignments() raises:
    assert_equal(_run("X=bar"), "")
    var st = ShellState()
    _ = exec_script(st, "X=bar")
    assert_equal(st.env.get("X"), "bar")
    var st2 = ShellState()
    # Bash expands $Y in argv before the prefix assignment applies.
    var r = exec_script(st2, "Y=tmp eval 'echo $Y'; echo ${Y:-unset}")
    assert_equal(r.stdout, "tmp\nunset\n")


def test_errors() raises:
    var st = ShellState()
    var r = exec_script(st, "definitelynotacommand")
    assert_equal(r.exit_code, 127)
    assert_true(r.stderr.find("command not found").or_else(-1) >= 0)
    var st2 = ShellState()
    var r2 = exec_script(st2, "echo hi |")
    assert_true(r2.exit_code != 0)
    assert_true(r2.stderr.find("syntax error").or_else(-1) >= 0)


def test_errexit() raises:
    var st = ShellState()
    var r = exec_script(st, "set -e; false; echo unreachable")
    assert_equal(r.stdout, "")
    assert_equal(r.exit_code, 1)
    var st2 = ShellState()
    var r2 = exec_script(st2, "set -e; false || true; echo ok")
    assert_equal(r2.stdout, "ok\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
