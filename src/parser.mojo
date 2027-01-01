"""Parser: tokens -> Script AST.

Grammar (v1 subset of bash, mirroring just-bash-py):
  script   := and_or ((';'|newline) and_or)*
  and_or   := pipeline (('&&'|'||') pipeline)*
  pipeline := ['!'] command ('|' command)*
  command  := simple | compound
  simple   := (assignment | word | redirect)*
  compound := if_clause | for_clause | while_clause | '{' list '}'
            | '(' list ')' | funcdef
  if_clause := 'if' list 'then' list ('elif' list 'then' list)*
               ('else' list)? 'fi'
  for_clause := 'for' NAME ('in' word*)? (';'|newline) 'do' list 'done'
  while_clause := ('while'|'until') list 'do' list 'done'
  funcdef  := NAME '(' ')' compound
            | 'function' NAME ('(' ')')? compound

Keywords are WORD tokens recognized at command position. `elif` chains
nest as an `if` in the else body. Case statements and C-style for loops
are not yet parsed (they surface as `command not found` at runtime).
"""

from .lexer import Token, TokenKind
from .util import chr_of, is_name_char, is_name_start, parse_int_or, slice_str


@fieldwise_init
struct Redirect(Copyable, Movable):
    var fd: Int
    var op: String
    var target: String
    var body: String
    var expand: Bool


struct SimpleCommand(Copyable, Movable):
    var assigns: List[String]
    var argv: List[String]
    var redirects: List[Redirect]
    # Compound payload (compound == "" for simple commands):
    # if: cond + body + else_body; for: var_name + iter_words + has_in + body;
    # while/until: cond + body; group/subshell/funcdef: body (+ var_name).
    var compound: String
    var body: Script
    var else_body: Script
    var cond: Script
    var var_name: String
    var iter_words: List[String]
    var has_in: Bool
    # case payload: patterns joined by \x01, parallel bodies/terminators.
    var case_patterns: List[String]
    var case_bodies: List[Script]
    var case_terms: List[String]

    def __init__(out self):
        self.assigns = List[String]()
        self.argv = List[String]()
        self.redirects = List[Redirect]()
        self.compound = String()
        self.body = Script()
        self.else_body = Script()
        self.cond = Script()
        self.var_name = String()
        self.iter_words = List[String]()
        self.has_in = False
        self.case_patterns = List[String]()
        self.case_bodies = List[Script]()
        self.case_terms = List[String]()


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

    def at_word(self, w: String) -> Bool:
        return self.peek_kind() == TokenKind.WORD and self.peek_text() == w

    def kind_at(self, off: Int) -> Int:
        if self.pos + off < len(self.toks):
            return self.toks[self.pos + off].kind
        return -1

    def expect_word(mut self, w: String) -> Bool:
        if self.at_word(w):
            _ = self.bump()
            return True
        self.error = "syntax error near unexpected token (expected '" + w + "')"
        return False

    def collect_redirects(mut self, mut cmd: SimpleCommand):
        while self.peek_kind() == TokenKind.REDIR:
            var optext = self.bump().text
            var red = _parse_redirect(optext)
            if red.op == "<<" or red.op == "<<-":
                if self.peek_kind() == TokenKind.HEREDOC:
                    red.body = self.bump().text
                cmd.redirects.append(red^)
                continue
            if self.peek_kind() != TokenKind.WORD:
                self.error = (
                    "syntax error near unexpected token (missing redirect target)"
                )
                return
            red.target = self.bump().text
            cmd.redirects.append(red^)

    def parse_list(mut self, stops: List[String]) -> Script:
        var script = Script()
        self.skip_semis()
        while not self.at_end():
            if self.peek_kind() == TokenKind.RPAREN:
                break
            if self.peek_kind() == TokenKind.DSLASH:
                break
            if self.peek_kind() == TokenKind.WORD:
                var w = self.peek_text()
                var stop = False
                for s in stops:
                    if s == w:
                        stop = True
                if stop:
                    break
            var item = self.parse_and_or()
            script.items.append(item^)
            if self.error.byte_length() > 0:
                break
            self.skip_semis()
        script.error = self.error
        return script^

    def parse_if(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "if"
        _ = self.bump()  # if / elif
        cmd.cond = self.parse_list(_stop1("then"))^
        if self.error.byte_length() > 0:
            return cmd^
        _ = self.expect_word("then")
        cmd.body = self.parse_list(_stop3("elif", "else", "fi"))^
        self.skip_semis()
        if self.at_word("elif"):
            var nested = self.parse_if()
            var wrapped = _wrap_command(nested^)
            cmd.else_body = wrapped^
            return cmd^
        if self.at_word("else"):
            _ = self.bump()
            cmd.else_body = self.parse_list(_stop1("fi"))^
            self.skip_semis()
        _ = self.expect_word("fi")
        return cmd^

    def parse_for(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "for"
        _ = self.bump()  # for
        if self.peek_kind() == TokenKind.ARITH:
            cmd.compound = "cfor"
            var inner = self.bump().text
            var parts = _split_semi(inner)
            for k in range(3):
                cmd.iter_words.append(parts[k] if k < len(parts) else String())
            self.skip_semis()
            _ = self.expect_word("do")
            cmd.body = self.parse_list(_stop1("done"))^
            self.skip_semis()
            _ = self.expect_word("done")
            return cmd^
        if self.peek_kind() == TokenKind.WORD:
            cmd.var_name = self.bump().text
        else:
            self.error = "syntax error near unexpected token (expected loop variable)"
            return cmd^
        if self.at_word("in"):
            _ = self.bump()
            cmd.has_in = True
            while self.peek_kind() == TokenKind.WORD:
                cmd.iter_words.append(self.bump().text)
        self.skip_semis()
        _ = self.expect_word("do")
        cmd.body = self.parse_list(_stop1("done"))^
        self.skip_semis()
        _ = self.expect_word("done")
        return cmd^

    def parse_while(mut self, until_: Bool) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "until" if until_ else "while"
        _ = self.bump()
        cmd.cond = self.parse_list(_stop1("do"))^
        _ = self.expect_word("do")
        cmd.body = self.parse_list(_stop1("done"))^
        self.skip_semis()
        _ = self.expect_word("done")
        return cmd^

    def parse_group(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "group"
        _ = self.bump()  # {
        cmd.body = self.parse_list(_stop1("}"))^
        self.skip_semis()
        _ = self.expect_word("}")
        return cmd^

    def parse_subshell(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "subshell"
        _ = self.bump()  # (
        cmd.body = self.parse_list(List[String]())^
        self.skip_semis()
        if self.peek_kind() == TokenKind.RPAREN:
            _ = self.bump()
        else:
            self.error = "syntax error near unexpected token (expected ')')"
        return cmd^

    def parse_funcdef(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "funcdef"
        if self.at_word("function"):
            _ = self.bump()
            if self.peek_kind() == TokenKind.WORD:
                cmd.var_name = self.bump().text
            if self.peek_kind() == TokenKind.LPAREN:
                _ = self.bump()
                if self.peek_kind() == TokenKind.RPAREN:
                    _ = self.bump()
        else:
            cmd.var_name = self.bump().text
            _ = self.bump()  # (
            _ = self.bump()  # )
        self.skip_semis()
        var body_cmd = self.parse_simple()
        if body_cmd.compound == "group" or body_cmd.compound == "subshell":
            cmd.body = body_cmd.body.copy()
        else:
            cmd.body = _wrap_command(body_cmd^)
        return cmd^

    def parse_case(mut self) -> SimpleCommand:
        var cmd = SimpleCommand()
        cmd.compound = "case"
        _ = self.bump()  # case
        if self.peek_kind() == TokenKind.WORD:
            cmd.var_name = self.bump().text
        else:
            self.error = (
                "syntax error near unexpected token (expected word after 'case')"
            )
            return cmd^
        self.skip_semis()
        _ = self.expect_word("in")
        while True:
            self.skip_semis()
            if self.at_word("esac"):
                _ = self.bump()
                break
            if self.at_end():
                self.error = "syntax error near unexpected token (expected 'esac')"
                break
            if self.peek_kind() == TokenKind.LPAREN:
                _ = self.bump()
            var pat = String()
            var first_pat = True
            while True:
                var pk = self.peek_kind()
                if pk == TokenKind.WORD:
                    if not first_pat:
                        pat += chr_of(1)
                    first_pat = False
                    pat += self.bump().text
                elif pk == TokenKind.PIPE:
                    _ = self.bump()
                elif pk == TokenKind.RPAREN:
                    _ = self.bump()
                    break
                else:
                    self.error = (
                        "syntax error near unexpected token (expected case pattern)"
                    )
                    break
            if self.error.byte_length() > 0:
                break
            var body = self.parse_list(_stop1("esac"))
            var term = String(";;")
            if self.peek_kind() == TokenKind.DSLASH:
                term = self.bump().text
            cmd.case_patterns.append(pat)
            cmd.case_bodies.append(body^)
            cmd.case_terms.append(term)
            if self.error.byte_length() > 0:
                break
        return cmd^

    def parse_simple(mut self) -> SimpleCommand:
        # Compound commands and function definitions at command position.
        var compound_cmd = SimpleCommand()
        var is_compound = True
        if self.peek_kind() == TokenKind.LPAREN:
            compound_cmd = self.parse_subshell()
        elif self.at_word("if") or self.at_word("elif"):
            compound_cmd = self.parse_if()
        elif self.at_word("for"):
            compound_cmd = self.parse_for()
        elif self.at_word("while"):
            compound_cmd = self.parse_while(False)
        elif self.at_word("until"):
            compound_cmd = self.parse_while(True)
        elif self.at_word("case"):
            compound_cmd = self.parse_case()
        elif self.peek_kind() == TokenKind.ARITH:
            compound_cmd.compound = "arith"
            compound_cmd.iter_words.append(self.bump().text)
        elif self.at_word("{"):
            compound_cmd = self.parse_group()
        elif self.peek_kind() == TokenKind.WORD and (
            self.kind_at(1) == TokenKind.LPAREN and self.kind_at(2) == TokenKind.RPAREN
        ):
            compound_cmd = self.parse_funcdef()
        elif self.at_word("function"):
            compound_cmd = self.parse_funcdef()
        else:
            is_compound = False
        if is_compound:
            self.collect_redirects(compound_cmd)
            return compound_cmd^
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
                if red.op == "<<" or red.op == "<<-":
                    if self.peek_kind() == TokenKind.HEREDOC:
                        red.body = self.bump().text
                    cmd.redirects.append(red^)
                    continue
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
        var script = self.parse_list(List[String]())
        if self.peek_kind() == TokenKind.RPAREN:
            self.error = "syntax error near unexpected token ')'"
            script.error = self.error
        return script^


def _parse_redirect(optext: String) -> Redirect:
    """Lexer redirect text like `>`, `2>>`, `>&`, `<<EOF`, `<<-EOF`."""
    if optext == "&>":
        return Redirect(-1, String("&>"), String(), String(), True)
    var b = optext.as_bytes()
    var i = 0
    while i < len(b) and b[i] >= 48 and b[i] <= 57:
        i += 1
    var fd = 1
    if i > 0:
        fd = parse_int_or(slice_str(optext, 0, i), 1)
    var rest = slice_str(optext, i, len(b))
    var rb = rest.as_bytes()
    if len(rb) >= 3 and rb[0] == 60 and rb[1] == 60 and rb[2] == 60:
        return Redirect(fd, String("<<<"), String(), String(), True)
    if len(rb) >= 3 and rb[0] == 60 and rb[1] == 60 and rb[2] == 45:
        var delim = _decode_heredoc_delim(slice_str(rest, 3, len(rb)))
        return Redirect(0, String("<<-"), delim[0], String(), delim[1])
    if len(rb) >= 2 and rb[0] == 60 and rb[1] == 60:
        var delim2 = _decode_heredoc_delim(slice_str(rest, 2, len(rb)))
        return Redirect(0, String("<<"), delim2[0], String(), delim2[1])
    if i < len(b) and b[i] == 60:
        return Redirect(0, String("<"), String(), String(), True)
    return Redirect(fd, rest, String(), String(), True)


def _decode_heredoc_delim(s: String) -> Tuple[String, Bool]:
    """Lexer encodes a quoted delimiter with a leading \\x01 marker."""
    var b = s.as_bytes()
    if len(b) > 0 and b[0] == 1:
        return (slice_str(s, 1, len(b)), False)
    return (s.copy(), True)


def _split_semi(s: String) -> List[String]:
    var out = List[String]()
    var cur = String()
    var depth = 0
    for ch in s.as_bytes():
        if ch == 40:
            depth += 1
        elif ch == 41 and depth > 0:
            depth -= 1
        if ch == 59 and depth == 0:
            out.append(cur)
            cur = String()
        else:
            cur += chr_of(ch)
    out.append(cur)
    return out^


def _stop1(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _stop3(a: String, b: String, c: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    return out^


def _wrap_command(var cmd: SimpleCommand) -> Script:
    var script = Script()
    var pipe = Pipeline()
    pipe.commands.append(cmd^)
    var item = AndOr()
    item.pipes.append(pipe^)
    script.items.append(item^)
    return script^


def parse_script(var toks: List[Token]) -> Script:
    var p = Parser(toks^)
    return p.parse_script()
