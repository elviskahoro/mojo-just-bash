"""External command emulation checks (issue #5)."""

from std.testing import TestSuite, assert_equal, assert_true

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _seeded() -> ShellState:
    var st = ShellState()
    _ = st.fs.make_dir("/home/user/dir", True)
    _ = st.fs.write_file("/home/user/dir/a.txt", "alpha\nbeta\ngamma\n")
    _ = st.fs.write_file("/home/user/dir/b.txt", "one\ntwo\ntwo\n")
    return st^


def test_fs_commands() raises:
    var st = _seeded()
    assert_equal(exec_script(st, "cat dir/a.txt").stdout, "alpha\nbeta\ngamma\n")
    assert_equal(exec_script(st, "ls dir").stdout, "a.txt\nb.txt\n")
    _ = exec_script(st, "mkdir newdir; touch newdir/x.txt")
    assert_true(st.fs.exists("/home/user/newdir/x.txt"))
    _ = exec_script(st, "cp dir/a.txt copy.txt; mv copy.txt moved.txt")
    assert_true(st.fs.exists("/home/user/moved.txt"))
    assert_equal(st.fs.exists("/home/user/copy.txt"), False)
    _ = exec_script(st, "rm moved.txt")
    assert_equal(st.fs.exists("/home/user/moved.txt"), False)
    var r = exec_script(st, "rm missing.txt")
    assert_equal(r.exit_code, 1)
    var r2 = exec_script(st, "cat missing.txt")
    assert_equal(r2.exit_code, 1)
    assert_true(r2.stderr.find("No such file").or_else(-1) >= 0)


def test_find_head_tail() raises:
    var st = _seeded()
    var out = exec_script(st, "find dir -name '*.txt'").stdout
    assert_true(out.find("a.txt").or_else(-1) >= 0)
    assert_true(out.find("b.txt").or_else(-1) >= 0)
    assert_equal(exec_script(st, "head -n 2 dir/a.txt").stdout, "alpha\nbeta\n")
    assert_equal(exec_script(st, "tail -n 1 dir/a.txt").stdout, "gamma\n")
    assert_equal(exec_script(st, "head -1 dir/a.txt").stdout, "alpha\n")


def test_grep_sed_awk() raises:
    var st = _seeded()
    assert_equal(exec_script(st, "grep beta dir/a.txt").stdout, "beta\n")
    assert_equal(exec_script(st, "grep -c two dir/b.txt").stdout, "2\n")
    assert_equal(exec_script(st, "grep -v two dir/b.txt").stdout, "one\n")
    var rn = exec_script(st, "grep zzz dir/a.txt")
    assert_equal(rn.exit_code, 1)
    assert_equal(
        exec_script(st, "sed 's/beta/BETA/' dir/a.txt").stdout, "alpha\nBETA\ngamma\n"
    )
    assert_equal(exec_script(st, "sed -n 's/two/TWO/p' dir/b.txt").stdout, "TWO\nTWO\n")
    assert_equal(
        exec_script(st, "awk '{print $1}' dir/a.txt").stdout, "alpha\nbeta\ngamma\n"
    )
    assert_equal(
        exec_script(st, "printf 'a 1\nb 2\n' | awk '$2 == 2 {print $1}'").stdout,
        "b\n",
    )


def test_sort_uniq_wc_tr_cut() raises:
    var st = _seeded()
    assert_equal(exec_script(st, "sort dir/b.txt").stdout, "one\ntwo\ntwo\n")
    assert_equal(exec_script(st, "sort -r dir/b.txt").stdout, "two\ntwo\none\n")
    assert_equal(exec_script(st, "sort -u dir/b.txt").stdout, "one\ntwo\n")
    assert_equal(exec_script(st, "uniq dir/b.txt").stdout, "one\ntwo\n")
    assert_equal(exec_script(st, "wc -l dir/a.txt").stdout, "3 dir/a.txt\n")
    assert_equal(
        exec_script(st, "tr a-z A-Z < dir/a.txt").stdout, "ALPHA\nBETA\nGAMMA\n"
    )
    assert_equal(exec_script(st, "echo 'a:b:c' | cut -d: -f2").stdout, "b\n")
    assert_equal(exec_script(st, "grep -c two dir/b.txt | tr -d ' '").stdout, "2\n")
    var rn = exec_script(st, "sort -z dir/a.txt")
    assert_equal(rn.exit_code, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
