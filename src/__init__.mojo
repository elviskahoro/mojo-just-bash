"""just_bash: pure-Mojo sandboxed bash emulation for agents.

State lives in ShellState (in-memory FS + env); run scripts with
exec_script. See interpreter.mojo for expansion/execution and
commands.mojo for external command emulations.
"""

from .interpreter import exec, exec_script, expand_word, expand_word_nosplit
from .types import ExecResult, ShellState
