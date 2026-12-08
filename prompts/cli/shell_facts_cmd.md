---
name: shell_facts_cmd
description: Spawn-time shell-facts block for a Windows cmd.exe host (gh-2691) — names the interpreter behind the bash tool and its syntax contract before the first command runs.
---
## Shell environment

The `bash` tool executes commands through Windows cmd.exe (spawned as `cmd /c`) — not bash:

- Variables are `%VAR%`, never `$VAR`; a bare `$VAR` passes through literally.
- `cd` without arguments prints the current directory; there is no `pwd`.
- Double quotes reach the command mangled (`"` arrives as `\"`) — write quote-free commands.
- POSIX coreutils (`head`, `grep`, `sed`, `ls`) are not guaranteed — use `where`, `findstr`, `dir`, and `git grep` instead.
- Escape hatch: `powershell -Command <cmdlet>` runs PowerShell cmdlets (quote-free).
