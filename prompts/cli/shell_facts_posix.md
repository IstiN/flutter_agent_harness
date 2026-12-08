---
name: shell_facts_posix
description: Spawn-time shell-facts block for a POSIX host (gh-2691) — names which shell resolves behind sh -c before the first command runs.
---
## Shell environment

The `bash` tool executes commands through `sh -c`; on this host `sh` resolves to {{flavor}}. Bash-only syntax (`[[ ]]`, arrays, `<( )`) is safe only under bash — otherwise wrap it in `bash -c '...'`.
