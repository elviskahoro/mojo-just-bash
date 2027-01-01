"""Expansion engine, builtins, and executor (issues #2, #3, #4).

Pipeline: tokenize (lexer) -> parse_script (parser) -> exec_script here.
Raw word tokens keep their spelling; expansion happens at execution time:
variables (incl. ${...} operators), single/double quotes, backslash,
tilde, command substitution $(...) (quote-aware matching, subshell copy of
state), arithmetic $((...)) via util.eval_arith, word splitting on
unquoted results, and pathname (glob) expansion against the virtual FS.
"""

from .commands import _glob_match_ext, run_external
from .fs import normalize_path, parent_path
from .lexer import TokenKind, tokenize
from .parser import AndOr, Pipeline, Redirect, Script, SimpleCommand, parse_script
from .types import ExecResult, ShellState, ok
from .util import (
    chr_of,
    eval_arith,
    eval_arith_inplace,
    is_digit_byte,
    is_name_char,
    is_name_start,
    parse_int_or,
    StrMap,
    slice_str,
    sort_strings,
    split_lines,
    starts_with,
    trim,
    try_parse_int,
)


def _strip_trailing_newlines(s: String) -> String:
    var b = s.as_bytes()
    var hi = len(b)
    while hi > 0 and b[hi - 1] == 10:
        hi -= 1
    return slice_str(s, 0, hi)


def _find_matching_paren(raw: String, content_start: Int) -> Int:
    """Index of the ')' matching a '$(' whose body starts at content_start."""
    var b = raw.as_bytes()
    var depth = 1
    var in_sq = False
    var in_dq = False
    var i = content_start
    while i < len(b):
        var c = b[i]
        if in_sq:
            if c == 39:
                in_sq = False
            i += 1
            continue
        if in_dq:
            if c == 92 and i + 1 < len(b):
                i += 2
                continue
            if c == 34:
                in_dq = False
            elif c == 36 and i + 1 < len(b) and b[i + 1] == 40:
                depth += 1
                i += 2
                continue
            i += 1
            continue
        if c == 39:
            in_sq = True
        elif c == 34:
            in_dq = True
        elif c == 40:
            depth += 1
        elif c == 41:
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return len(b)


def _find_arith_end(raw: String, content_start: Int) -> Int:
    """Index of the first ')' of the closing '))' for $((...))."""
    var b = raw.as_bytes()
    var depth = 0
    var i = content_start
    while i + 1 < len(b):
        var c = b[i]
        if c == 40:
            depth += 1
        elif c == 41:
            if depth == 0 and b[i + 1] == 41:
                return i
            if depth > 0:
                depth -= 1
        i += 1
    return len(b)


def _join_params(state: ShellState) -> String:
    var out = String()
    for k in range(len(state.params)):
        if k > 0:
            out += chr_of(32)
        out += state.params[k]
    return out^


def _special_var(state: ShellState, c: UInt8) -> Tuple[Bool, String]:
    if c == 63:
        return (True, String(state.last_exit))
    if c == 35:
        return (True, String(len(state.params)))
    if c == 36:
        return (True, "1")
    if c == 48:
        return (True, "bash")
    if c == 64 or c == 42:
        return (True, _join_params(state))
    if c == 45 or c == 33:
        return (True, String())
    if is_digit_byte(c):
        var idx = Int(c) - 48
        if idx >= 1 and idx <= len(state.params):
            return (True, state.params[idx - 1])
        return (True, String())
    return (False, String())


def _lookup_var(mut state: ShellState, name: String) -> Tuple[Bool, String]:
    if name.byte_length() == 1:
        var sp = _special_var(state, name.as_bytes()[0])
        if sp[0]:
            return sp
    if state.env.has(name):
        return (True, state.env.get(name))
    if state.nounset:
        state.expand_error = name + ": unbound variable"
    return (False, String())


def _expand_default_word(mut state: ShellState, word: String) -> String:
    var fs = expand_word(state, word)
    var out = String()
    for k in range(len(fs)):
        if k > 0:
            out += " "
        out += fs[k]
    return out^


def _remove_prefix(value: String, pat: String, longest: Bool) -> String:
    var n = value.byte_length()
    var i = 0
    if longest:
        i = n
        while i >= 0:
            if _glob_match_ext(pat, slice_str(value, 0, i)):
                return slice_str(value, i, n)
            i -= 1
    else:
        while i <= n:
            if _glob_match_ext(pat, slice_str(value, 0, i)):
                return slice_str(value, i, n)
            i += 1
    return value


def _remove_suffix(value: String, pat: String, longest: Bool) -> String:
    var n = value.byte_length()
    var i = n
    if longest:
        while i >= 0:
            if _glob_match_ext(pat, slice_str(value, i, n)):
                return slice_str(value, 0, i)
            i -= 1
    else:
        while i >= 0:
            if _glob_match_ext(pat, slice_str(value, i, n)):
                return slice_str(value, 0, i)
            i -= 1
    return value


def _positional(state: ShellState, name: String) -> Tuple[Bool, String]:
    var idx = parse_int_or(name, 0)
    if idx == 0:
        return (True, "bash")
    if idx >= 1 and idx <= len(state.params):
        return (True, state.params[idx - 1])
    return (True, String())


def _expand_arith_dollars(mut state: ShellState, expr: String) -> String:
    """Expand $-constructs inside $((...)) before arithmetic evaluation
    (bash expands $1/$VAR there; bare names are left for the arith parser)."""
    var out = String()
    var b = expr.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 36:
            var ex = _expand_dollar(state, expr, i)
            out += ex[0]
            i += ex[1]
            continue
        out += chr_of(b[i])
        i += 1
    return out^


def _expand_braced(mut state: ShellState, inner: String) -> String:
    """Expand the inside of ${...} (without the braces)."""
    var b = inner.as_bytes()
    if len(b) == 0:
        return String()
    if b[0] == 35 and len(b) > 1 and is_name_start(b[1]):
        var nm = slice_str(inner, 1, len(b))
        return String(state.env.get(nm).byte_length())
    var i = 0
    if (
        is_digit_byte(b[0])
        or b[0] == 63
        or b[0] == 35
        or b[0] == 36
        or b[0] == 64
        or b[0] == 42
        or b[0] == 45
    ):
        i = 1
    else:
        while i < len(b) and is_name_char(b[i]):
            i += 1
    if i == 0:
        i = 1
    var name = slice_str(inner, 0, i)
    var rest = slice_str(inner, i, len(b))
    var special = _special_var(state, b[0]) if i == 1 or is_digit_byte(b[0]) else (
        False,
        String(),
    )
    var is_set = special[0] or state.env.has(name)
    var value = special[1] if special[0] else state.env.get(name)
    if rest.byte_length() == 0:
        if not is_set and state.nounset and not special[0]:
            state.expand_error = name + ": unbound variable"
        return value
    var rb = rest.as_bytes()
    var word = slice_str(rest, 2, rest.byte_length())
    var op2 = slice_str(rest, 0, 2) if rest.byte_length() >= 2 else rest
    if op2 == ":-":
        return value if is_set and value.byte_length() > 0 else _expand_default_word(
            state, word
        )
    if op2 == ":=":
        if is_set and value.byte_length() > 0:
            return value
        var v = _expand_default_word(state, word)
        state.env.set(name, v)
        return v
    if op2 == ":+":
        return (
            _expand_default_word(state, word) if is_set
            and value.byte_length() > 0 else String()
        )
    if op2 == ":?":
        if is_set and value.byte_length() > 0:
            return value
        state.expand_error = (
            name
            + ": "
            + (
                _expand_default_word(state, word) if word.byte_length()
                > 0 else "parameter null or not set"
            )
        )
        return String()
    if rb[0] == 45:
        return value if is_set else _expand_default_word(
            state, slice_str(rest, 1, rest.byte_length())
        )
    if rb[0] == 61:
        if is_set:
            return value
        var v2 = _expand_default_word(state, slice_str(rest, 1, rest.byte_length()))
        state.env.set(name, v2)
        return v2
    if rb[0] == 43:
        return _expand_default_word(
            state, slice_str(rest, 1, rest.byte_length())
        ) if is_set else String()
    if rb[0] == 63:
        if is_set:
            return value
        state.expand_error = name + ": parameter null or not set"
        return String()
    if starts_with(rest, "%%"):
        return _remove_suffix(
            value,
            _expand_default_word(state, slice_str(rest, 2, rest.byte_length())),
            True,
        )
    if rb[0] == 37:
        return _remove_suffix(
            value,
            _expand_default_word(state, slice_str(rest, 1, rest.byte_length())),
            False,
        )
    if starts_with(rest, "##"):
        return _remove_prefix(
            value,
            _expand_default_word(state, slice_str(rest, 2, rest.byte_length())),
            True,
        )
    if rb[0] == 35:
        if is_set and state.nounset:
            pass
        return _remove_prefix(
            value,
            _expand_default_word(state, slice_str(rest, 1, rest.byte_length())),
            False,
        )
    if rb[0] == 47:
        state.expand_error = "unsupported expansion: ${" + inner + "}"
        return String()
    state.expand_error = "unsupported expansion: ${" + inner + "}"
    return String()


def _expand_dollar(mut state: ShellState, raw: String, i: Int) -> Tuple[String, Int]:
    """Expand a $-construct at byte i. Returns (value, bytes consumed)."""
    var b = raw.as_bytes()
    var n = len(b)
    if i + 1 >= n:
        return ("$", 1)
    var nc = b[i + 1]
    if nc == 40:
        if i + 2 < n and b[i + 2] == 40:
            var end = _find_arith_end(raw, i + 3)
            var expr = slice_str(raw, i + 3, end)
            var expanded_expr = _expand_arith_dollars(state, expr)
            return (String(eval_arith_inplace(expanded_expr, state.env)), end + 2 - i)
        var end2 = _find_matching_paren(raw, i + 2)
        var body = slice_str(raw, i + 2, end2)
        var sub = state.copy()
        var r = exec_script(sub, body)
        state.last_exit = r.exit_code
        var consumed = end2 + 1 - i if end2 < n else n - i
        return (_strip_trailing_newlines(r.stdout), consumed)
    if nc == 123:
        var j = i + 2
        while j < n and b[j] != 125:
            j += 1
        var inner = slice_str(raw, i + 2, j)
        return (_expand_braced(state, inner), (j + 1 - i) if j < n else n - i)
    if is_name_start(nc):
        var j = i + 1
        while j < n and is_name_char(b[j]):
            j += 1
        var name = slice_str(raw, i + 1, j)
        var look = _lookup_var(state, name)
        return (look[1], j - i)
    var sp = _special_var(state, nc)
    if sp[0]:
        return (sp[1], 2)
    return ("$", 1)


def _glob_expand(state: ShellState, field: String) -> List[String]:
    var has_slash = False
    for ch in field.as_bytes():
        if ch == 47:
            has_slash = True
    var out = List[String]()
    if not has_slash:
        for nm in state.fs.list_dir(state.cwd):
            if _glob_match_ext(field, nm):
                out.append(nm)
        return out^
    var pat_abs = normalize_path(state.cwd, field)
    for cand in state.fs.paths_under("/"):
        if _glob_match_ext(pat_abs, cand):
            if starts_with(field, "/"):
                out.append(cand)
            else:
                var prefix = state.cwd + "/"
                if starts_with(cand, prefix):
                    out.append(
                        slice_str(cand, prefix.byte_length(), cand.byte_length())
                    )
                else:
                    out.append(cand)
    sort_strings(out)
    return out^


def expand_word(mut state: ShellState, raw: String) -> List[String]:
    """Expand one raw word token into fields (splitting + glob applied)."""
    var b = raw.as_bytes()
    var n = len(b)
    var out = List[String]()
    var out_glob = List[Bool]()
    var cur = String()
    var active = False
    var cur_glob = False
    var i = 0
    while i < n:
        var c = b[i]
        if c == 39:
            active = True
            i += 1
            var start = i
            while i < n and b[i] != 39:
                i += 1
            if i >= n:
                state.expand_error = "syntax error: unterminated single quote"
            cur += slice_str(raw, start, i)
            if i < n:
                i += 1
            continue
        if c == 34:
            active = True
            i += 1
            while i < n and b[i] != 34:
                var dc = b[i]
                if (
                    dc == 92
                    and i + 1 < n
                    and (
                        b[i + 1] == 36
                        or b[i + 1] == 96
                        or b[i + 1] == 34
                        or b[i + 1] == 92
                    )
                ):
                    cur += chr_of(b[i + 1])
                    i += 2
                    continue
                if dc == 92 and i + 1 < n and b[i + 1] == 10:
                    i += 2
                    continue
                if dc == 36:
                    var ex = _expand_dollar(state, raw, i)
                    cur += ex[0]
                    i += ex[1]
                    continue
                cur += chr_of(dc)
                i += 1
            if i >= n:
                state.expand_error = "syntax error: unterminated double quote"
            elif b[i] == 34:
                i += 1
            continue
        if c == 92:
            active = True
            if i + 1 < n:
                cur += chr_of(b[i + 1])
                i += 2
            else:
                cur += chr_of(92)
                i += 1
            continue
        if c == 36:
            var ex2 = _expand_dollar(state, raw, i)
            i += ex2[1]
            for ch in ex2[0].as_bytes():
                if ch == 32 or ch == 9 or ch == 10 or ch == 13:
                    if active:
                        out.append(cur)
                        out_glob.append(cur_glob)
                        cur = String()
                        cur_glob = False
                        active = False
                else:
                    active = True
                    cur += chr_of(ch)
                    if ch == 42 or ch == 63 or ch == 91:
                        cur_glob = True
            continue
        if c == 126 and i == 0 and not active:
            var home = state.env.get("HOME", "/home/user")
            var nxt_ok = i + 1 >= n or b[i + 1] == 47
            if nxt_ok:
                cur += home
                active = True
                i += 1
                continue
        active = True
        cur += chr_of(c)
        if c == 42 or c == 63 or c == 91:
            cur_glob = True
        i += 1
    if active:
        out.append(cur)
        out_glob.append(cur_glob)
    var result = List[String]()
    for k in range(len(out)):
        if out_glob[k]:
            var matches = _glob_expand(state, out[k])
            if len(matches) > 0:
                for m in matches:
                    result.append(m)
            else:
                result.append(out[k])
        else:
            result.append(out[k])
    return result^


def expand_word_nosplit(mut state: ShellState, raw: String) -> String:
    var fs = expand_word(state, raw)
    var out = String()
    for k in range(len(fs)):
        if k > 0:
            out += " "
        out += fs[k]
    return out^


# --- Builtins ---------------------------------------------------------------


def _unescape(s: String) -> String:
    var out = String()
    var b = s.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 92 and i + 1 < len(b):
            var c = b[i + 1]
            if c == 110:
                out += chr_of(10)
            elif c == 116:
                out += chr_of(9)
            elif c == 114:
                out += chr_of(13)
            elif c == 92:
                out += chr_of(92)
            elif c == 48:
                pass
            else:
                out += chr_of(92)
                out += chr_of(c)
            i += 2
            continue
        out += chr_of(b[i])
        i += 1
    return out^


def _is_identifier(s: String) -> Bool:
    var b = s.as_bytes()
    if len(b) == 0 or not is_name_start(b[0]):
        return False
    for c in b:
        if not is_name_char(c):
            return False
    return True


def _split_assignment(word: String) -> Tuple[String, String]:
    var idx = word.find("=").or_else(-1)
    return (slice_str(word, 0, idx), slice_str(word, idx + 1, word.byte_length()))


def _eval_test(mut state: ShellState, args: List[String]) -> Int:
    if len(args) > 0 and args[0] == "!":
        var rest = List[String]()
        for k in range(1, len(args)):
            rest.append(args[k])
        var r = _eval_test(state, rest)
        return 1 - r if r < 2 else 2
    if len(args) == 0:
        return 1
    if len(args) == 1:
        return 0 if args[0].byte_length() > 0 else 1
    if len(args) == 2:
        var op = args[0]
        var v = args[1]
        var p = normalize_path(state.cwd, v)
        if op == "-e":
            return 0 if state.fs.exists(p) else 1
        if op == "-f":
            return 0 if state.fs.is_file(p) else 1
        if op == "-d":
            return 0 if state.fs.has_dir(p) else 1
        if op == "-z":
            return 0 if v.byte_length() == 0 else 1
        if op == "-n":
            return 0 if v.byte_length() > 0 else 1
        if op == "-s":
            return (
                0 if state.fs.is_file(p)
                and state.fs.read_file(p).byte_length() > 0 else 1
            )
        if op == "-r" or op == "-w" or op == "-x":
            return 0 if state.fs.exists(p) else 1
        return 2
    if len(args) == 3:
        var a = args[0]
        var op = args[1]
        var bb = args[2]
        if op == "=" or op == "==":
            return 0 if a == bb else 1
        if op == "!=":
            return 0 if a != bb else 1
        if op == "-a" or op == "-o":
            var la = List[String]()
            la.append(a^)
            var lft = _eval_test(state, la)
            var lb = List[String]()
            lb.append(bb^)
            var rgt = _eval_test(state, lb)
            if op == "-a":
                return 0 if lft == 0 and rgt == 0 else 1
            return 0 if lft == 0 or rgt == 0 else 1
        var ia = try_parse_int(a)
        var ib = try_parse_int(bb)
        if (
            op == "-eq"
            or op == "-ne"
            or op == "-lt"
            or op == "-le"
            or op == "-gt"
            or op == "-ge"
        ):
            if not ia[0] or not ib[0]:
                return 2
            if op == "-eq":
                return 0 if ia[1] == ib[1] else 1
            if op == "-ne":
                return 0 if ia[1] != ib[1] else 1
            if op == "-lt":
                return 0 if ia[1] < ib[1] else 1
            if op == "-le":
                return 0 if ia[1] <= ib[1] else 1
            if op == "-gt":
                return 0 if ia[1] > ib[1] else 1
            return 0 if ia[1] >= ib[1] else 1
        return 2
    # -a / -o combinators at top level: split on the first, recurse.
    for k in range(len(args)):
        if args[k] == "-a" or args[k] == "-o":
            var left = List[String]()
            for j in range(k):
                left.append(args[j])
            var right = List[String]()
            for j in range(k + 1, len(args)):
                right.append(args[j])
            var l2 = _eval_test(state, left)
            var r2 = _eval_test(state, right)
            if l2 == 2 or r2 == 2:
                return 2
            if args[k] == "-a":
                return 0 if l2 == 0 and r2 == 0 else 1
            return 0 if l2 == 0 or r2 == 0 else 1
    return 2


def _run_builtin(
    mut state: ShellState, argv: List[String], stdin: String
) -> ExecResult:
    var name = argv[0]
    var args = List[String]()
    for k in range(1, len(argv)):
        args.append(argv[k])
    if name == "echo":
        var newline = True
        var escapes = False
        var i = 0
        while i < len(args):
            var a = args[i]
            if a == "-n":
                newline = False
                i += 1
            elif a == "-e":
                escapes = True
                i += 1
            elif a == "-E":
                escapes = False
                i += 1
            elif starts_with(a, "-") and a.byte_length() > 1 and a.byte_length() < 5:
                var okf = True
                for ch in slice_str(a, 1, a.byte_length()).as_bytes():
                    if ch == 110:
                        newline = False
                    elif ch == 101:
                        escapes = True
                    elif ch == 69:
                        escapes = False
                    else:
                        okf = False
                if okf:
                    i += 1
                else:
                    break
            else:
                break
        var out = String()
        for k in range(i, len(args)):
            if k > i:
                out += " "
            out += _unescape(args[k]) if escapes else args[k]
        if newline:
            out += "\n"
        return ok(out)
    if name == "pwd":
        return ok(state.cwd + "\n")
    if name == "true" or name == ":":
        return ok(String())
    if name == "false":
        return ExecResult(String(), String(), 1)
    if name == "cd":
        var target = state.env.get("HOME", "/home/user")
        var print_dir = False
        if len(args) > 0:
            if args[0] == "-":
                if state.prev_dir.byte_length() == 0:
                    return ExecResult(String(), "bash: cd: OLDPWD not set\n", 1)
                target = state.prev_dir
                print_dir = True
            elif args[0] == "--" and len(args) > 1:
                target = args[1]
            else:
                target = args[0]
        if len(args) > 1 and args[0] != "--":
            return ExecResult(String(), "bash: cd: too many arguments\n", 1)
        var p = normalize_path(state.cwd, target)
        if not state.fs.has_dir(p):
            var why = "No such file or directory" if not state.fs.exists(
                p
            ) else "Not a directory"
            return ExecResult(String(), "bash: cd: " + target + ": " + why + "\n", 1)
        state.prev_dir = state.cwd
        state.cwd = p
        state.env.set("OLDPWD", state.prev_dir)
        state.env.set("PWD", p)
        return ok(p + "\n" if print_dir else String())
    if name == "export":
        if len(args) == 0:
            var out = String()
            for k in range(state.env.size()):
                out += (
                    "declare -x " + state.env.keys[k] + '="' + state.env.vals[k] + '"\n'
                )
            return ok(out)
        var err = String()
        var code = 0
        for a in args:
            if a.find("=").or_else(-1) >= 0:
                var kv = _split_assignment(a)
                if not _is_identifier(kv[0]):
                    err += "bash: export: `" + kv[0] + "': not a valid identifier\n"
                    code = 1
                else:
                    state.env.set(kv[0], kv[1])
            elif _is_identifier(a):
                if not state.env.has(a):
                    state.env.set(a, String())
            else:
                err += "bash: export: `" + a + "': not a valid identifier\n"
                code = 1
        return ExecResult(String(), err, code)
    if name == "unset":
        var err2 = String()
        var code2 = 0
        for a in args:
            if starts_with(a, "-"):
                continue
            state.env.remove(a)
        return ExecResult(String(), err2, code2)
    if name == "alias":
        if len(args) == 0:
            var out = String()
            for k in range(state.aliases.size()):
                out += (
                    "alias "
                    + state.aliases.keys[k]
                    + "='"
                    + state.aliases.vals[k]
                    + "'\n"
                )
            return ok(out)
        var err3 = String()
        var code3 = 0
        for a in args:
            var eq = a.find("=").or_else(-1)
            if eq >= 0:
                state.aliases.set(
                    slice_str(a, 0, eq), slice_str(a, eq + 1, a.byte_length())
                )
            elif state.aliases.has(a):
                return ok("alias " + a + "='" + state.aliases.get(a) + "'\n")
            else:
                err3 += "bash: alias: " + a + ": not found\n"
                code3 = 1
        return ExecResult(String(), err3, code3)
    if name == "unalias":
        var err4 = String()
        var code4 = 0
        for a in args:
            if a == "-a":
                state.aliases = StrMap()
            elif state.aliases.has(a):
                state.aliases.remove(a)
            else:
                err4 += "bash: unalias: " + a + ": not found\n"
                code4 = 1
        return ExecResult(String(), err4, code4)
    if name == "test":
        var rc = _eval_test(state, args)
        return ExecResult(
            String(), "bash: test: " + String(rc) + "\n" if rc == 2 else String(), rc
        )
    if name == "[":
        if len(args) == 0 or args[len(args) - 1] != "]":
            return ExecResult(String(), "bash: [: missing ']'\n", 2)
        var inner = List[String]()
        for k in range(len(args) - 1):
            inner.append(args[k])
        var rc2 = _eval_test(state, inner)
        return ExecResult(
            String(), "bash: [: syntax error\n" if rc2 == 2 else String(), rc2
        )
    if name == "exit":
        var code = state.last_exit
        if len(args) > 0:
            var parsed = try_parse_int(args[0])
            if not parsed[0]:
                state.exiting = True
                return ExecResult(
                    String(),
                    "bash: exit: " + args[0] + ": numeric argument required\n",
                    255,
                )
            code = parsed[1]
        code = ((code % 256) + 256) % 256
        state.exiting = True
        return ExecResult(String(), String(), code)
    if name == "set":
        return _builtin_set(state, args)
    if name == "break" or name == "continue":
        var levels = 1
        if len(args) > 0:
            var parsed = try_parse_int(args[0])
            if parsed[0]:
                levels = parsed[1]
        if state.loop_depth <= 0:
            return ExecResult(
                String(),
                "bash: " + name + ": only meaningful in a for/while/until loop\n",
                1,
            )
        if levels < 1:
            levels = 1
        if name == "break":
            state.break_levels = levels
        else:
            state.continue_levels = levels
        return ok(String())
    if name == "return":
        if state.call_depth <= 0:
            return ExecResult(
                String(),
                "bash: return: can only `return' from a function or sourced script\n",
                1,
            )
        var rcode = state.last_exit
        if len(args) > 0:
            var parsed2 = try_parse_int(args[0])
            if not parsed2[0]:
                return ExecResult(
                    String(),
                    "bash: return: " + args[0] + ": numeric argument required\n",
                    2,
                )
            rcode = parsed2[1]
        state.returning = True
        return ExecResult(String(), String(), ((rcode % 256) + 256) % 256)
    if name == "eval":
        var joined = String()
        for k in range(len(args)):
            if k > 0:
                joined += " "
            joined += args[k]
        return exec_script(state, joined)
    if name == "printf":
        return run_external(state, name, args, stdin)
    return ExecResult(String(), "bash: " + name + ": command not found\n", 127)


def _builtin_set(mut state: ShellState, args: List[String]) -> ExecResult:
    if len(args) == 0:
        var out = String()
        for k in range(state.env.size()):
            out += state.env.keys[k] + "=" + state.env.vals[k] + "\n"
        return ok(out)
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-o" and i + 1 < len(args):
            _set_o(state, args[i + 1], True)
            i += 2
            continue
        if a == "+o" and i + 1 < len(args):
            _set_o(state, args[i + 1], False)
            i += 2
            continue
        if a == "--":
            break
        if starts_with(a, "-") and a.byte_length() > 1:
            for ch in slice_str(a, 1, a.byte_length()).as_bytes():
                _set_flag(state, ch, True)
            i += 1
            continue
        if starts_with(a, "+") and a.byte_length() > 1:
            for ch in slice_str(a, 1, a.byte_length()).as_bytes():
                _set_flag(state, ch, False)
            i += 1
            continue
        # `set NAME=value` style not supported; ignore positional params.
        i += 1
    if state.expand_error.byte_length() > 0:
        var msg = state.expand_error
        state.expand_error = String()
        return ExecResult(String(), "bash: " + msg + "\n", 2)
    return ok(String())


def _set_flag(mut state: ShellState, ch: UInt8, on: Bool):
    if ch == 101:
        state.errexit = on
    elif ch == 117:
        state.nounset = on
    elif ch == 120:
        state.xtrace = on
    elif (
        ch == 97
        or ch == 98
        or ch == 99
        or ch == 102
        or ch == 104
        or ch == 110
        or ch == 118
    ):
        pass
    else:
        state.expand_error = "set: unsupported option: -" + chr_of(ch)


def _set_o(mut state: ShellState, opt: String, on: Bool):
    if opt == "errexit":
        state.errexit = on
    elif opt == "nounset":
        state.nounset = on
    elif opt == "pipefail":
        state.pipefail = on
    elif opt == "xtrace":
        state.xtrace = on
    else:
        state.expand_error = "set: unsupported option: " + opt


# --- Executor ---------------------------------------------------------------


def _is_builtin(name: String) -> Bool:
    return (
        name == "echo"
        or name == "cd"
        or name == "pwd"
        or name == "export"
        or name == "unset"
        or name == "alias"
        or name == "unalias"
        or name == "test"
        or name == "["
        or name == "true"
        or name == "false"
        or name == ":"
        or name == "exit"
        or name == "set"
        or name == "eval"
        or name == "printf"
        or name == "break"
        or name == "continue"
        or name == "return"
    )


def _expand_error_result(mut state: ShellState) -> Bool:
    return state.expand_error.byte_length() > 0


def _expand_heredoc(mut state: ShellState, body: String) -> String:
    var out = String()
    var b = body.as_bytes()
    var i = 0
    while i < len(b):
        var c = b[i]
        if c == 92 and i + 1 < len(b):
            var nc = b[i + 1]
            if nc == 36 or nc == 96 or nc == 92:
                out += chr_of(nc)
                i += 2
                continue
            if nc == 10:
                i += 2
                continue
        if c == 36:
            var ex = _expand_dollar(state, body, i)
            out += ex[0]
            i += ex[1]
            continue
        out += chr_of(c)
        i += 1
    return out^


def _strip_tab_lines(s: String) -> String:
    var out = String()
    var b = s.as_bytes()
    var i = 0
    var at_start = True
    while i < len(b):
        if at_start and b[i] == 9:
            i += 1
            continue
        at_start = b[i] == 10
        out += chr_of(b[i])
        i += 1
    return out^


def _exec_compound_simple(
    mut state: ShellState, cmd: SimpleCommand, stdin: String
) -> ExecResult:
    var eff_stdin = stdin
    for r in cmd.redirects:
        if r.op == "<<" or r.op == "<<-":
            var content = _expand_heredoc(state, r.body) if r.expand else r.body.copy()
            if _expand_error_result(state):
                return _fail_expand(state)
            eff_stdin = _strip_tab_lines(content) if r.op == "<<-" else content^
            continue
        if r.op == "<<<":
            var hs = expand_word_nosplit(state, r.target)
            if _expand_error_result(state):
                return _fail_expand(state)
            eff_stdin = hs + chr_of(10)
            continue
        if r.op == "<":
            var target = expand_word_nosplit(state, r.target)
            if _expand_error_result(state):
                return _fail_expand(state)
            var pth = normalize_path(state.cwd, target)
            if not state.fs.is_file(pth):
                return ExecResult(
                    String(), "bash: " + target + ": No such file or directory\n", 1
                )
            eff_stdin = state.fs.read_file(pth)
    var result = _exec_compound(state, cmd, eff_stdin)
    state.last_exit = result.exit_code
    return _apply_output_redirects(state, cmd, result)


def _exec_simple(
    mut state: ShellState, cmd: SimpleCommand, stdin: String
) -> ExecResult:
    if cmd.compound.byte_length() > 0:
        return _exec_compound_simple(state, cmd, stdin)
    var argv = List[String]()
    # Alias expansion on the raw first word (before other expansion).
    var alias_words = List[String]()
    if len(cmd.argv) > 0:
        var raw0 = cmd.argv[0]
        if state.aliases.has(raw0):
            var aval = state.aliases.get(raw0)
            for fw in _fields_of(aval):
                if fw == raw0:
                    continue
                alias_words.append(expand_word_nosplit(state, fw))
                if _expand_error_result(state):
                    return _fail_expand(state)
    for w in alias_words:
        if w.byte_length() > 0:
            argv.append(w)
    var start_idx = 0
    if len(alias_words) > 0:
        pass
    else:
        start_idx = 0
    for k in range(start_idx, len(cmd.argv)):
        if k == 0 and len(alias_words) > 0:
            continue
        var ex = expand_word(state, cmd.argv[k])
        if _expand_error_result(state):
            return _fail_expand(state)
        for f in ex:
            argv.append(f)
    # Assignment prefixes.
    var saved_names = List[String]()
    var saved_had = List[Bool]()
    var saved_vals = List[String]()
    for a in cmd.assigns:
        var kv = _split_assignment(a)
        var val = expand_word_nosplit(state, kv[1])
        if _expand_error_result(state):
            return _fail_expand(state)
        saved_names.append(kv[0])
        if state.env.has(kv[0]):
            saved_had.append(True)
            saved_vals.append(state.env.get(kv[0]))
        else:
            saved_had.append(False)
            saved_vals.append(String())
        state.env.set(kv[0], val)
    # Input redirections.
    var eff_stdin = stdin
    for r in cmd.redirects:
        if r.op == "<<" or r.op == "<<-":
            var content2 = _expand_heredoc(state, r.body) if r.expand else r.body.copy()
            if _expand_error_result(state):
                _restore_assigns(state, saved_names, saved_had, saved_vals)
                return _fail_expand(state)
            eff_stdin = _strip_tab_lines(content2) if r.op == "<<-" else content2^
            continue
        if r.op == "<<<":
            var hs2 = expand_word_nosplit(state, r.target)
            if _expand_error_result(state):
                _restore_assigns(state, saved_names, saved_had, saved_vals)
                return _fail_expand(state)
            eff_stdin = hs2 + chr_of(10)
            continue
        if r.op == "<":
            var target = expand_word_nosplit(state, r.target)
            if _expand_error_result(state):
                _restore_assigns(state, saved_names, saved_had, saved_vals)
                return _fail_expand(state)
            var p = normalize_path(state.cwd, target)
            if not state.fs.is_file(p):
                _restore_assigns(state, saved_names, saved_had, saved_vals)
                return ExecResult(
                    String(),
                    "bash: " + target + ": No such file or directory\n",
                    1,
                )
            eff_stdin = state.fs.read_file(p)
    var result: ExecResult
    if len(argv) == 0:
        result = ok(String())
    else:
        if state.xtrace:
            var trace = "+"
            for a in argv:
                trace += " " + a
            result = ExecResult(String(), trace + "\n", 0)
            var inner = _dispatch(state, argv, eff_stdin)
            result.stdout = inner.stdout
            result.stderr = trace + "\n" + inner.stderr
            result.exit_code = inner.exit_code
        else:
            result = _dispatch(state, argv, eff_stdin)
        if len(cmd.assigns) == 0 or len(argv) > 0:
            _restore_assigns(state, saved_names, saved_had, saved_vals)
        state.last_exit = result.exit_code
    if len(argv) == 0:
        state.last_exit = result.exit_code
    return _apply_output_redirects(state, cmd, result)


def _fail_expand(mut state: ShellState) -> ExecResult:
    var msg = state.expand_error
    state.expand_error = String()
    return ExecResult(String(), "bash: " + msg + "\n", 1)


def _restore_assigns(
    mut state: ShellState,
    names: List[String],
    had: List[Bool],
    vals: List[String],
):
    for k in range(len(names)):
        if had[k]:
            state.env.set(names[k], vals[k])
        else:
            state.env.remove(names[k])


def _dispatch(mut state: ShellState, argv: List[String], stdin: String) -> ExecResult:
    var name = argv[0]
    # Strip a leading path's directory for builtin lookup (e.g. /bin/echo
    # is external in real bash; keep it simple: exact name only).
    var fargs = List[String]()
    for k in range(1, len(argv)):
        fargs.append(argv[k])
    var fidx = _find_func(state, name)
    if fidx >= 0:
        return _call_function(state, name, fidx, fargs, stdin)
    if _is_builtin(name):
        return _run_builtin(state, argv, stdin)
    return run_external(state, name, fargs, stdin)


def _apply_output_redirects(
    mut state: ShellState, cmd: SimpleCommand, result: ExecResult
) -> ExecResult:
    var out_file = String()
    var out_append = False
    var err_file = String()
    var err_append = False
    var err_to_out = False
    var out_to_err = False
    var both_file = String()
    var both_append = False
    for r0 in cmd.redirects:
        var r = r0.copy()
        if r.op == "<" or r.op == "<<" or r.op == "<<-" or r.op == "<<<":
            continue
        var target = expand_word_nosplit(state, r.target)
        if _expand_error_result(state):
            var f = _fail_expand(state)
            return ExecResult(result.stdout, f.stderr, 1)
        if r.op == "&>":
            both_file = target
            continue
        if r.op == ">&":
            if r.fd == 2 and target == "1":
                err_to_out = True
            elif r.fd == 1 and target == "2":
                out_to_err = True
            elif target == "1" or target == "2":
                pass
            else:
                both_file = target
            continue
        if r.op == ">" or r.op == ">>":
            if r.fd == 2:
                err_file = target
                err_append = r.op == ">>"
            else:
                out_file = target
                out_append = r.op == ">>"
            continue
        state.expand_error = "unsupported redirect: " + r.op
    var stdout_final = result.stdout
    var stderr_final = result.stderr
    if err_to_out:
        stdout_final = result.stdout + result.stderr
        stderr_final = String()
    if out_to_err:
        stderr_final = result.stderr + result.stdout
        stdout_final = String()
    if both_file.byte_length() > 0:
        var content = stdout_final + stderr_final
        var p = normalize_path(state.cwd, both_file)
        var wrote = state.fs.append_file(
            p, content
        ) if both_append else state.fs.write_file(p, content)
        if not wrote:
            return ExecResult(String(), "bash: " + both_file + ": Is a directory\n", 1)
        return ExecResult(String(), String(), result.exit_code)
    if out_file.byte_length() > 0:
        var p2 = normalize_path(state.cwd, out_file)
        var wrote2 = state.fs.append_file(
            p2, stdout_final
        ) if out_append else state.fs.write_file(p2, stdout_final)
        if not wrote2:
            return ExecResult(String(), "bash: " + out_file + ": Is a directory\n", 1)
        stdout_final = String()
    if err_file.byte_length() > 0:
        var p3 = normalize_path(state.cwd, err_file)
        var wrote3 = state.fs.append_file(
            p3, stderr_final
        ) if err_append else state.fs.write_file(p3, stderr_final)
        if not wrote3:
            return ExecResult(String(), "bash: " + err_file + ": Is a directory\n", 1)
        stderr_final = String()
    return ExecResult(stdout_final, stderr_final, result.exit_code)


def _split_chars(s: String, delim: UInt8) -> List[String]:
    var out = List[String]()
    var cur = String()
    for ch in s.as_bytes():
        if ch == delim:
            out.append(cur)
            cur = String()
        else:
            cur += chr_of(ch)
    out.append(cur)
    return out^


def _fields_of(s: String) -> List[String]:
    var out = List[String]()
    var cur = String()
    var active = False
    for ch in s.as_bytes():
        if ch == 32 or ch == 9 or ch == 10:
            if active:
                out.append(cur)
                cur = String()
                active = False
        else:
            active = True
            cur += chr_of(ch)
    if active:
        out.append(cur)
    return out^


def _exec_pipeline(mut state: ShellState, pipe: Pipeline, stdin: String) -> ExecResult:
    var cur_stdin = stdin
    var stderr_acc = String()
    var codes = List[Int]()
    for cmd in pipe.commands:
        var r = _exec_simple(state, cmd.copy(), cur_stdin)
        if _expand_error_result(state):
            var f = _fail_expand(state)
            stderr_acc += f.stderr
            codes.append(1)
            cur_stdin = String()
            break
        stderr_acc += r.stderr
        codes.append(r.exit_code)
        cur_stdin = r.stdout
        if state.exiting:
            break
    var code = 0
    if len(codes) > 0:
        if state.pipefail:
            code = codes[len(codes) - 1]
            var k = len(codes) - 1
            while k >= 0:
                if codes[k] != 0:
                    code = codes[k]
                    break
                k -= 1
        else:
            code = codes[len(codes) - 1]
    if pipe.negated:
        code = 0 if code != 0 else 1
    return ExecResult(cur_stdin, stderr_acc, code)


def _exec_andor(mut state: ShellState, item: AndOr) -> Tuple[ExecResult, Bool]:
    """Returns (result, errexit_applies)."""
    var stdout_acc = String()
    var stderr_acc = String()
    var code = 0
    var last_idx = -1
    for idx in range(len(item.pipes)):
        if idx == 0:
            var r0 = _exec_pipeline(state, item.pipes[0], String())
            stdout_acc += r0.stdout
            stderr_acc += r0.stderr
            code = r0.exit_code
            last_idx = 0
            continue
        var op = item.ops[idx - 1] if idx - 1 < len(item.ops) else String("&&")
        var should_run = False
        if op == "&&" and code == 0:
            should_run = True
        if op == "||" and code != 0:
            should_run = True
        if should_run:
            var r = _exec_pipeline(state, item.pipes[idx], String())
            stdout_acc += r.stdout
            stderr_acc += r.stderr
            code = r.exit_code
            last_idx = idx
    var applies = last_idx == len(item.pipes) - 1 and not item.pipes[last_idx].negated
    return (ExecResult(stdout_acc, stderr_acc, code), applies)


def _find_func(state: ShellState, name: String) -> Int:
    for k in range(len(state.func_names)):
        if state.func_names[k] == name:
            return k
    return -1


def _call_function(
    mut state: ShellState,
    name: String,
    fidx: Int,
    args: List[String],
    stdin: String,
) -> ExecResult:
    var _ = stdin
    if state.call_depth >= 100:
        return ExecResult(String(), "bash: function call depth exceeded (100)\n", 1)
    var body = state.func_bodies[fidx].copy()
    var saved_params = state.params.copy()
    var had_funcname = state.env.has("FUNCNAME")
    var saved_funcname = state.env.get("FUNCNAME")
    var saved_returning = state.returning
    state.params = args.copy()
    state.env.set("FUNCNAME", name)
    state.call_depth += 1
    state.returning = False
    var result = _exec_script_obj(state, body)
    state.call_depth -= 1
    state.returning = saved_returning
    state.params = saved_params^
    if had_funcname:
        state.env.set("FUNCNAME", saved_funcname)
    else:
        state.env.remove("FUNCNAME")
    return result^


def _exec_condition(mut state: ShellState, cond: Script) -> ExecResult:
    var saved = state.in_condition
    state.in_condition = True
    var r = _exec_script_obj(state, cond)
    state.in_condition = saved
    return r^


def _loop_signal(mut state: ShellState) -> Int:
    """0 none, 1 break here, 2 continue here, 3 propagate break, 4 propagate
    continue, 5 returning/exiting stop."""
    if state.returning or state.exiting:
        return 5
    if state.break_levels > 1:
        state.break_levels -= 1
        return 3
    if state.break_levels == 1:
        state.break_levels = 0
        return 1
    if state.continue_levels > 1:
        state.continue_levels -= 1
        return 4
    if state.continue_levels == 1:
        state.continue_levels = 0
        return 2
    return 0


def _eval_arith_str(mut state: ShellState, expr: String) -> Int:
    var expanded = _expand_arith_dollars(state, expr)
    if _expand_error_result(state):
        return 0
    return eval_arith_inplace(expanded, state.env)


def _exec_compound(
    mut state: ShellState, cmd: SimpleCommand, stdin: String
) -> ExecResult:
    var _ = stdin
    if cmd.compound == "if":
        var cond_r = _exec_condition(state, cmd.cond)
        if cond_r.exit_code == 0:
            var br = _exec_script_obj(state, cmd.body)
            return ExecResult(
                cond_r.stdout + br.stdout, cond_r.stderr + br.stderr, br.exit_code
            )
        if len(cmd.else_body.items) > 0:
            var er = _exec_script_obj(state, cmd.else_body)
            return ExecResult(
                cond_r.stdout + er.stdout, cond_r.stderr + er.stderr, er.exit_code
            )
        return ExecResult(cond_r.stdout, cond_r.stderr, 0)
    if cmd.compound == "for":
        if not _is_identifier(cmd.var_name):
            return ExecResult(
                String(),
                "bash: `" + cmd.var_name + "': not a valid identifier\n",
                1,
            )
        var words = List[String]()
        if cmd.has_in:
            for w in cmd.iter_words:
                var ex = expand_word(state, w)
                if _expand_error_result(state):
                    return _fail_expand(state)
                for f in ex:
                    words.append(f)
        else:
            for prm in state.params:
                words.append(prm)
        var out = String()
        var err = String()
        var code = 0
        var iterations = 0
        state.loop_depth += 1
        for val in words:
            iterations += 1
            if iterations > 10000:
                err += "bash: for loop: too many iterations (10000)\n"
                code = 1
                break
            state.env.set(cmd.var_name, val)
            var br = _exec_script_obj(state, cmd.body)
            out += br.stdout
            err += br.stderr
            code = br.exit_code
            var sig = _loop_signal(state)
            if sig == 1 or sig == 3 or sig == 4 or sig == 5:
                break
        state.loop_depth -= 1
        return ExecResult(out, err, code)
    if cmd.compound == "arith":
        var v = _eval_arith_str(state, cmd.iter_words[0])
        if _expand_error_result(state):
            return _fail_expand(state)
        return ExecResult(String(), String(), 0 if v != 0 else 1)
    if cmd.compound == "cfor":
        var init_e = cmd.iter_words[0] if len(cmd.iter_words) > 0 else String()
        var cond_e = cmd.iter_words[1] if len(cmd.iter_words) > 1 else String()
        var upd_e = cmd.iter_words[2] if len(cmd.iter_words) > 2 else String()
        if trim(init_e).byte_length() > 0:
            _ = _eval_arith_str(state, init_e)
            if _expand_error_result(state):
                return _fail_expand(state)
        var o3 = String()
        var e3 = String()
        var code3 = 0
        var it3 = 0
        state.loop_depth += 1
        while True:
            it3 += 1
            if it3 > 10000:
                e3 += "bash: for loop: too many iterations (10000)\n"
                code3 = 1
                break
            if trim(cond_e).byte_length() > 0:
                var cv = _eval_arith_str(state, cond_e)
                if _expand_error_result(state):
                    var f3 = _fail_expand(state)
                    e3 += f3.stderr
                    code3 = 1
                    break
                if cv == 0:
                    break
            var br4 = _exec_script_obj(state, cmd.body)
            o3 += br4.stdout
            e3 += br4.stderr
            code3 = br4.exit_code
            var sig3 = _loop_signal(state)
            if sig3 == 1 or sig3 == 3 or sig3 == 5:
                break
            if trim(upd_e).byte_length() > 0:
                _ = _eval_arith_str(state, upd_e)
                if _expand_error_result(state):
                    var f4 = _fail_expand(state)
                    e3 += f4.stderr
                    code3 = 1
                    break
        state.loop_depth -= 1
        return ExecResult(o3, e3, code3)
    if cmd.compound == "while" or cmd.compound == "until":
        var is_until = cmd.compound == "until"
        var out2 = String()
        var err2 = String()
        var code2 = 0
        var iters = 0
        state.loop_depth += 1
        while True:
            iters += 1
            if iters > 10000:
                err2 += "bash: " + cmd.compound + " loop: too many iterations (10000)\n"
                code2 = 1
                break
            var cond_r2 = _exec_condition(state, cmd.cond)
            out2 += cond_r2.stdout
            err2 += cond_r2.stderr
            var stop = (
                cond_r2.exit_code != 0 if not is_until else cond_r2.exit_code == 0
            )
            if stop:
                break
            if state.returning or state.exiting:
                break
            var br2 = _exec_script_obj(state, cmd.body)
            out2 += br2.stdout
            err2 += br2.stderr
            code2 = br2.exit_code
            var sig2 = _loop_signal(state)
            if sig2 == 1 or sig2 == 3 or sig2 == 4 or sig2 == 5:
                break
        state.loop_depth -= 1
        return ExecResult(out2, err2, code2)
    if cmd.compound == "subshell":
        var sub = state.copy()
        var sr = _exec_script_obj(sub, cmd.body)
        var sub_code = sr.exit_code
        if sub.break_levels > 0 or sub.continue_levels > 0:
            sub_code = 0
        state.fs = sub.fs.copy()
        state.last_exit = sub_code
        return ExecResult(sr.stdout, sr.stderr, sub_code)
    if cmd.compound == "group":
        return _exec_script_obj(state, cmd.body)
    if cmd.compound == "case":
        var word_val = expand_word_nosplit(state, cmd.var_name)
        if _expand_error_result(state):
            return _fail_expand(state)
        var cout = String()
        var cerr = String()
        var ccode = 0
        var fallthrough = False
        for idx in range(len(cmd.case_patterns)):
            var matched = fallthrough
            fallthrough = False
            if not matched:
                for alt in _split_chars(cmd.case_patterns[idx], 1):
                    var pat = expand_word_nosplit(state, alt)
                    if _expand_error_result(state):
                        return _fail_expand(state)
                    if _glob_match_ext(pat, word_val):
                        matched = True
            if matched:
                var br3 = _exec_script_obj(state, cmd.case_bodies[idx].copy())
                cout += br3.stdout
                cerr += br3.stderr
                ccode = br3.exit_code
                if (
                    state.returning
                    or state.exiting
                    or state.break_levels > 0
                    or state.continue_levels > 0
                ):
                    break
                var term = cmd.case_terms[idx]
                if term == ";;":
                    break
                if term == ";&":
                    fallthrough = True
                    continue
                if term == ";;&":
                    continue
                break
        return ExecResult(cout, cerr, ccode)
    if cmd.compound == "funcdef":
        var existing = _find_func(state, cmd.var_name)
        if existing >= 0:
            state.func_bodies[existing] = cmd.body.copy()
        else:
            state.func_names.append(cmd.var_name)
            state.func_bodies.append(cmd.body.copy())
        return ok(String())
    return ExecResult(String(), "bash: " + cmd.compound + ": command not found\n", 127)


def _exec_script_obj(mut state: ShellState, script: Script) -> ExecResult:
    """Execute a parsed Script (conditions, loops, function bodies)."""
    var result = ExecResult(String(), String(), 0)
    for item in script.items:
        if state.exiting or state.returning:
            break
        if state.break_levels > 0 or state.continue_levels > 0:
            break
        var r = _exec_andor(state, item.copy())
        result.stdout += r[0].stdout
        result.stderr += r[0].stderr
        result.exit_code = r[0].exit_code
        state.last_exit = r[0].exit_code
        if _expand_error_result(state):
            var f = _fail_expand(state)
            result.stderr += f.stderr
            result.exit_code = 1
            state.last_exit = 1
            state.exiting = True
            break
        if state.errexit and not state.in_condition and r[1] and r[0].exit_code != 0:
            state.exiting = True
            break
    return result^


def exec_script(mut state: ShellState, src: String) -> ExecResult:
    """Execute a bash script against `state`. Public entry point."""
    var toks = tokenize(src)
    var script = parse_script(toks^)
    if script.error.byte_length() > 0:
        return ExecResult(String(), "bash: " + script.error + "\n", 2)
    return _exec_script_obj(state, script)


def exec(mut state: ShellState, src: String) -> ExecResult:
    """Alias for exec_script matching the upstream `exec` naming."""
    return exec_script(state, src)
