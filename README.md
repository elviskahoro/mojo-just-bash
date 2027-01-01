# mojo-just-bash

Pure-Mojo port of [just-bash-py](https://github.com/dbreunig/just-bash-py)
(itself a port of Vercel's [just-bash](https://github.com/vercel-labs/just-bash)):
a sandboxed bash emulation for agents, running against an in-memory virtual
filesystem. No subprocesses, no real filesystem access.

## Usage

```mojo
from just_bash.interpreter import exec_script
from just_bash.types import ShellState

var state = ShellState()
_ = exec_script(state, "echo hello > greeting.txt")
var result = exec_script(state, "cat greeting.txt | tr a-z A-Z")
print(result.stdout)  # HELLO
print(result.exit_code)
```

State (`ShellState`) persists across calls: env vars, cwd, aliases, flags
(`errexit`/`nounset`/`pipefail` via `set`), and the virtual FS.

## Scope (v1)

- Expansion: `$VAR`, `${VAR:-def}` / `:=` / `:+` / `:?` / `#` / `%` / `##` /
  `%%`, `$?` and other specials, single/double quotes, backslash, tilde,
  `$(...)` (quote-aware, subshell copy), `$((...))`, word splitting, glob.
- Execution: pipelines, `&&`/`||`, `;`, `!`, redirections
  (`> >> < 2> 2>> >& &>`, dup `2>&1`/`1>&2`), `pipefail`, `errexit`,
  `nounset`, assignment prefixes, exit codes (127 unknown command,
  2 syntax error).
- Builtins: `echo cd pwd export unset alias unalias test [ true false : exit
  set eval printf break continue return`.
- Control flow (mirroring just-bash-py): `if/elif/else`, `for` (incl.
  no-`in` over positional params), C-style `for ((init; cond; update))`,
  `((expr))` arithmetic commands (assignments, `++`/`--`, comma, ternary),
  `while`, `until`, `case` (with `;;`,
  `;&`, `;;&` terminators and glob patterns), command groups
  `{ ...; }`, subshells `( ... )` (env/cwd isolated, FS shared), function
  definitions and calls with positional params (`$1`, `$#`, `$@`, `$FUNCNAME`),
  `return`, and leveled `break`/`continue`. Loop iterations cap at 10000,
  call depth at 100 (just-bash-py limits).
- Commands: `ls cat mkdir rm cp mv touch find head tail grep sed awk sort
  uniq wc tr cut` — common flags; unsupported flags fail loudly (exit 2).

Out of scope for now: arrays, `local` scoping in
functions, and the overlay/read-write FS backends from upstream
(`MountableFs` with in-memory mounts is included). Standard input to
loops/groups is not threaded to statements inside them (no `read`
builtin yet).

## Tests

```bash
pixi run test   # each tests/test_*.mojo is a standalone program
```

Per repo rules, tests run in the RWX sandbox, never locally.
