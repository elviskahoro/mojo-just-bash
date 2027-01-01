"""Control flow checks (mirrors just-bash-py semantics)."""

from std.testing import TestSuite, assert_equal, assert_true

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_if_elif_else() raises:
    assert_equal(_run("if true; then echo yes; fi"), "yes\n")
    assert_equal(_run("if false; then echo no; else echo alt; fi"), "alt\n")
    assert_equal(
        _run(
            "x=2; if test $x -eq 1; then echo one; elif test $x -eq 2; then echo two;"
            " else echo other; fi"
        ),
        "two\n",
    )
    assert_equal(
        _run(
            "if test 1 -eq 2; then echo a; elif test 2 -eq 2; then echo b; else echo"
            " c; fi"
        ),
        "b\n",
    )
    assert_equal(_run("if false; then echo x; fi; echo $?"), "0\n")
    assert_equal(_run("if true; then\n echo multi\nfi"), "multi\n")


def test_for_loops() raises:
    assert_equal(_run("for x in a b c; do echo $x; done"), "a\nb\nc\n")
    assert_equal(_run("s=0; for n in 1 2 3; do s=$((s + n)); done; echo $s"), "6\n")
    assert_equal(_run("for x in; do echo never; done; echo done"), "done\n")
    assert_equal(
        _run("multi() { for a in $@; do echo $a; done; }; multi p q"), "p\nq\n"
    )


def test_while_until() raises:
    assert_equal(
        _run("i=0; while test $i -lt 3; do i=$((i + 1)); done; echo $i"), "3\n"
    )
    assert_equal(
        _run("i=0; until test $i -ge 2; do i=$((i + 1)); done; echo $i"), "2\n"
    )
    assert_equal(_run("while false; do echo never; done; echo ok"), "ok\n")


def test_break_continue() raises:
    assert_equal(
        _run("for x in 1 2 3 4; do if test $x -eq 3; then break; fi; echo $x; done"),
        "1\n2\n",
    )
    assert_equal(
        _run("for x in 1 2 3; do if test $x -eq 2; then continue; fi; echo $x; done"),
        "1\n3\n",
    )
    # break 2: exits both loops (just-bash-py test_break_2 semantics)
    assert_equal(
        _run(
            "for a in 1 2; do for b in x y; do if test $b = y; then break 2; fi; echo"
            " $a$b; done; done; echo end"
        ),
        "1x\nend\n",
    )


def test_group_and_subshell() raises:
    assert_equal(_run("{ echo a; echo b; }"), "a\nb\n")
    var st = ShellState()
    var r = exec_script(st, "(cd /tmp; pwd); pwd")
    assert_equal(r.stdout, "/tmp\n/home/user\n")
    var st2 = ShellState()
    var r2 = exec_script(st2, "X=outer; (X=inner; echo $X); echo $X")
    assert_equal(r2.stdout, "inner\nouter\n")
    # FS writes inside a subshell persist (shared FS, like just-bash-py)
    var st3 = ShellState()
    _ = exec_script(st3, "(echo data > sub.txt); cat sub.txt")
    assert_equal(st3.fs.read_file("/home/user/sub.txt"), "data\n")
    # exit inside a subshell only exits the subshell
    assert_equal(_run("(exit 3); echo survived"), "survived\n")


def test_functions() raises:
    assert_equal(_run("f() { echo hello; }; f"), "hello\n")
    assert_equal(_run("f() { echo $1 $2; }; f a b"), "a b\n")
    assert_equal(_run("f() { echo $#; }; f x y z"), "3\n")
    assert_equal(_run("f() { echo $FUNCNAME; }; f"), "f\n")
    assert_equal(
        _run(
            "fact() { if test $1 -le 1; then echo 1; else r=$(fact $(( $1 - 1 ))); echo"
            " $(( r * $1 )); fi; }; fact 5"
        ),
        "120\n",
    )
    # return exits the function with a code, not the script
    assert_equal(
        _run("f() { return 7; echo unreachable; }; f; echo code=$?"), "code=7\n"
    )
    # params restored after call
    assert_equal(
        _run("g() { echo inner=$1; }; g one; echo outer=${1:-none}"),
        "inner=one\nouter=none\n",
    )
    # nested function calls
    assert_equal(
        _run("inner() { echo in; }; outer() { inner; echo out; }; outer"), "in\nout\n"
    )
    # function keyword form
    assert_equal(_run("function h { echo hf; }; h"), "hf\n")


def test_compound_in_pipeline_and_redirect() raises:
    assert_equal(_run("if true; then echo yes; fi | tr a-z A-Z"), "YES\n")
    var st = ShellState()
    _ = exec_script(st, "for x in a b; do echo $x; done > out.txt")
    assert_equal(st.fs.read_file("/home/user/out.txt"), "a\nb\n")
    assert_equal(_run("{ echo grouped; } | tr a-z A-Z"), "GROUPED\n")


def test_set_e_in_condition() raises:
    # just-bash-py test_set_e_if_condition: failing condition must not exit
    assert_equal(_run("set -e; if false; then echo no; fi; echo alive"), "alive\n")
    var st = ShellState()
    var r = exec_script(st, "for x in a; do break; done; echo $x")
    assert_equal(r.stdout, "a\n")
    assert_true(st.loop_depth == 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
