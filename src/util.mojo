"""Small string/list helpers shared by all just_bash modules.

Everything here works on raw bytes (UInt8) so behavior is encoding-stable
for the ASCII-oriented shell syntax this port targets first. Storage is
parallel lists instead of Dict: env vars and virtual files are small, and
linear search keeps semantics obvious.
"""


def byte_at(s: String, i: Int) -> UInt8:
    return s.as_bytes()[i]


def chr_of(b: UInt8) -> String:
    return String(unsafe_from_utf8=[b])


def slice_str(s: String, var a: Int, var b: Int) -> String:
    if a < 0:
        a = 0
    var n = s.byte_length()
    if b > n:
        b = n
    if b < a:
        return String()
    return String(unsafe_from_utf8=s.as_bytes()[a:b])


def is_digit_byte(c: UInt8) -> Bool:
    return c >= 48 and c <= 57


def is_alpha_byte(c: UInt8) -> Bool:
    return (c >= 65 and c <= 90) or (c >= 97 and c <= 122)


def is_name_start(c: UInt8) -> Bool:
    return is_alpha_byte(c) or c == 95


def is_name_char(c: UInt8) -> Bool:
    return is_alpha_byte(c) or is_digit_byte(c) or c == 95


def is_space_byte(c: UInt8) -> Bool:
    return c == 32 or c == 9 or c == 10 or c == 13


def lower_byte(c: UInt8) -> UInt8:
    if c >= 65 and c <= 90:
        return c + 32
    return c


def lower_str(s: String) -> String:
    var out = List[UInt8]()
    var b = s.as_bytes()
    for i in range(len(b)):
        out.append(lower_byte(b[i]))
    return String(unsafe_from_utf8=out)


def str_cmp(a: String, b: String) -> Int:
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    var n = len(ab) if len(ab) < len(bb) else len(bb)
    for i in range(n):
        if ab[i] != bb[i]:
            return Int(ab[i]) - Int(bb[i])
    return len(ab) - len(bb)


def starts_with(s: String, prefix: String) -> Bool:
    if prefix.byte_length() > s.byte_length():
        return False
    return slice_str(s, 0, prefix.byte_length()) == prefix


def ends_with(s: String, suffix: String) -> Bool:
    if suffix.byte_length() > s.byte_length():
        return False
    var n = s.byte_length()
    return slice_str(s, n - suffix.byte_length(), n) == suffix


def contains_str(haystack: String, needle: String) -> Bool:
    var hn = haystack.byte_length()
    var nn = needle.byte_length()
    if nn == 0:
        return True
    if nn > hn:
        return False
    var i = 0
    while i + nn <= hn:
        if slice_str(haystack, i, i + nn) == needle:
            return True
        i += 1
    return False


def trim(s: String) -> String:
    var b = s.as_bytes()
    var lo = 0
    var hi = len(b)
    while lo < hi and is_space_byte(b[lo]):
        lo += 1
    while hi > lo and is_space_byte(b[hi - 1]):
        hi -= 1
    return slice_str(s, lo, hi)


def split_lines(s: String) -> List[String]:
    """Split on \\n. A trailing newline does not produce a final empty line."""
    var out = List[String]()
    var b = s.as_bytes()
    var start = 0
    var i = 0
    while i < len(b):
        if b[i] == 10:
            out.append(slice_str(s, start, i))
            start = i + 1
        i += 1
    if start < len(b):
        out.append(slice_str(s, start, len(b)))
    return out^


def join_lines(lines: List[String]) -> String:
    var out = String()
    for i in range(len(lines)):
        out += lines[i]
        out += "\n"
    return out^


def fields(s: String) -> List[String]:
    """Split on runs of whitespace, dropping empty pieces."""
    var out = List[String]()
    var b = s.as_bytes()
    var i = 0
    while i < len(b):
        while i < len(b) and is_space_byte(b[i]):
            i += 1
        if i >= len(b):
            break
        var start = i
        while i < len(b) and not is_space_byte(b[i]):
            i += 1
        out.append(slice_str(s, start, i))
    return out^


def try_parse_int(s: String) -> Tuple[Bool, Int]:
    var t = trim(s)
    if t.byte_length() == 0:
        return (False, 0)
    var b = t.as_bytes()
    var i = 0
    var neg = False
    if b[0] == 45:
        neg = True
        i = 1
    if i >= len(b):
        return (False, 0)
    var v = 0
    while i < len(b):
        if not is_digit_byte(b[i]):
            return (False, 0)
        v = v * 10 + (Int(b[i]) - 48)
        i += 1
    return (True, -v if neg else v)


def parse_int_or(s: String, default: Int) -> Int:
    var r = try_parse_int(s)
    if r[0]:
        return r[1]
    return default


def sort_strings(mut xs: List[String]):
    """Insertion sort (lists here are small: dir entries, shell lines)."""
    for i in range(1, len(xs)):
        var j = i
        while j > 0 and str_cmp(xs[j - 1], xs[j]) > 0:
            var tmp = xs[j - 1]
            xs[j - 1] = xs[j]
            xs[j] = tmp
            j -= 1


def reverse_strings(mut xs: List[String]):
    var lo = 0
    var hi = len(xs) - 1
    while lo < hi:
        var tmp = xs[lo]
        xs[lo] = xs[hi]
        xs[hi] = tmp
        lo += 1
        hi -= 1


struct StrMap(Copyable, Movable):
    """Ordered string->string map on parallel lists (insertion order kept)."""

    var keys: List[String]
    var vals: List[String]

    def __init__(out self):
        self.keys = List[String]()
        self.vals = List[String]()

    def size(self) -> Int:
        return len(self.keys)

    def has(self, key: String) -> Bool:
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return True
        return False

    def get(self, key: String, default: String = String()) -> String:
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                return self.vals[i]
        return default

    def set(mut self, key: String, value: String):
        for i in range(len(self.keys)):
            if self.keys[i] == key:
                self.vals[i] = value
                return
        self.keys.append(key)
        self.vals.append(value)

    def remove(mut self, key: String):
        var nkeys = List[String]()
        var nvals = List[String]()
        for i in range(len(self.keys)):
            if self.keys[i] != key:
                nkeys.append(self.keys[i])
                nvals.append(self.vals[i])
        self.keys = nkeys^
        self.vals = nvals^


def glob_match(pattern: String, text: String) -> Bool:
    """Match `*`/`?` globs (no character classes) with star backtracking."""
    var p = pattern.as_bytes()
    var t = text.as_bytes()
    var pi = 0
    var ti = 0
    var star_p = -1
    var star_t = 0
    while ti < len(t):
        if pi < len(p) and (p[pi] == 63 or p[pi] == t[ti]):
            pi += 1
            ti += 1
        elif pi < len(p) and p[pi] == 42:
            star_p = pi
            star_t = ti
            pi += 1
        elif star_p >= 0:
            pi = star_p + 1
            star_t += 1
            ti = star_t
        else:
            return False
    while pi < len(p) and p[pi] == 42:
        pi += 1
    return pi == len(p)


struct ArithParser(Copyable, Movable):
    var env: StrMap
    var src: String
    var b: List[UInt8]
    var pos: Int

    def __init__(out self, expr: String, env: StrMap):
        self.src = expr
        self.env = env.copy()
        var bs = List[UInt8]()
        var raw = expr.as_bytes()
        for i in range(len(raw)):
            bs.append(raw[i])
        self.b = bs^
        self.pos = 0

    def peek(self) -> UInt8:
        if self.pos < len(self.b):
            return self.b[self.pos]
        return 0

    def skip_ws(mut self):
        while self.pos < len(self.b) and (
            self.b[self.pos] == 32 or self.b[self.pos] == 9
        ):
            self.pos += 1

    def parse_expr(mut self) -> Int:
        var v = self.parse_assign()
        while True:
            self.skip_ws()
            if self.peek() == 44:
                self.pos += 1
                v = self.parse_assign()
            else:
                return v

    def parse_assign(mut self) -> Int:
        var saved = self.pos
        self.skip_ws()
        if is_name_start(self.peek()):
            var start = self.pos
            while self.pos < len(self.b) and is_name_char(self.b[self.pos]):
                self.pos += 1
            var name = slice_str(self.src, start, self.pos)
            self.skip_ws()
            var op = String()
            var c = self.peek()
            var nxt: UInt8 = self.b[self.pos + 1] if self.pos + 1 < len(self.b) else 0
            if c == 61 and nxt != 61:
                op = "="
            elif (c == 43 or c == 45 or c == 42 or c == 47 or c == 37) and nxt == 61:
                op = chr_of(c) + "="
            if op.byte_length() > 0:
                self.pos += op.byte_length()
                var rhs = self.parse_assign()
                var cur = parse_int_or(self.env.get(name), 0)
                var newv = rhs
                if op == "+=":
                    newv = cur + rhs
                elif op == "-=":
                    newv = cur - rhs
                elif op == "*=":
                    newv = cur * rhs
                elif op == "/=":
                    newv = cur // rhs if rhs != 0 else 0
                elif op == "%=":
                    newv = cur % rhs if rhs != 0 else 0
                self.env.set(name, String(newv))
                return newv
            self.pos = saved
        var v = self.parse_cmp()
        self.skip_ws()
        if self.peek() == 63:
            self.pos += 1
            var tv = self.parse_expr()
            self.skip_ws()
            if self.peek() == 58:
                self.pos += 1
            var fv = self.parse_assign()
            return tv if v != 0 else fv
        return v

    def parse_cmp(mut self) -> Int:
        var lhs = self.parse_add()
        while True:
            self.skip_ws()
            var op = String()
            if (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 61
                and self.b[self.pos + 1] == 61
            ):
                op = "=="
            elif (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 33
                and self.b[self.pos + 1] == 61
            ):
                op = "!="
            elif (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 60
                and self.b[self.pos + 1] == 61
            ):
                op = "<="
            elif (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 62
                and self.b[self.pos + 1] == 61
            ):
                op = ">="
            elif self.peek() == 60:
                op = "<"
            elif self.peek() == 62:
                op = ">"
            if op == String():
                return lhs
            self.pos += op.byte_length()
            var rhs = self.parse_add()
            if op == "==":
                lhs = 1 if lhs == rhs else 0
            elif op == "!=":
                lhs = 1 if lhs != rhs else 0
            elif op == "<=":
                lhs = 1 if lhs <= rhs else 0
            elif op == ">=":
                lhs = 1 if lhs >= rhs else 0
            elif op == "<":
                lhs = 1 if lhs < rhs else 0
            else:
                lhs = 1 if lhs > rhs else 0

    def parse_add(mut self) -> Int:
        var lhs = self.parse_mul()
        while True:
            self.skip_ws()
            var c = self.peek()
            if c == 43:
                self.pos += 1
                lhs += self.parse_mul()
            elif c == 45:
                self.pos += 1
                lhs -= self.parse_mul()
            else:
                return lhs

    def parse_mul(mut self) -> Int:
        var lhs = self.parse_unary()
        while True:
            self.skip_ws()
            var c = self.peek()
            if c == 42:
                if self.pos + 1 < len(self.b) and self.b[self.pos + 1] == 42:
                    self.pos += 2
                    var e = self.parse_unary()
                    var r = 1
                    var k = 0
                    while k < e:
                        r *= lhs
                        k += 1
                    lhs = r
                else:
                    self.pos += 1
                    lhs *= self.parse_unary()
            elif c == 47:
                self.pos += 1
                var rhs = self.parse_unary()
                lhs = lhs // rhs if rhs != 0 else 0
            elif c == 37:
                self.pos += 1
                var rhs = self.parse_unary()
                lhs = lhs % rhs if rhs != 0 else 0
            else:
                return lhs

    def parse_unary(mut self) -> Int:
        self.skip_ws()
        var c = self.peek()
        if (
            (c == 43 or c == 45)
            and self.pos + 1 < len(self.b)
            and self.b[self.pos + 1] == c
        ):
            var delta = 1 if c == 43 else -1
            self.pos += 2
            self.skip_ws()
            if is_name_start(self.peek()):
                var start2 = self.pos
                while self.pos < len(self.b) and is_name_char(self.b[self.pos]):
                    self.pos += 1
                var nm = slice_str(self.src, start2, self.pos)
                var nv = parse_int_or(self.env.get(nm), 0) + delta
                self.env.set(nm, String(nv))
                return nv
            return self.parse_atom()
        if c == 45:
            self.pos += 1
            return -self.parse_unary()
        if c == 43:
            self.pos += 1
            return self.parse_unary()
        if c == 33:
            self.pos += 1
            return 1 if self.parse_unary() == 0 else 0
        return self.parse_atom()

    def parse_atom(mut self) -> Int:
        self.skip_ws()
        var c = self.peek()
        if c == 40:
            self.pos += 1
            var v = self.parse_expr()
            self.skip_ws()
            if self.peek() == 41:
                self.pos += 1
            return v
        if is_digit_byte(c):
            var v = 0
            while self.pos < len(self.b) and is_digit_byte(self.b[self.pos]):
                v = v * 10 + (Int(self.b[self.pos]) - 48)
                self.pos += 1
            return v
        if is_name_start(c):
            var start = self.pos
            while self.pos < len(self.b) and is_name_char(self.b[self.pos]):
                self.pos += 1
            var name = slice_str(self.src, start, self.pos)
            var cur2 = parse_int_or(self.env.get(name), 0)
            if (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 43
                and self.b[self.pos + 1] == 43
            ):
                self.pos += 2
                self.env.set(name, String(cur2 + 1))
                return cur2
            if (
                self.pos + 1 < len(self.b)
                and self.b[self.pos] == 45
                and self.b[self.pos + 1] == 45
            ):
                self.pos += 2
                self.env.set(name, String(cur2 - 1))
                return cur2
            return cur2
        if self.pos < len(self.b):
            self.pos += 1
        return 0


def eval_arith(expr: String, env: StrMap) -> Int:
    var p = ArithParser(expr, env)
    return p.parse_expr()


def eval_arith_inplace(expr: String, mut env: StrMap) -> Int:
    """Evaluate with assignments written back into `env` (for ((...)))."""
    var p = ArithParser(expr, env)
    var v = p.parse_expr()
    for k in range(p.env.size()):
        env.set(p.env.keys[k].copy(), p.env.vals[k].copy())
    return v
