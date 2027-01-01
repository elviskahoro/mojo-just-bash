"""Lexer: source -> tokens.

Words keep their raw spelling (quotes, backslash escapes, `$(...)` bodies)
in `Token.text`; expansion happens at execution time in the interpreter,
mirroring how bash defers it. Operators recognized outside quotes:
`|` `||` `&&` `;` newline `>` `>>` `<` `>&` `&>` plus fd-prefixed forms
like `2>`. `$(...)` bodies (nesting- and quote-aware) stay inside the current word.
"""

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


@fieldwise_init
struct Token(Copyable, Movable):
    var kind: Int
    var text: String


def _flush(mut out: List[Token], mut word: List[UInt8], active: Bool):
    if active and len(word) > 0 or active:
        out.append(Token(TokenKind.WORD, String(unsafe_from_utf8=word)))
    word = List[UInt8]()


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
                out.append(Token(TokenKind.SEMI, String(";")))
                i += 1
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
    _ = chr_of(0)
    return out^
