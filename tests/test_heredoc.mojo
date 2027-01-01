"""Heredoc checks (mirrors just-bash-py test_heredoc semantics)."""

from std.testing import TestSuite, assert_equal

from just_bash.interpreter import exec_script
from just_bash.types import ShellState


def _run(src: String) -> String:
    var st = ShellState()
    return exec_script(st, src).stdout


def test_basic_heredoc() raises:
    assert_equal(_run("cat <<EOF\nhello\nEOF"), "hello\n")
    assert_equal(_run("cat <<EOF\nline1\nline2\nEOF"), "line1\nline2\n")


def test_heredoc_expansion() raises:
    assert_equal(_run("X=world; cat <<EOF\nhello $X\nEOF"), "hello world\n")
    assert_equal(_run("X=world; cat <<'EOF'\nhello $X\nEOF"), "hello $X\n")
    assert_equal(_run('X=world; cat <<"EOF"\nhello $X\nEOF'), "hello $X\n")
    assert_equal(_run("cat <<EOF\n\\$notvar\nEOF"), "$notvar\n")


def test_heredoc_tab_strip() raises:
    assert_equal(_run("cat <<-EOF\n\tstripped\n\tEOF"), "stripped\n")
    assert_equal(_run("cat <<EOF\n\tkept\nEOF"), "\tkept\n")


def test_heredoc_positions() raises:
    # heredoc on a pipeline stage
    assert_equal(_run("cat <<EOF | tr a-z A-Z\nshout\nEOF"), "SHOUT\n")
    # two heredocs on one line, bodies in order
    assert_equal(
        _run("cat <<A; cat <<B\nfirst\nA\nsecond\nB"),
        "first\nsecond\n",
    )
    # heredoc feeding a redirect chain
    assert_equal(_run("grep b <<EOF\nabc\ndef\nEOF"), "abc\n")


def test_herestring() raises:
    assert_equal(_run("cat <<< hello"), "hello\n")
    assert_equal(_run("X=hi; cat <<< $X"), "hi\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
