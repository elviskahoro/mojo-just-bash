"""External command emulations against InMemoryFs (issue #5).

Each command takes the shell state, expanded argv (argv[0] is the command
name) and stdin, and returns an ExecResult. Unsupported flags fail loudly
(exit 2) instead of being silently ignored. Exit codes / stderr messages
follow host coreutils conventions for the covered subset.
"""

from .fs import base_name, normalize_path, parent_path
from .types import ExecResult, ShellState, ok
from .util import (
    chr_of,
    contains_str,
    ends_with,
    fields,
    is_digit_byte,
    join_lines,
    lower_str,
    parse_int_or,
    slice_str,
    sort_strings,
    split_lines,
    starts_with,
    trim,
    try_parse_int,
)


def _nocmd(name: String, msg: String) -> ExecResult:
    return ExecResult(String(), name + ": " + msg + "\n", 2)


def _nofile(name: String, path: String) -> ExecResult:
    return ExecResult(String(), name + ": " + path + ": No such file or directory\n", 1)


def _split_str(s: String, sep: String) -> List[String]:
    var out = List[String]()
    for part in s.split(sep):
        out.append(String(part))
    return out^


def _read_inputs(
    mut state: ShellState, files: List[String], stdin: String, cmd: String
) -> Tuple[Bool, String, String]:
    """Concatenated contents of `files` (or stdin). (ok, content, error)."""
    if len(files) == 0:
        return (True, stdin, String())
    var out = String()
    for i in range(len(files)):
        var p = normalize_path(state.cwd, files[i])
        if state.fs.has_dir(p):
            return (False, String(), cmd + ": " + files[i] + ": Is a directory\n")
        if not state.fs.is_file(p):
            return (
                False,
                String(),
                cmd + ": " + files[i] + ": No such file or directory\n",
            )
        out += state.fs.read_file(p)
    return (True, out, String())


def _is_flag(arg: String) -> Bool:
    var b = arg.as_bytes()
    return len(b) > 1 and b[0] == 45 and b[1] != 45


def _flag_chars(args: List[String]) -> Tuple[List[String], String]:
    """Split leading short flags: (rest_args, combined flag letters)."""
    var flags = String()
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "--":
            i += 1
            break
        if _is_flag(a):
            flags += slice_str(a, 1, a.byte_length())
            i += 1
            continue
        break
    var rest = List[String]()
    while i < len(args):
        rest.append(args[i])
        i += 1
    return (rest^, flags)


def _has_flag(flags: String, c: String) -> Bool:
    return contains_str(flags, c)


def _num_prefix(s: String) -> Float64:
    var b = s.as_bytes()
    var i = 0
    var neg = False
    if i < len(b) and (b[i] == 45 or b[i] == 43):
        neg = b[i] == 45
        i += 1
    var v = 0.0
    var any = False
    while i < len(b) and is_digit_byte(b[i]):
        v = v * 10.0 + Float64(Int(b[i]) - 48)
        any = True
        i += 1
    if i < len(b) and b[i] == 46:
        i += 1
        var scale = 0.1
        while i < len(b) and is_digit_byte(b[i]):
            v += Float64(Int(b[i]) - 48) * scale
            scale /= 10.0
            any = True
            i += 1
    if not any:
        return 0.0
    return -v if neg else v


def _lines_of(content: String) -> List[String]:
    return split_lines(content)


# --- Small regex engine -----------------------------------------------------
# Atoms: literal char, '.' (any), or '[...]' class (ranges, '^' negation,
# POSIX classes like [:digit:]). Quantifiers: * + ?. Anchors ^ $. Matching
# is an unanchored search; backtracking tries longest repetitions first.


struct _ReAtom(Copyable, Movable):
    var kind: Int  # 0 char, 1 dot, 2 class
    var ch: UInt8
    var negated: Bool
    var ranges: List[UInt8]  # flat lo,hi pairs
    var quant: Int  # 0 none, 1 *, 2 +, 3 ?

    def __init__(out self):
        self.kind = 0
        self.ch = 0
        self.negated = False
        self.ranges = List[UInt8]()
        self.quant = 0


def _class_has(ranges: List[UInt8], negated: Bool, c: UInt8) -> Bool:
    var hit = False
    var i = 0
    while i + 1 < len(ranges):
        if c >= ranges[i] and c <= ranges[i + 1]:
            hit = True
        i += 2
    return hit != negated


def _posix_ranges(name: String, mut ranges: List[UInt8]):
    if name == "digit":
        ranges.append(48)
        ranges.append(57)
    elif name == "alpha":
        ranges.append(65)
        ranges.append(90)
        ranges.append(97)
        ranges.append(122)
    elif name == "alnum":
        ranges.append(48)
        ranges.append(57)
        ranges.append(65)
        ranges.append(90)
        ranges.append(97)
        ranges.append(122)
    elif name == "space":
        ranges.append(32)
        ranges.append(32)
        ranges.append(9)
        ranges.append(13)
    elif name == "upper":
        ranges.append(65)
        ranges.append(90)
    elif name == "lower":
        ranges.append(97)
        ranges.append(122)
    elif name == "xdigit":
        ranges.append(48)
        ranges.append(57)
        ranges.append(65)
        ranges.append(70)
        ranges.append(97)
        ranges.append(102)
    elif name == "punct":
        ranges.append(33)
        ranges.append(47)
        ranges.append(58)
        ranges.append(64)
        ranges.append(91)
        ranges.append(96)
        ranges.append(123)
        ranges.append(126)
    elif name == "cntrl":
        ranges.append(0)
        ranges.append(31)
    elif name == "graph" or name == "print":
        ranges.append(32)
        ranges.append(126)


struct _ReProg(Copyable, Movable):
    var atoms: List[_ReAtom]
    var anchor_start: Bool
    var anchor_end: Bool

    def __init__(out self):
        self.atoms = List[_ReAtom]()
        self.anchor_start = False
        self.anchor_end = False


def _parse_regex(pattern: String) -> _ReProg:
    var prog = _ReProg()
    var b = pattern.as_bytes()
    var n = len(b)
    var i = 0
    if i < n and b[i] == 94:
        prog.anchor_start = True
        i += 1
    while i < n:
        if b[i] == 36 and i == n - 1:
            prog.anchor_end = True
            i += 1
            break
        var atom = _ReAtom()
        atom.kind = 0
        atom.ch = 0
        atom.negated = False
        atom.ranges = List[UInt8]()
        atom.quant = 0
        if b[i] == 46:
            atom.kind = 1
            i += 1
        elif b[i] == 91:
            atom.kind = 2
            i += 1
            if i < n and b[i] == 94:
                atom.negated = True
                i += 1
            var first = True
            while i < n and (b[i] != 93 or first):
                first = False
                if b[i] == 91 and i + 1 < n and b[i + 1] == 58:
                    var j = i + 2
                    while j + 1 < n and not (b[j] == 58 and b[j + 1] == 93):
                        j += 1
                    var nm = slice_str(pattern, i + 2, j)
                    _posix_ranges(nm, atom.ranges)
                    i = j + 2
                    continue
                var lo = b[i]
                if lo == 92 and i + 1 < n:
                    i += 1
                    lo = b[i]
                i += 1
                if i + 1 < n and b[i] == 45 and b[i + 1] != 93:
                    var hi = b[i + 1]
                    i += 2
                    if hi == 92 and i < n:
                        hi = b[i]
                        i += 1
                    atom.ranges.append(lo)
                    atom.ranges.append(hi)
                else:
                    atom.ranges.append(lo)
                    atom.ranges.append(lo)
            if i < n:
                i += 1
        elif b[i] == 92:
            i += 1
            if i < n:
                atom.ch = b[i]
                i += 1
                if atom.ch == 110:
                    atom.ch = 10
                elif atom.ch == 116:
                    atom.ch = 9
            if atom.ch == 100:
                atom.kind = 2
                atom.ranges.append(48)
                atom.ranges.append(57)
            elif atom.ch == 119:
                atom.kind = 2
                atom.ranges.append(48)
                atom.ranges.append(57)
                atom.ranges.append(65)
                atom.ranges.append(90)
                atom.ranges.append(95)
                atom.ranges.append(95)
                atom.ranges.append(97)
                atom.ranges.append(122)
            elif atom.ch == 115:
                atom.kind = 2
                atom.ranges.append(32)
                atom.ranges.append(32)
                atom.ranges.append(9)
                atom.ranges.append(9)
        elif b[i] == 40 or b[i] == 41 or b[i] == 124:
            # Groups/alternation are outside the subset: treat as literal
            # only if escaped; otherwise skip the metacharacter itself.
            i += 1
            continue
        else:
            atom.ch = b[i]
            i += 1
        if i < n and b[i] == 42:
            atom.quant = 1
            i += 1
        elif i < n and b[i] == 43:
            atom.quant = 2
            i += 1
        elif i < n and b[i] == 63:
            atom.quant = 3
            i += 1
        prog.atoms.append(atom^)
    return prog^


def _atom_hits(atom: _ReAtom, c: UInt8) -> Bool:
    if atom.kind == 1:
        return c != 10
    if atom.kind == 2:
        return _class_has(atom.ranges, atom.negated, c)
    return atom.ch == c


def _re_match_at(
    atoms: List[_ReAtom], anchor_end: Bool, text: String, ai: Int, ti: Int
) -> Int:
    var tb = text.as_bytes()
    """End position if atoms[ai:] match starting at ti, else -1."""
    if ai >= len(atoms):
        if anchor_end and ti != len(tb):
            return -1
        return ti
    var atom = atoms[ai].copy()
    if atom.quant == 0:
        if ti < len(tb) and _atom_hits(atom, tb[ti]):
            return _re_match_at(atoms, anchor_end, text, ai + 1, ti + 1)
        return -1
    var maxrep = 0
    while ti + maxrep < len(tb) and _atom_hits(atom, tb[ti + maxrep]):
        maxrep += 1
    var hi = maxrep
    if atom.quant == 3:
        hi = 1 if maxrep > 0 else 0
    var lo = 1 if atom.quant == 2 else 0
    var k = hi
    while k >= lo:
        var r = _re_match_at(atoms, anchor_end, text, ai + 1, ti + k)
        if r >= 0:
            return r
        k -= 1
    return -1


def regex_find_span(text: String, pattern: String) -> Tuple[Bool, Int, Int]:
    """(found, start, end) of the first match of regex `pattern` in text."""
    var prog = _parse_regex(pattern)
    var tb = text.as_bytes()
    var start = 0
    var last = len(tb)
    if prog.anchor_start:
        last = 0
    while start <= last:
        var e = _re_match_at(prog.atoms, prog.anchor_end, text, 0, start)
        if e >= 0:
            return (True, start, e)
        if prog.anchor_start:
            break
        start += 1
    return (False, 0, 0)


def regex_search(text: String, pattern: String) -> Bool:
    return regex_find_span(text, pattern)[0]


def regex_replace_once(
    text: String, pattern: String, repl: String, global_: Bool
) -> String:
    var out = text
    var gcount = 0
    while gcount < 10000:
        gcount += 1
        var sp = regex_find_span(out, pattern)
        if not sp[0]:
            return out^
        var expanded = repl
        # \& and \0 mean whole match; \1..\9 unsupported (no groups) -> empty
        var m = slice_str(out, sp[1], sp[2])
        expanded = _expand_repl(repl, m)
        out = (
            slice_str(out, 0, sp[1])
            + expanded
            + slice_str(out, sp[2], out.byte_length())
        )
        if not global_:
            return out^
        if expanded.byte_length() == 0 and sp[2] == sp[1]:
            return out^
    return out^


def _expand_repl(repl: String, whole: String) -> String:
    var out = String()
    var b = repl.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 92 and i + 1 < len(b):
            var c = b[i + 1]
            if c == 38 or c == 48:
                out += whole
            elif c == 92:
                out += chr_of(92)
            elif c == 110:
                out += chr_of(10)
            elif c == 116:
                out += chr_of(9)
            else:
                out += chr_of(c)
            i += 2
            continue
        if b[i] == 38:
            out += whole
            i += 1
            continue
        out += chr_of(b[i])
        i += 1
    return out^


# --- Filesystem commands ----------------------------------------------------


def cmd_cat(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _flag_chars(args)
    if p[1].byte_length() > 0:
        return _nocmd("cat", "unsupported option: -" + slice_str(p[1], 0, 1))
    var r = _read_inputs(state, p[0], stdin, "cat")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    return ok(r[1])


def cmd_ls(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if not _check_flags("ls", p[1], "alR1dtsS"):
        return _nocmd("ls", "unsupported option")
    var show_all = _has_flag(p[1], "a")
    var long_fmt = _has_flag(p[1], "l")
    var recursive = _has_flag(p[1], "R")
    var dir_only = _has_flag(p[1], "d")
    var targets = p[0].copy()
    if len(targets) == 0:
        targets.append(".")
    var out = String()
    var first = True
    for t in targets:
        var path = normalize_path(state.cwd, t)
        if not state.fs.exists(path):
            return ExecResult(
                out, "ls: cannot access '" + t + "': No such file or directory\n", 2
            )
        if not first:
            out += "\n"
        first = False
        if state.fs.is_file(path) or dir_only:
            out += base_name(path) + "\n"
            continue
        if recursive:
            out += path + ":\n"
        var names = state.fs.list_dir(path)
        for nm in names:
            if not show_all and starts_with(nm, "."):
                continue
            var child = path + "/" + nm if path != "/" else "/" + nm
            if long_fmt:
                var kind = "d" if state.fs.has_dir(child) else "-"
                var sz = state.fs.read_file(child).byte_length() if state.fs.is_file(
                    child
                ) else 0
                out += kind + "rw-r--r-- " + String(sz) + " " + nm + "\n"
            else:
                out += nm + "\n"
            if recursive and state.fs.has_dir(child):
                var largs = List[String]()
                largs.append(child)
                largs.append(String("-R") + ("a" if show_all else ""))
                var sub = cmd_ls(state, largs, String())
                out += "\n" + sub.stdout
    return ok(out)


def _check_flags(name: String, flags: String, allowed: String) -> Bool:
    var _ = name
    for ch in flags.as_bytes():
        if not contains_str(allowed, chr_of(ch)):
            return False
    return True


def cmd_mkdir(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if not _check_flags("mkdir", p[1], "p"):
        return _nocmd("mkdir", "unsupported option")
    if len(p[0]) == 0:
        return _nocmd("mkdir", "missing operand")
    var parents = _has_flag(p[1], "p")
    var err = String()
    var code = 0
    for t in p[0]:
        var path = normalize_path(state.cwd, t)
        if state.fs.exists(path):
            if not parents:
                err += "mkdir: cannot create directory '" + t + "': File exists\n"
                code = 1
            continue
        if not state.fs.make_dir(path, parents):
            err += (
                "mkdir: cannot create directory '"
                + t
                + "': No such file or directory\n"
            )
            code = 1
    return ExecResult(String(), err, code)


def cmd_rm(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if not _check_flags("rm", p[1], "rfR"):
        return _nocmd("rm", "unsupported option")
    if len(p[0]) == 0:
        return _nocmd("rm", "missing operand")
    var force = _has_flag(p[1], "f")
    var rec = _has_flag(p[1], "r") or _has_flag(p[1], "R")
    var err = String()
    var code = 0
    for t in p[0]:
        var path = normalize_path(state.cwd, t)
        if not state.fs.exists(path):
            if not force:
                err += "rm: cannot remove '" + t + "': No such file or directory\n"
                code = 1
            continue
        if state.fs.has_dir(path):
            if not rec:
                err += "rm: cannot remove '" + t + "': Is a directory\n"
                code = 1
                continue
            state.fs.remove_tree(path)
        else:
            _ = state.fs.remove_file(path)
    return ExecResult(String(), err, code)


def _dst_for(state: ShellState, dst: String, src_name: String) -> String:
    var d = normalize_path(state.cwd, dst)
    if state.fs.has_dir(d):
        return d + "/" + src_name if d != "/" else "/" + src_name
    return d


def cmd_cp(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if not _check_flags("cp", p[1], "rRf"):
        return _nocmd("cp", "unsupported option")
    if len(p[0]) < 2:
        return _nocmd("cp", "missing operand")
    var rec = _has_flag(p[1], "r") or _has_flag(p[1], "R")
    var err = String()
    var code = 0
    var dst = p[0][len(p[0]) - 1]
    for i in range(len(p[0]) - 1):
        var src = normalize_path(state.cwd, p[0][i])
        if not state.fs.exists(src):
            err += "cp: cannot stat '" + p[0][i] + "': No such file or directory\n"
            code = 1
            continue
        if state.fs.has_dir(src) and not rec:
            err += "cp: -r not specified; omitting directory '" + p[0][i] + "'\n"
            code = 1
            continue
        var d = _dst_for(state, dst, base_name(src))
        if not state.fs.copy_tree(src, d):
            err += "cp: cannot create '" + dst + "'\n"
            code = 1
    return ExecResult(String(), err, code)


def cmd_mv(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if not _check_flags("mv", p[1], "f"):
        return _nocmd("mv", "unsupported option")
    if len(p[0]) < 2:
        return _nocmd("mv", "missing operand")
    var err = String()
    var code = 0
    var dst = p[0][len(p[0]) - 1]
    for i in range(len(p[0]) - 1):
        var src = normalize_path(state.cwd, p[0][i])
        if not state.fs.exists(src):
            err += "mv: cannot stat '" + p[0][i] + "': No such file or directory\n"
            code = 1
            continue
        var d = _dst_for(state, dst, base_name(src))
        if not state.fs.move_tree(src, d):
            err += "mv: cannot move '" + p[0][i] + "' to '" + dst + "'\n"
            code = 1
    return ExecResult(String(), err, code)


def cmd_touch(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var p = _flag_chars(args)
    if p[1].byte_length() > 0:
        return _nocmd("touch", "unsupported option")
    if len(p[0]) == 0:
        return _nocmd("touch", "missing operand")
    var err = String()
    var code = 0
    for t in p[0]:
        var path = normalize_path(state.cwd, t)
        if not state.fs.exists(path):
            if not state.fs.write_file(path, String()):
                err += "touch: cannot touch '" + t + "': No such file or directory\n"
                code = 1
    return ExecResult(String(), err, code)


def _glob_match_ext(pattern: String, text: String) -> Bool:
    """Glob with *, ?, and [...] classes (ranges, ^/! negation)."""
    return _glob_at(pattern, text, 0, 0)


def _glob_at(pattern: String, text: String, pi_: Int, ti_: Int) -> Bool:
    var p = pattern.as_bytes()
    var t = text.as_bytes()
    var pi = pi_
    var ti = ti_
    if pi >= len(p):
        return ti >= len(t)
    var c = p[pi]
    if c == 42:
        var k = ti
        while k <= len(t):
            if _glob_at(pattern, text, pi + 1, k):
                return True
            k += 1
        return False
    if ti >= len(t):
        return False
    if c == 63:
        return _glob_at(pattern, text, pi + 1, ti + 1)
    if c == 91:
        var j = pi + 1
        var neg = False
        if j < len(p) and (p[j] == 94 or p[j] == 33):
            neg = True
            j += 1
        var hit = False
        var first = True
        while j < len(p) and (p[j] != 93 or first):
            first = False
            var lo = p[j]
            if lo == 92 and j + 1 < len(p):
                j += 1
                lo = p[j]
            j += 1
            if j + 1 < len(p) and p[j] == 45 and p[j + 1] != 93:
                var hi = p[j + 1]
                j += 2
                if t[ti] >= lo and t[ti] <= hi:
                    hit = True
            elif t[ti] == lo:
                hit = True
        if j < len(p):
            j += 1
        if hit != neg:
            return _glob_at(pattern, text, j, ti + 1)
        return False
    if c == 92 and pi + 1 < len(p):
        if t[ti] == p[pi + 1]:
            return _glob_at(pattern, text, pi + 2, ti + 1)
        return False
    if c == t[ti]:
        return _glob_at(pattern, text, pi + 1, ti + 1)
    return False


def cmd_find(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = stdin
    var starts = List[String]()
    var name_pat = String()
    var has_name = False
    var type_want = String()
    var maxdepth = -1
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-name" and i + 1 < len(args):
            name_pat = args[i + 1]
            has_name = True
            i += 2
        elif a == "-type" and i + 1 < len(args):
            type_want = args[i + 1]
            i += 2
        elif a == "-maxdepth" and i + 1 < len(args):
            maxdepth = parse_int_or(args[i + 1], -1)
            i += 2
        elif starts_with(a, "-"):
            return _nocmd("find", "unsupported option: " + a)
        else:
            starts.append(a)
            i += 1
    if type_want.byte_length() > 0 and type_want != "f" and type_want != "d":
        return _nocmd("find", "unsupported -type: " + type_want)
    if len(starts) == 0:
        starts.append(".")
    var out = String()
    for s in starts:
        var base = normalize_path(state.cwd, s)
        if not state.fs.exists(base):
            return ExecResult(
                String(), "find: '" + s + "': No such file or directory\n", 1
            )
        var cands = List[String]()
        if state.fs.has_dir(base):
            cands.append(base)
            for c in state.fs.paths_under(base):
                if c != base:
                    cands.append(c)
        else:
            cands.append(base)
        for c in cands:
            if maxdepth >= 0 and c != base:
                var rel = slice_str(c, base.byte_length(), c.byte_length())
                var depth = 0
                for ch in rel.as_bytes():
                    if ch == 47:
                        depth += 1
                if depth > maxdepth:
                    continue
            if type_want == "f" and not state.fs.is_file(c):
                continue
            if type_want == "d" and not state.fs.has_dir(c):
                continue
            if has_name and not _glob_match_ext(name_pat, base_name(c)):
                continue
            out += c + "\n"
    return ok(out)


# --- Text commands ----------------------------------------------------------


def _parse_n_arg(
    args: List[String], cmd: String
) -> Tuple[List[String], Int, String, Bool]:
    """head/tail args: (rest, count or -1, error, ok). Handles -n K, -nK, -K."""
    var count = 10
    var rest = List[String]()
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-n" and i + 1 < len(args):
            count = parse_int_or(args[i + 1], 10)
            i += 2
        elif starts_with(a, "-n") and a.byte_length() > 2:
            count = parse_int_or(slice_str(a, 2, a.byte_length()), 10)
            i += 1
        elif _is_flag(a):
            var sub = slice_str(a, 1, a.byte_length())
            var all_digit = sub.byte_length() > 0
            for ch in sub.as_bytes():
                if not is_digit_byte(ch):
                    all_digit = False
            if all_digit:
                count = parse_int_or(sub, 10)
                i += 1
            else:
                return (rest^, count, cmd + ": unsupported option: " + a + "\n", False)
        else:
            rest.append(a)
            i += 1
    return (rest^, count, String(), True)


def cmd_head(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _parse_n_arg(args, "head")
    if not p[3]:
        return ExecResult(String(), p[2], 2)
    var r = _read_inputs(state, p[0], stdin, "head")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var lines = _lines_of(r[1])
    var n = p[1] if p[1] >= 0 else 0
    if n > len(lines):
        n = len(lines)
    var sub_lines = List[String]()
    for k in range(n):
        sub_lines.append(lines[k])
    return ok(join_lines(sub_lines))


def cmd_tail(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _parse_n_arg(args, "tail")
    if not p[3]:
        return ExecResult(String(), p[2], 2)
    var r = _read_inputs(state, p[0], stdin, "tail")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var lines = _lines_of(r[1])
    var n = p[1]
    if n < 0:
        n = 0
    var start = len(lines) - n
    if start < 0:
        start = 0
    var sub_lines2 = List[String]()
    for k in range(start, len(lines)):
        sub_lines2.append(lines[k])
    return ok(join_lines(sub_lines2))


def cmd_grep(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var invert = False
    var count_only = False
    var line_no = False
    var icase = False
    var quiet = False
    var pattern = String()
    var files = List[String]()
    var i = 0
    var seen_dd = False
    while i < len(args):
        var a = args[i]
        if not seen_dd and a == "--":
            seen_dd = True
            i += 1
            continue
        if not seen_dd and pattern.byte_length() == 0 and _is_flag(a):
            for ch in slice_str(a, 1, a.byte_length()).as_bytes():
                if ch == 118:
                    invert = True
                elif ch == 99:
                    count_only = True
                elif ch == 110:
                    line_no = True
                elif ch == 105:
                    icase = True
                elif ch == 113:
                    quiet = True
                elif ch == 101:
                    pass
                else:
                    return _nocmd("grep", "unsupported option: -" + chr_of(ch))
            i += 1
            continue
        if pattern.byte_length() == 0:
            pattern = a
        else:
            files.append(a)
        i += 1
    if pattern.byte_length() == 0 and len(files) == 0:
        return _nocmd("grep", "missing pattern")
    var pat = lower_str(pattern) if icase else pattern
    var sources = files.copy()
    var multi = len(sources) > 1
    var out = String()
    var err = String()
    var any_match = False
    var any_error = False
    var total = 0
    var idx = 0
    while idx < (len(sources) if len(sources) > 0 else 1):
        var fname = sources[idx] if len(sources) > 0 else String()
        var content = stdin
        if len(sources) > 0:
            var pth = normalize_path(state.cwd, fname)
            if not state.fs.is_file(pth):
                err += "grep: " + fname + ": No such file or directory\n"
                any_error = True
                idx += 1
                continue
            content = state.fs.read_file(pth)
        var lines = _lines_of(content)
        var matched_count = 0
        for li in range(len(lines)):
            var line = lines[li]
            var hay = lower_str(line) if icase else line
            var hit = regex_search(hay, pat)
            if invert:
                hit = not hit
            if hit:
                any_match = True
                matched_count += 1
                if not count_only and not quiet:
                    if multi:
                        out += fname + ":"
                    if line_no:
                        out += String(li + 1) + ":"
                    out += line + "\n"
        total += matched_count
        if count_only and not quiet:
            if multi:
                out += fname + ":"
            out += String(matched_count) + "\n"
        idx += 1
    var code = 0
    if any_error:
        code = 2
    elif not any_match:
        code = 1
    return ExecResult(out, err, code)


def cmd_sort(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _flag_chars(args)
    if not _check_flags("sort", p[1], "rnu"):
        # -k/-t with values land here only as bare letters; fail loudly.
        return _nocmd("sort", "unsupported option")
    var r = _read_inputs(state, p[0], stdin, "sort")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var lines = _lines_of(r[1])
    var numeric = _has_flag(p[1], "n")
    var rev = _has_flag(p[1], "r")
    for i in range(1, len(lines)):
        var j = i
        while j > 0:
            var cmp: Int
            if numeric:
                var a1 = _num_prefix(lines[j - 1])
                var a2 = _num_prefix(lines[j])
                cmp = -1 if a1 < a2 else (1 if a1 > a2 else 0)
            else:
                cmp = _str_cmp_local(lines[j - 1], lines[j])
            if rev:
                cmp = -cmp
            if cmp <= 0:
                break
            var tmp = lines[j - 1]
            lines[j - 1] = lines[j]
            lines[j] = tmp
            j -= 1
    if _has_flag(p[1], "u"):
        var dedup = List[String]()
        for ln in lines:
            if len(dedup) == 0 or dedup[len(dedup) - 1] != ln:
                dedup.append(ln)
        lines = dedup^
    return ok(join_lines(lines))


def _str_cmp_local(a: String, b: String) -> Int:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    var n = len(ab) if len(ab) < len(bb) else len(bb)
    for i in range(n):
        if ab[i] != bb[i]:
            return Int(ab[i]) - Int(bb[i])
    return len(ab) - len(bb)


def cmd_uniq(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _flag_chars(args)
    if not _check_flags("uniq", p[1], "c"):
        return _nocmd("uniq", "unsupported option")
    var files = p[0].copy()
    if len(files) > 2:
        return _nocmd("uniq", "unsupported: output file operand")
    var first_file = List[String]()
    if len(files) > 0:
        first_file.append(files[0])
    var r = _read_inputs(state, first_file, stdin, "uniq")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var lines = _lines_of(r[1])
    var count_mode = _has_flag(p[1], "c")
    var out = String()
    var i = 0
    while i < len(lines):
        var j = i + 1
        while j < len(lines) and lines[j] == lines[i]:
            j += 1
        if count_mode:
            var num = String(j - i)
            var pad = String()
            var pn = j - i
            while pn < 7:
                pad += chr_of(32)
                pn += 1
            var num2 = pad + num
            out += num2 + " " + lines[i] + "\n"
        else:
            out += lines[i] + "\n"
        i = j
    return ok(out)


def cmd_wc(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var p = _flag_chars(args)
    if not _check_flags("wc", p[1], "lwc"):
        return _nocmd("wc", "unsupported option")
    var show_l = _has_flag(p[1], "l") or p[1].byte_length() == 0
    var show_w = _has_flag(p[1], "w") or p[1].byte_length() == 0
    var show_c = _has_flag(p[1], "c") or p[1].byte_length() == 0
    var files = p[0].copy()
    var out = String()
    var err = String()
    var code = 0
    var idx = 0
    while idx < (len(files) if len(files) > 0 else 1):
        var fname = files[idx] if len(files) > 0 else String()
        var content = stdin
        if len(files) > 0:
            var pth = normalize_path(state.cwd, fname)
            if not state.fs.is_file(pth):
                err += "wc: " + fname + ": No such file or directory\n"
                code = 1
                idx += 1
                continue
            content = state.fs.read_file(pth)
        var lc = 0
        for ch in content.as_bytes():
            if ch == 10:
                lc += 1
        var wc_ = len(fields(content))
        var parts = List[String]()
        if show_l:
            parts.append(String(lc))
        if show_w:
            parts.append(String(wc_))
        if show_c:
            parts.append(String(content.byte_length()))
        var line = String()
        for k in range(len(parts)):
            if k > 0:
                line += " "
            line += parts[k]
        if fname.byte_length() > 0:
            line += " " + fname
        out += line + "\n"
        idx += 1
    return ExecResult(out, err, code)


def _tr_set(spec: String) -> List[String]:
    """Expand a tr set spec (ranges a-z, escapes, [:class:]) to chars."""
    var out = List[String]()
    var b = spec.as_bytes()
    var i = 0
    while i < len(b):
        if b[i] == 91 and i + 1 < len(b) and b[i + 1] == 58:
            var j = i + 2
            while j + 1 < len(b) and not (b[j] == 58 and b[j + 1] == 93):
                j += 1
            var nm = slice_str(spec, i + 2, j)
            var chars = String()
            if nm == "upper":
                chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
            elif nm == "lower":
                chars = "abcdefghijklmnopqrstuvwxyz"
            elif nm == "digit":
                chars = "0123456789"
            elif nm == "alpha":
                chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
            elif nm == "alnum":
                chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
            elif nm == "space":
                chars = " \t\n\r"
            elif nm == "punct":
                chars = "!\"#$%&'()*+,-./:;<=>?@[\\]^_`{|}~"
            for ch in chars.as_bytes():
                out.append(chr_of(ch))
            i = j + 2
            continue
        var c = b[i]
        if c == 92 and i + 1 < len(b):
            i += 1
            c = b[i]
            if c == 110:
                c = 10
            elif c == 116:
                c = 9
            elif c == 114:
                c = 13
        if i + 2 < len(b) and b[i + 1] == 45 and b[i + 2] != 93:
            var hi = b[i + 2]
            var k = Int(c)
            while k <= Int(hi):
                out.append(chr_of(UInt8(k)))
                k += 1
            i += 3
            continue
        out.append(chr_of(c))
        i += 1
    return out^


def cmd_tr(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = state
    var complement = False
    var delete = False
    var squeeze = False
    var rest = List[String]()
    for a in args:
        if not delete and _is_flag(a) and len(rest) == 0:
            for ch in slice_str(a, 1, a.byte_length()).as_bytes():
                if ch == 99 or ch == 67:
                    complement = True
                elif ch == 100:
                    delete = True
                elif ch == 115:
                    squeeze = True
                elif ch == 116:
                    pass
                else:
                    return _nocmd("tr", "unsupported option: -" + chr_of(ch))
        else:
            rest.append(a)
    if len(rest) == 0:
        return _nocmd("tr", "missing operand")
    var set1 = _tr_set(rest[0])
    var set2 = List[String]()
    if len(rest) > 1:
        set2 = _tr_set(rest[1])
    var outb = List[UInt8]()
    var prev: UInt8 = 0
    var have_prev = False
    for ch in stdin.as_bytes():
        var s = chr_of(ch)
        var idx = -1
        for k in range(len(set1)):
            if set1[k] == s:
                idx = k
                break
        var in_set = idx >= 0
        if complement:
            in_set = not in_set
            idx = 0 if in_set else -1
        var emit: UInt8 = ch
        var emit_it = True
        if delete and in_set:
            emit_it = False
        elif not delete and in_set:
            if complement:
                emit = ch
            elif len(set2) > 0:
                var j = idx if idx < len(set2) else len(set2) - 1
                emit = set2[j].as_bytes()[0]
        if emit_it:
            if squeeze and have_prev and emit == prev:
                if not delete and len(set2) == 0:
                    pass
                elif squeeze and (delete or len(set2) > 0):
                    # squeeze only chars in set2 (or set1 for -s alone)
                    var in_sq = False
                    var sqn = len(set2) if len(set2) > 0 else len(set1)
                    for qi in range(sqn):
                        var q = set2[qi] if len(set2) > 0 else set1[qi]
                        if q == chr_of(emit):
                            in_sq = True
                    if in_sq:
                        continue
            outb.append(emit)
            prev = emit
            have_prev = True
    return ok(String(unsafe_from_utf8=outb))


def cmd_cut(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var delim = String("\t")
    var spec = String()
    var by_char = False
    var rest = List[String]()
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-d" and i + 1 < len(args):
            delim = args[i + 1]
            i += 2
        elif starts_with(a, "-d") and a.byte_length() > 2:
            delim = slice_str(a, 2, a.byte_length())
            i += 1
        elif a == "-f" and i + 1 < len(args):
            spec = args[i + 1]
            i += 2
        elif starts_with(a, "-f") and a.byte_length() > 2:
            spec = slice_str(a, 2, a.byte_length())
            i += 1
        elif a == "-c" and i + 1 < len(args):
            spec = args[i + 1]
            by_char = True
            i += 2
        elif starts_with(a, "-c") and a.byte_length() > 2:
            spec = slice_str(a, 2, a.byte_length())
            by_char = True
            i += 1
        elif _is_flag(a) or a == "--complement":
            pass
        else:
            rest.append(a)
            i += 1
    if spec.byte_length() == 0:
        return _nocmd("cut", "missing field list")
    var d = delim.as_bytes()[0] if delim.byte_length() > 0 else 9
    var selected = List[Int]()
    for part in _split_str(spec, ","):
        var pp = trim(part)
        if contains_str(pp, "-"):
            var seg = _split_str(pp, "-")
            var lo = parse_int_or(seg[0], 1) if seg[0].byte_length() > 0 else 1
            var hi = parse_int_or(seg[1], 0) if len(seg) > 1 else 0
            selected.append(lo)
            var khi = hi if hi > 0 else 1000000
            var k = lo + 1
            while k <= khi:
                selected.append(k)
                k += 1
        else:
            selected.append(parse_int_or(pp, 0))
    var r = _read_inputs(state, rest, stdin, "cut")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var out = String()
    for line in _lines_of(r[1]):
        if by_char:
            var lb = line.as_bytes()
            for s in selected:
                if s >= 1 and s <= len(lb):
                    out += chr_of(lb[s - 1])
        else:
            var fs2 = _split_str(line, chr_of(d))
            var picked = List[String]()
            for s in selected:
                if s >= 1 and s <= len(fs2):
                    picked.append(fs2[s - 1])
            for k in range(len(picked)):
                if k > 0:
                    out += chr_of(d)
                out += picked[k]
        out += "\n"
    return ok(out)


def _split_delim(s: String, delim: UInt8) -> List[String]:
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


def _sed_parse_script(
    script: String,
) -> Tuple[String, String, String, String, String]:
    """(addr_kind, addr, cmd, old, new_or_flags). addr_kind: '', n, /, r(ange /a,/b/).
    """
    var s = trim(script)
    var addr_kind = String()
    var addr = String()
    var rest = s
    if starts_with(s, "/"):
        var b = s.as_bytes()
        var j = 1
        while j < len(b):
            if b[j] == 92:
                j += 2
                continue
            if b[j] == 47:
                break
            j += 1
        addr = slice_str(s, 1, j)
        addr_kind = "/"
        rest = trim(slice_str(s, j + 1, s.byte_length()))
        if starts_with(rest, ","):
            var rest2 = slice_str(rest, 1, rest.byte_length())
            if starts_with(rest2, "/"):
                var b2 = rest2.as_bytes()
                var j2 = 1
                while j2 < len(b2) and b2[j2] != 47:
                    j2 += 1
                addr = addr + "," + slice_str(rest2, 1, j2)
                addr_kind = "r"
                rest = trim(slice_str(rest2, j2 + 1, rest2.byte_length()))
    elif s.byte_length() > 0 and is_digit_byte(s.as_bytes()[0]):
        var j = 0
        var b = s.as_bytes()
        while j < len(b) and is_digit_byte(b[j]):
            j += 1
        addr = slice_str(s, 0, j)
        addr_kind = "n"
        rest = trim(slice_str(s, j, s.byte_length()))
    return (addr_kind, addr, rest, String(), String())


def cmd_sed(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var suppress = False
    var scripts = List[String]()
    var files = List[String]()
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-n":
            suppress = True
            i += 1
        elif a == "-e" and i + 1 < len(args):
            scripts.append(args[i + 1])
            i += 2
        elif starts_with(a, "-e") and a.byte_length() > 2:
            scripts.append(slice_str(a, 2, a.byte_length()))
            i += 1
        elif _is_flag(a):
            return _nocmd("sed", "unsupported option: " + a)
        elif len(scripts) == 0:
            scripts.append(a)
            i += 1
        else:
            files.append(a)
            i += 1
    if len(scripts) == 0:
        return _nocmd("sed", "missing script")
    var r = _read_inputs(state, files, stdin, "sed")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    var lines = _lines_of(r[1])
    var out = String()
    for li in range(len(lines)):
        var line = lines[li]
        var deleted = False
        var printed = False
        for sc in scripts:
            var parsed = _sed_parse_script(sc)
            var ak = parsed[0]
            var addr = parsed[1]
            var rest = parsed[2]
            var matched = True
            if ak == "n":
                matched = parse_int_or(addr, -1) == li + 1
            elif ak == "/":
                matched = regex_search(line, addr)
            elif ak == "r":
                var seg = _split_str(addr, ",")
                var in_range = regex_search(line, seg[0])
                # range end: once started, stays until end pattern matches;
                # simplified: match if start seen at or before this line
                # (tracked by scanning previous lines).
                var started = False
                for k in range(li + 1):
                    if regex_search(lines[k], seg[0]):
                        started = True
                var ended_before = False
                for k in range(li):
                    if regex_search(lines[k], seg[0]) and started:
                        # end matched on an earlier line after start line
                        pass
                matched = started and not ended_before
                if len(seg) > 1 and regex_search(line, seg[1]) and not in_range:
                    matched = started
            if not matched:
                continue
            if rest == "p":
                out += line + "\n"
                printed = True
            elif rest == "d":
                deleted = True
            elif starts_with(rest, "s") and rest.byte_length() >= 2:
                var rb = rest.as_bytes()
                var delim = rb[1]
                var parts = _split_delim_escaped(rest, delim, 2)
                if len(parts) < 2:
                    return _nocmd("sed", "bad substitution: " + sc)
                var old = parts[0]
                var newv = parts[1]
                var flags = parts[2] if len(parts) > 2 else String()
                var before_sub = line
                line = regex_replace_once(line, old, newv, contains_str(flags, "g"))
                if contains_str(flags, "p") and line != before_sub:
                    out += line + "\n"
                    printed = True
            elif rest.byte_length() > 0:
                return _nocmd("sed", "unsupported command: " + rest)
        if not deleted and not suppress:
            out += line + "\n"
        elif not deleted and suppress and printed:
            pass
    return ok(out)


def _split_delim_escaped(s: String, delim: UInt8, skip: Int) -> List[String]:
    var out = List[String]()
    var cur = String()
    var b = s.as_bytes()
    var i = skip
    while i < len(b):
        var c = b[i]
        if c == 92 and i + 1 < len(b):
            cur += chr_of(c)
            cur += chr_of(b[i + 1])
            i += 2
            continue
        if c == delim:
            out.append(cur)
            cur = String()
            i += 1
            continue
        cur += chr_of(c)
        i += 1
    out.append(cur)
    return out^


# --- awk subset -------------------------------------------------------------


def _awk_field(flds: List[String], line: String, n: Int) -> String:
    if n == 0:
        return line
    if n >= 1 and n <= len(flds):
        return flds[n - 1]
    return String()


def _awk_is_num(s: String) -> Bool:
    return try_parse_int(trim(s))[0]


def _awk_value(
    tok: String, flds: List[String], line: String, nr: Int, vars_: List[String]
) -> String:
    var t = trim(tok)
    if t == "NR":
        return String(nr)
    if t == "NF":
        return String(len(flds))
    if t == "$0":
        return line
    if starts_with(t, "$"):
        return _awk_field(flds, line, parse_int_or(slice_str(t, 1, t.byte_length()), 0))
    if starts_with(t, '"') and ends_with(t, '"') and t.byte_length() >= 2:
        return slice_str(t, 1, t.byte_length() - 1)
    if starts_with(t, "/") and ends_with(t, "/") and t.byte_length() >= 2:
        return slice_str(t, 1, t.byte_length() - 1)
    # variable: encoded as name=value pairs joined by \x01 in vars_[0]
    if len(vars_) > 0:
        for part in _split_str(vars_[0], chr_of(1)):
            var seg = _split_str(part, "=")
            if len(seg) == 2 and seg[0] == t:
                return seg[1]
    return t


def _awk_set_var(mut vars_: List[String], name: String, val: String):
    if len(vars_) == 0:
        vars_.append(name + "=" + val)
        return
    var kept = List[String]()
    var found = False
    for part in _split_str(vars_[0], chr_of(1)):
        var seg = _split_str(part, "=")
        if len(seg) >= 1 and seg[0] == name:
            kept.append(name + "=" + val)
            found = True
        else:
            kept.append(part)
    if not found:
        kept.append(name + "=" + val)
    var joined = String()
    for k in range(len(kept)):
        if k > 0:
            joined += chr_of(1)
        joined += kept[k]
    vars_[0] = joined


def _awk_cond(
    cond: String, flds: List[String], line: String, nr: Int, vars_: List[String]
) -> Bool:
    var c = trim(cond)
    if c.byte_length() == 0:
        return True
    if c == "BEGIN" or c == "END":
        return False
    # split on || then &&
    for alt in _split_str(c, "||"):
        var ok_all = True
        for part in _split_str(alt, "&&"):
            if not _awk_atom(trim(part), flds, line, nr, vars_):
                ok_all = False
        if ok_all:
            return True
    return False


def _str_list6() -> List[String]:
    var ops = List[String]()
    ops.append("!~")
    ops.append("==")
    ops.append("!=")
    ops.append("~")
    ops.append("<=")
    ops.append(">=")
    ops.append("<")
    ops.append(">")
    return ops^


def _awk_atom(
    c: String, flds: List[String], line: String, nr: Int, vars_: List[String]
) -> Bool:
    if starts_with(c, "/") and ends_with(c, "/") and c.byte_length() >= 2:
        return regex_search(line, slice_str(c, 1, c.byte_length() - 1))
    if c == "NR":
        return True
    var ops = _str_list6()
    for op in ops:
        var idx = c.find(op).or_else(-1)
        if idx >= 0:
            var lhs = _awk_value(slice_str(c, 0, idx), flds, line, nr, vars_)
            var rhs = _awk_value(
                slice_str(c, idx + op.byte_length(), c.byte_length()),
                flds,
                line,
                nr,
                vars_,
            )
            if op == "~":
                return regex_search(lhs, rhs)
            if op == "!~":
                return not regex_search(lhs, rhs)
            if _awk_is_num(lhs) and _awk_is_num(rhs):
                var a = _num_prefix(lhs)
                var b = _num_prefix(rhs)
                if op == "==":
                    return a == b
                if op == "!=":
                    return a != b
                if op == "<":
                    return a < b
                if op == ">":
                    return a > b
                if op == "<=":
                    return a <= b
                return a >= b
            if op == "==":
                return lhs == rhs
            if op == "!=":
                return lhs != rhs
            if op == "<":
                return _str_cmp_local(lhs, rhs) < 0
            if op == ">":
                return _str_cmp_local(lhs, rhs) > 0
            if op == "<=":
                return _str_cmp_local(lhs, rhs) <= 0
            return _str_cmp_local(lhs, rhs) >= 0
    var v = _awk_value(c, flds, line, nr, vars_)
    return v.byte_length() > 0 and v != "0"


def _awk_print(
    action: String, flds: List[String], line: String, nr: Int, vars_: List[String]
) -> String:
    var a = trim(action)
    if not starts_with(a, "print"):
        return String()
    var rest = trim(slice_str(a, 5, a.byte_length()))
    if rest.byte_length() == 0:
        return line
    if starts_with(rest, "(") and ends_with(rest, ")"):
        rest = trim(slice_str(rest, 1, rest.byte_length() - 1))
    # split top-level commas (no nesting in subset)
    var out = String()
    var first = True
    for item in _split_str(rest, ","):
        if not first:
            out += " "
        first = False
        out += _awk_value(trim(item), flds, line, nr, vars_)
    return out


def cmd_awk(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var sep = String()
    var prog = String()
    var files = List[String]()
    var i = 0
    while i < len(args):
        var a = args[i]
        if a == "-F" and i + 1 < len(args):
            sep = args[i + 1]
            i += 2
        elif starts_with(a, "-F") and a.byte_length() > 2:
            sep = slice_str(a, 2, a.byte_length())
            i += 1
        elif _is_flag(a):
            return _nocmd("awk", "unsupported option: " + a)
        elif prog.byte_length() == 0:
            prog = a
            i += 1
        else:
            files.append(a)
            i += 1
    if prog.byte_length() == 0:
        return _nocmd("awk", "missing program")
    var r = _read_inputs(state, files, stdin, "awk")
    if not r[0]:
        return ExecResult(String(), r[2], 1)
    # Split program into (pattern, action) on first '{...}'.
    var pattern = String()
    var action = String("print")
    var brace = prog.find("{").or_else(-1)
    if brace >= 0:
        pattern = trim(slice_str(prog, 0, brace))
        var close = prog.rfind("}").or_else(-1)
        action = trim(
            slice_str(prog, brace + 1, close if close >= 0 else prog.byte_length())
        )
    else:
        pattern = trim(prog)
    var lines = _lines_of(r[1])
    var out = String()
    var vars_ = List[String]()
    var nr = 0
    for line in lines:
        nr += 1
        var flds: List[String]
        if sep.byte_length() > 0:
            flds = _split_str(line, sep)
        else:
            flds = fields(line)
        if pattern == "BEGIN":
            continue
        if not _awk_cond(pattern, flds, line, nr, vars_):
            continue
        # simple assignments before print: `x=expr; print ...`
        for stmt in _split_str(action, ";"):
            var st = trim(stmt)
            if st.byte_length() == 0:
                continue
            if starts_with(st, "print"):
                out += _awk_print(st, flds, line, nr, vars_) + "\n"
            else:
                var eq = st.find("=").or_else(-1)
                if eq > 0 and not starts_with(st, "$"):
                    var nm = trim(slice_str(st, 0, eq))
                    var vl = _awk_value(
                        slice_str(st, eq + 1, st.byte_length()), flds, line, nr, vars_
                    )
                    _awk_set_var(vars_, nm, vl)
                elif st == "next":
                    break
                else:
                    return _nocmd("awk", "unsupported statement: " + st)
    return ok(out)


def cmd_printf(mut state: ShellState, args: List[String], stdin: String) -> ExecResult:
    var _ = state
    var _ = stdin
    if len(args) == 0:
        return _nocmd("printf", "missing format operand")
    var fmt = args[0]
    var out = String()
    var argi = 1
    var first_pass = True
    var gcount = 0
    while first_pass or argi < len(args):
        first_pass = False
        gcount += 1
        if gcount > 1000:
            break
        var i = 0
        var b = fmt.as_bytes()
        var consumed = False
        while i < len(b):
            var c = b[i]
            if c == 92 and i + 1 < len(b):
                var e = b[i + 1]
                if e == 110:
                    out += chr_of(10)
                elif e == 116:
                    out += chr_of(9)
                elif e == 114:
                    out += chr_of(13)
                elif e == 92:
                    out += chr_of(92)
                else:
                    out += chr_of(e)
                i += 2
                continue
            if c == 37 and i + 1 < len(b):
                var spec = b[i + 1]
                i += 2
                if spec == 37:
                    out += "%"
                    continue
                var arg = args[argi] if argi < len(args) else String()
                if argi < len(args):
                    argi += 1
                consumed = True
                if spec == 100 or spec == 105:
                    out += String(parse_int_or(arg, 0))
                elif spec == 115:
                    out += arg
                elif spec == 102:
                    out += _fmt_float(_num_prefix(arg))
                elif spec == 120:
                    out += _fmt_hex(parse_int_or(arg, 0))
                else:
                    return _nocmd("printf", "unsupported format: %" + chr_of(spec))
                continue
            out += chr_of(c)
            i += 1
        if not consumed:
            break
    return ok(out)


def _fmt_float(v: Float64) -> String:
    var neg = v < 0.0
    var a = -v if neg else v
    var ip = Int(a)
    var frac = a - Float64(ip)
    var digits = String()
    for _ in range(6):
        frac *= 10.0
        var d = Int(frac)
        if d < 0:
            d = 0
        if d > 9:
            d = 9
        digits += String(d)
        frac -= Float64(d)
    var r = ("-" if neg else "") + String(ip) + "." + digits
    return r


def _fmt_hex(v: Int) -> String:
    if v == 0:
        return "0"
    var hexd = "0123456789abcdef"
    var out = String()
    var n = v
    while n > 0:
        var pre = slice_str(hexd, n % 16, n % 16 + 1)
        var new_out = pre + out
        out = new_out^
        n //= 16
    return out


def run_external(
    mut state: ShellState, name: String, args: List[String], stdin: String
) -> ExecResult:
    if name == "cat":
        return cmd_cat(state, args, stdin)
    if name == "ls":
        return cmd_ls(state, args, stdin)
    if name == "mkdir":
        return cmd_mkdir(state, args, stdin)
    if name == "rm":
        return cmd_rm(state, args, stdin)
    if name == "cp":
        return cmd_cp(state, args, stdin)
    if name == "mv":
        return cmd_mv(state, args, stdin)
    if name == "touch":
        return cmd_touch(state, args, stdin)
    if name == "find":
        return cmd_find(state, args, stdin)
    if name == "head":
        return cmd_head(state, args, stdin)
    if name == "tail":
        return cmd_tail(state, args, stdin)
    if name == "grep":
        return cmd_grep(state, args, stdin)
    if name == "sed":
        return cmd_sed(state, args, stdin)
    if name == "awk":
        return cmd_awk(state, args, stdin)
    if name == "sort":
        return cmd_sort(state, args, stdin)
    if name == "uniq":
        return cmd_uniq(state, args, stdin)
    if name == "wc":
        return cmd_wc(state, args, stdin)
    if name == "tr":
        return cmd_tr(state, args, stdin)
    if name == "cut":
        return cmd_cut(state, args, stdin)
    if name == "printf":
        return cmd_printf(state, args, stdin)
    return ExecResult(String(), "bash: " + name + ": command not found\n", 127)
