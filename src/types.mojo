"""Core types: ExecResult (upstream-compatible shape) and ShellState."""

from .fs import InMemoryFs
from .parser import Script
from .util import StrMap


struct ExecResult(Copyable, Movable):
    var stdout: String
    var stderr: String
    var exit_code: Int

    def __init__(
        out self,
        var stdout: String = String(),
        var stderr: String = String(),
        exit_code: Int = 0,
    ):
        self.stdout = stdout^
        self.stderr = stderr^
        self.exit_code = exit_code


def ok(var stdout: String) -> ExecResult:
    return ExecResult(stdout^, String(), 0)


def err(var stderr: String, exit_code: Int = 1) -> ExecResult:
    return ExecResult(String(), stderr^, exit_code)


struct ShellState(Copyable, Movable):
    """Mutable interpreter state shared by the interpreter and commands."""

    var fs: InMemoryFs
    var env: StrMap
    var aliases: StrMap
    var cwd: String
    var prev_dir: String
    var last_exit: Int
    var command_count: Int
    var errexit: Bool
    var pipefail: Bool
    var nounset: Bool
    var exiting: Bool
    var xtrace: Bool
    var expand_error: String
    var params: List[String]
    var func_names: List[String]
    var func_bodies: List[Script]
    var call_depth: Int
    var loop_depth: Int
    var break_levels: Int
    var continue_levels: Int
    var returning: Bool
    var in_condition: Bool

    def __init__(out self, cwd: String = "/home/user"):
        self.fs = InMemoryFs()
        _ = self.fs.make_dir("/home", True)
        _ = self.fs.make_dir("/tmp", True)
        _ = self.fs.make_dir(cwd, True)
        self.env = StrMap()
        self.env.set("PATH", "/usr/local/bin:/usr/bin:/bin")
        self.env.set("HOME", "/home/user")
        self.env.set("USER", "user")
        self.env.set("SHELL", "/bin/bash")
        self.env.set("PWD", cwd)
        self.env.set("SHLVL", "1")
        self.env.set("BASH_VERSION", "5.0.0(1)-release")
        self.env.set("OPTIND", "1")
        self.aliases = StrMap()
        self.cwd = cwd
        self.prev_dir = String()
        self.last_exit = 0
        self.command_count = 0
        self.errexit = False
        self.pipefail = False
        self.nounset = False
        self.exiting = False
        self.xtrace = False
        self.expand_error = String()
        self.params = List[String]()
        self.func_names = List[String]()
        self.func_bodies = List[Script]()
        self.call_depth = 0
        self.loop_depth = 0
        self.break_levels = 0
        self.continue_levels = 0
        self.returning = False
        self.in_condition = False
