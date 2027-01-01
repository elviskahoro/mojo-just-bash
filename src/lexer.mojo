"""Lexer: source -> tokens.

Words keep their raw spelling (quotes, backslash escapes, `$(...)` bodies)
in `Token.text`; expansion happens at execution time in the interpreter,
mirroring how bash defers it. Operators recognized outside quotes:
`|` `||` `&&` `;` newline `>` `>>` `<` `>&` `&>` plus fd-prefixed forms
like `2>`. `$(...)` bodies (nesting- and quote-aware) stay inside the current word.
Heredocs: `<<EOF` / `<<-EOF` (optionally quoted delimiter) emit a REDIR
token followed immediately (in token order) by a HEREDOC token holding
the raw body; `<<<` is a herestring REDIR."""

from .util import chr_of, is_digit_byte, slice_str


struct TokenKind:
    comptime WORD = 0
    comptime PIPE = 1
    comptime SEMI = 2
    comptime AND_IF = 3
    comptime OR_IF = 4
    comptime REDIR = 5
    comptime AMP = 6
    comptime LPAREN = 7
    comptime RPAREN = 8
    comptime HEREDOC = 9
    comptime DSLASH = 10
    comptime ARITH = 11


@fieldwise_init
struct Token(Copyable, Movable):
    var kind: Int
    var text: String


def _flush(mut out: List[Token], mut word: List[UInt8], active: Bool):
    if active and len(word) > 0 or active:
        out.append(Token(TokenKind.WORD, String(unsafe_from_utf8=word)))
    word = List[UInt8]()


def _heredoc_body(src: String, mut i: Int, delim: String, strip: Bool) -> String:
    var b = src.as_bytes()
    var n = len(b)
    var body = String()
    while i < n:
        var start = i
        while i < n and b[i] != 10:
            i += 1
        var line = slice_str(src, start, i)
        var cmp_line = line
        if strip:
            var lb = line.as_bytes()
            var s0 = 0
            while s0 < len(lb) and lb[s0] == 9:
                s0 += 1
            cmp_line = slice_str(line, s0, len(lb))
        if cmp_line == delim:
            if i < n:
                i += 1
            return body^
        body += line
        if i < n:
            body += chr_of(10)
            i += 1
    return body^


def _consume_heredocs(
    mut out: List[Token],
    src: String,
    mut i: Int,
    mut delims: List[String],
    mut strips: List[Bool],
    mut idxs: List[Int],
):
    if len(delims) == 0:
        return
    var bodies = List[String]()
    for k in range(len(delims)):
        bodies.append(_heredoc_body(src, i, delims[k].copy(), strips[k]))
    var k = len(delims) - 1
    while k >= 0:
        out.insert(idxs[k] + 1, Token(TokenKind.HEREDOC, bodies[k].copy()))
        k -= 1
    delims = List[String]()
    strips = List[Bool]()
    idxs = List[Int]()


def tokenize(src: String) -> List[Token]:
    var out = List[Token]()
    var b = src.as_bytes()
    var n = len(b)
    var i = 0
    var word = List[UInt8]()
    var active = False
    var in_sq = False
    var in_dq = False
    var depth = 0
    var sub_sq = False
    var sub_dq = False
    var pending_delims = List[String]()
    var pending_strips = List[Bool]()
    var pending_idxs = List[Int]()
    while i < n:
        var c = b[i]
        if depth > 0:
            word.append(c)
            if sub_sq:
                if c == 39:
                    sub_sq = False
            elif sub_dq:
                if c == 92 and i + 1 < n:
                    word.append(b[i + 1])
                    i += 2
                    continue
                if c == 34:
                    sub_dq = False
            elif c == 39:
                sub_sq = True
            elif c == 34:
                sub_dq = True
            elif c == 92 and i + 1 < n:
                word.append(b[i + 1])
                i += 2
                continue
            elif c == 40:
                depth += 1
            elif c == 41:
                depth -= 1
                if depth == 0:
                    sub_sq = False
                    sub_dq = False
            i += 1
            continue
        if in_sq:
            word.append(c)
            if c == 39:
                in_sq = False
            i += 1
            continue
        if in_dq:
            if c == 36 and i + 1 < n and b[i + 1] == 40:
                word.append(c)
                word.append(b[i + 1])
                depth = 1
                i += 2
                continue
            word.append(c)
            if c == 34:
                in_dq = False
            i += 1
            continue
        if not active:
            if c == 32 or c == 9 or c == 13:
                i += 1
                continue
            if c == 10:
                out.append(Token(TokenKind.SEMI, String("\n")))
                i += 1
                _consume_heredocs(
                    out, src, i, pending_delims, pending_strips, pending_idxs
                )
                continue
            if c == 35:
                while i < n and b[i] != 10:
                    i += 1
                continue
            if c == 92 and i + 1 < n and b[i + 1] == 10:
                i += 2
                continue
            if is_digit_byte(c) or c == 62 or c == 60:
                var j = i
                while j < n and is_digit_byte(b[j]):
                    j += 1
                if j < n and (b[j] == 62 or b[j] == 60):
                    var fd = slice_str(src, i, j)
                    if b[j] == 60 and j + 1 < n and b[j + 1] == 60:
                        if j + 2 < n and b[j + 2] == 60:
                            out.append(Token(TokenKind.REDIR, fd + "<<<"))
                            i = j + 3
                            continue
                        var k = j + 2
                        var strip = False
                        if k < n and b[k] == 45:
                            strip = True
                            k += 1
                        while k < n and (b[k] == 32 or b[k] == 9):
                            k += 1
                        var quoted = False
                        var delim = String()
                        if k < n and (b[k] == 39 or b[k] == 34):
                            quoted = True
                            var q = b[k]
                            k += 1
                            var ds = k
                            while k < n and b[k] != q:
                                k += 1
                            delim = slice_str(src, ds, k)
                            if k < n:
                                k += 1
                        else:
                            var db = List[UInt8]()
                            while k < n:
                                var dc = b[k]
                                if dc == 92 and k + 1 < n:
                                    quoted = True
                                    k += 1
                                    db.append(b[k])
                                    k += 1
                                    continue
                                if (
                                    dc == 32
                                    or dc == 9
                                    or dc == 10
                                    or dc == 124
                                    or dc == 38
                                    or dc == 59
                                    or dc == 60
                                    or dc == 62
                                    or dc == 40
                                    or dc == 41
                                ):
                                    break
                                db.append(dc)
                                k += 1
                            delim = String(unsafe_from_utf8=db)
                        var optext = fd + ("<<-" if strip else "<<")
                        if quoted:
                            optext += chr_of(1)
                        optext += delim
                        out.append(Token(TokenKind.REDIR, optext))
                        pending_delims.append(delim)
                        pending_strips.append(strip)
                        pending_idxs.append(len(out) - 1)
                        i = k
                        continue
                    if b[j] == 60:
                        out.append(Token(TokenKind.REDIR, fd + "<"))
                        i = j + 1
                    elif j + 1 < n and b[j + 1] == 62:
                        out.append(Token(TokenKind.REDIR, fd + ">>"))
                        i = j + 2
                    elif j + 1 < n and b[j + 1] == 38:
                        out.append(Token(TokenKind.REDIR, fd + ">&"))
                        i = j + 2
                    else:
                        out.append(Token(TokenKind.REDIR, fd + ">"))
                        i = j + 1
                    continue
            if c == 124:
                if i + 1 < n and b[i + 1] == 124:
                    out.append(Token(TokenKind.OR_IF, String("||")))
                    i += 2
                else:
                    out.append(Token(TokenKind.PIPE, String("|")))
                    i += 1
                continue
            if c == 38:
                if i + 1 < n and b[i + 1] == 38:
                    out.append(Token(TokenKind.AND_IF, String("&&")))
                    i += 2
                elif i + 1 < n and b[i + 1] == 62:
                    out.append(Token(TokenKind.REDIR, String("&>")))
                    i += 2
                else:
                    out.append(Token(TokenKind.AMP, String("&")))
                    i += 1
                continue
            if c == 59:
                if i + 1 < n and b[i + 1] == 59:
                    if i + 2 < n and b[i + 2] == 38:
                        out.append(Token(TokenKind.DSLASH, String(";;&")))
                        i += 3
                    else:
                        out.append(Token(TokenKind.DSLASH, String(";;")))
                        i += 2
                    continue
                if i + 1 < n and b[i + 1] == 38:
                    out.append(Token(TokenKind.DSLASH, String(";&")))
                    i += 2
                    continue
                out.append(Token(TokenKind.SEMI, String(";")))
                i += 1
                continue
            if c == 40 and i + 1 < n and b[i + 1] == 40:
                var k = i + 2
                var depth = 0
                var found = False
                var end = n
                while k + 1 < n:
                    if b[k] == 40:
                        depth += 1
                    elif b[k] == 41:
                        if depth == 0 and b[k + 1] == 41:
                            end = k
                            found = True
                            break
                        if depth > 0:
                            depth -= 1
                    k += 1
                if found:
                    out.append(Token(TokenKind.ARITH, slice_str(src, i + 2, end)))
                    i = end + 2
                    continue
            if c == 40:
                out.append(Token(TokenKind.LPAREN, String("(")))
                i += 1
                continue
            if c == 41:
                out.append(Token(TokenKind.RPAREN, String(")")))
                i += 1
                continue
        else:
            if c == 32 or c == 9 or c == 13:
                _flush(out, word, active)
                active = False
                i += 1
                continue
            if c == 10:
                _flush(out, word, active)
                active = False
                out.append(Token(TokenKind.SEMI, String("\n")))
                i += 1
                _consume_heredocs(
                    out, src, i, pending_delims, pending_strips, pending_idxs
                )
                continue
            if (
                c == 124
                or c == 38
                or c == 59
                or c == 62
                or c == 60
                or c == 40
                or c == 41
            ):
                _flush(out, word, active)
                active = False
                continue
        active = True
        if c == 39:
            word.append(c)
            in_sq = True
            i += 1
            continue
        if c == 34:
            word.append(c)
            in_dq = True
            i += 1
            continue
        if c == 36 and i + 1 < n and b[i + 1] == 40:
            word.append(c)
            word.append(b[i + 1])
            depth = 1
            i += 2
            continue
        if c == 92 and i + 1 < n:
            word.append(c)
            word.append(b[i + 1])
            i += 2
            continue
        word.append(c)
        i += 1
    _flush(out, word, active)
    if len(pending_delims) > 0:
        var k2 = len(pending_delims) - 1
        while k2 >= 0:
            out.insert(pending_idxs[k2] + 1, Token(TokenKind.HEREDOC, String()))
            k2 -= 1
    _ = chr_of(0)
    return out^
