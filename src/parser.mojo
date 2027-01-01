"""Parser: tokens -> Script AST.

Grammar (v1 subset of bash):
  script   := and_or ((';'|newline) and_or)*
  and_or   := pipeline (('&&'|'||') pipeline)*
  pipeline := ['!'] simple ('|' simple)*
  simple   := (assignment | word | redirect)*

Control-flow constructs (if/for/while/functions/subshells) are tokenized as
plain words for now and surface as `command not found` at runtime; they are
on the parity roadmap.
"""

from .lexer import Token, TokenKind
from .util import is_name_char, is_name_start, parse_int_or, slice_str


@fieldwise_init
struct Redirect(Copyable, Movable):
    var fd: Int
    var op: String
    var target: String


struct SimpleCommand(Copyable, Movable):
    var assigns: List[String]
    var argv: List[String]
    var redirects: List[Redirect]

    def __init__(out self):
        self.assigns = List[String]()
        self.argv = List[String]()
        self.redirects = List[Redirect]()


struct Pipeline(Copyable, Movable):
    var commands: List[SimpleCommand]
    var negated: Bool

    def __init__(out self):
        self.commands = List[SimpleCommand]()
        self.negated = False


struct AndOr(Copyable, Movable):
    var pipes: List[Pipeline]
    var ops: List[String]

    def __init__(out self):
        self.pipes = List[Pipeline]()
        self.ops = List[String]()


struct Script(Copyable, Movable):
    var items: List[AndOr]
    var error: String

    def __init__(out self):
        self.items = List[AndOr]()
        self.error = String()


def is_assignment(raw: String) -> Bool:
    var b = raw.as_bytes()
    if len(b) == 0 or not is_name_start(b[0]):
        return False
    var i = 1
    while i < len(b):
        if b[i] == 61:
            return True
        if not is_name_char(b[i]):
            return False
        i += 1
    return False


struct Parser(Copyable, Movable):
    var toks: List[Token]
    var pos: Int
    var error: String

    def __init__(out self, var toks: List[Token]):
        self.toks = toks^
        self.pos = 0
        self.error = String()

    def peek_kind(self) -> Int:
        if self.pos < len(self.toks):
            return self.toks[self.pos].kind
        return -1

    def peek_text(self) -> String:
        if self.pos < len(self.toks):
            return self.toks[self.pos].text
        return String()

    def bump(mut self) -> Token:
        var t = self.toks[self.pos].copy()
        self.pos += 1
        return t^

    def skip_semis(mut self):
        while self.peek_kind() == TokenKind.SEMI or self.peek_kind() == TokenKind.AMP:
            _ = self.bump()

    def at_end(self) -> Bool:
        return self.pos >= len(self.toks)

    def parse_simple(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        while not self.at_end():
            var k = self.peek_kind()
            if k == TokenKind.WORD:
                var w = self.bump().text
                if len(cmd.argv) == 0 and is_assignment(w):
                    cmd.assigns.append(w)
                else:
                    cmd.argv.append(w)
            elif k == TokenKind.REDIR:
                var optext = self.bump().text
                var red = _parse_redirect(optext)
                if self.peek_kind() != TokenKind.WORD:
                    self.error = (
                        "syntax error near unexpected token (missing redirect target)"
                    )
                    return cmd^
                red.target = self.bump().text
                cmd.redirects.append(red^)
            else:
                break
        return cmd^

    def parse_pipeline(mut self) -> Pipeline:
        var pipe = Pipeline()
        if self.peek_kind() == TokenKind.WORD and self.peek_text() == "!":
            _ = self.bump()
            pipe.negated = True
        var first = self.parse_simple()
        pipe.commands.append(first^)
        while self.peek_kind() == TokenKind.PIPE:
            _ = self.bump()
            if self.at_end() or self.peek_kind() == TokenKind.SEMI:
                self.error = "syntax error near unexpected token (dangling '|')"
                break
            var nxt = self.parse_simple()
            pipe.commands.append(nxt^)
        return pipe^

    def parse_and_or(mut self) -> AndOr:
        var item = AndOr()
        var first = self.parse_pipeline()
        item.pipes.append(first^)
        while True:
            var k = self.peek_kind()
            if k != TokenKind.AND_IF and k != TokenKind.OR_IF:
                break
            var op = self.bump().text
            self.skip_semis()
            if self.at_end():
                self.error = (
                    "syntax error near unexpected token (dangling '" + op + "')"
                )
                break
            item.ops.append(op)
            var nxt = self.parse_pipeline()
            item.pipes.append(nxt^)
        return item^

    def parse_script(mut self) -> Script:
        var script = Script()
        self.skip_semis()
        while not self.at_end():
            var item = self.parse_and_or()
            script.items.append(item^)
            if self.error.byte_length() > 0:
                break
            self.skip_semis()
        script.error = self.error
        return script^


def _parse_redirect(optext: String) -> Redirect:
    """Lexer redirect text like `>`, `2>>`, `>&`, `&>` -> (fd, op)."""
    if optext == "&>":
        return Redirect(-1, String("&>"), String())
    var b = optext.as_bytes()
    var i = 0
    while i < len(b) and b[i] >= 48 and b[i] <= 57:
        i += 1
    var fd = 1
    if i > 0:
        fd = parse_int_or(slice_str(optext, 0, i), 1)
    if i < len(b) and b[i] == 60:
        return Redirect(0, String("<"), String())
    var rest = slice_str(optext, i, len(b))
    return Redirect(fd, rest, String())


def parse_script(var toks: List[Token]) -> Script:
    var p = Parser(toks^)
    return p.parse_script()
