---
type: feat
scope: shell
issue: 2691
---

- feat(shell): declare shell identity and syntax contract at spawn (gh-2691)
  — `ShellFlavor` gains `cmd`: on Windows the interpreter behind the `bash`
  tool is pinned by the spawn code itself (`LocalShell._childCommand` spawns
  `cmd /c`), so the probe no longer answers `unknown` there
  (`windowsSpawnShellFlavor()`), the one-shot runtime guidance teaches the
  cmd.exe contract (`%VAR%`, bare `cd`, quote mangling through the spawn
  layer, `where`/`findstr`/`dir` instead of POSIX coreutils,
  `powershell -Command` escape hatch), and a new spawn-time shell-facts
  section (`shellFactsPromptSection`, prompt sources
  `prompts/cli/shell_facts_cmd.md` / `shell_facts_posix.md`) composes into
  the system prompt at boot from the env's `ShellFlavorReporting`
  capability — a fresh session knows its shell before the first command
  instead of discovering cmd.exe semantics through command failures.
  `unknown` keeps rendering nothing (honest silence); POSIX hosts keep the
  gh-2497 contract unchanged.
