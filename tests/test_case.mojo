"""Case statement checks (mirrors just-bash-py execute_case)."""

from std.testing import TestSuite, assert_equal

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_case_normal() raises:
    assert_equal(
        _run("case b in a) echo A;; b) echo B;; *) echo other;; esac"),
        "B\n",
    )
    assert_equal(_run("case z in a) echo A;; *) echo other;; esac"), "other\n")
    assert_equal(_run("x=2; case $x in 1) echo one;; 2) echo two;; esac"), "two\n")


def test_case_patterns() raises:
    assert_equal(
        _run("case cat in dog|cat|bird) echo animal;; *) echo no;; esac"),
        "animal\n",
    )
    assert_equal(
        _run("case hello.txt in *.txt) echo text;; *) echo no;; esac"),
        "text\n",
    )
    assert_equal(
        _run("case abc in a*) echo starts-a;; *) echo no;; esac"),
        "starts-a\n",
    )
    # no match and no default: exit 0, no output
    assert_equal(_run("case z in a) echo A;; esac; echo code=$?"), "code=0\n")


def test_case_terminators() raises:
    # ;& falls through to the next body without a pattern check
    assert_equal(
        _run("case a in a) echo first ;& b) echo second;; esac"),
        "first\nsecond\n",
    )
    # ;;& resumes pattern checking at the next item
    assert_equal(
        _run("case a in a) echo first ;;& a) echo second;; *) echo third;; esac"),
        "first\nsecond\n",
    )
    assert_equal(
        _run("case a in a) echo first ;;& b) echo second;; *) echo third;; esac"),
        "first\nthird\n",
    )


def test_case_in_loop_break() raises:
    # break inside a case body breaks the enclosing loop
    assert_equal(
        _run(
            "for x in a b c; do case $x in b) break;; *) echo $x;; esac; done; echo"
            " done"
        ),
        "a\ndone\n",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
