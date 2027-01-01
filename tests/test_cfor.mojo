"""C-style for and ((...)) checks (mirrors just-bash-py)."""

from std.testing import TestSuite, assert_equal

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_c_for_basic() raises:
    assert_equal(_run("for ((i = 0; i < 3; i++)); do echo $i; done"), "0\n1\n2\n")
    assert_equal(
        _run("s=0; for ((i = 1; i <= 4; i++)); do s=$((s + i)); done; echo $s"), "10\n"
    )
    assert_equal(
        _run("for ((i = 5; i > 0; i--)); do echo -n $i; done; echo"), "54321\n"
    )


def test_c_for_empty_and_multi() raises:
    # empty cond = always true; break exits
    assert_equal(
        _run(
            "i=0; for ((; ; i++)); do if test $i -ge 3; then break; fi; echo $i; done"
        ),
        "0\n1\n2\n",
    )
    # multiple init/update via comma operator
    assert_equal(
        _run("for ((i = 0, j = 10; i < 2; i++, j--)); do echo $i,$j; done"),
        "0,10\n1,9\n",
    )
    # continue still runs the update
    assert_equal(
        _run(
            "for ((i = 0; i < 4; i++)); do if test $i -eq 2; then continue; fi; echo"
            " $i; done"
        ),
        "0\n1\n3\n",
    )


def test_arith_command() raises:
    assert_equal(_run("((x = 5)); echo $x"), "5\n")
    assert_equal(_run("((x = 2 > 1)); echo $x"), "1\n")
    assert_equal(_run("((1)); echo $?"), "0\n")
    assert_equal(_run("((0)); echo $?"), "1\n")
    assert_equal(_run("x=3; ((x += 4)); echo $x"), "7\n")
    assert_equal(_run("x=3; ((x++)); echo $x"), "4\n")
    assert_equal(_run("x=3; echo $((x++)) $x"), "3 4\n")
    assert_equal(_run("echo $((x = 9)) $x"), "9 9\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
