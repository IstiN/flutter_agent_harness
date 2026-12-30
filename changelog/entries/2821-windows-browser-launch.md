---
type: fix
scope: cli
issue: 2821
---

- fix(cli): gh-2821 Windows OAuth/SSO browser launch — `openBrowser` ran
  `Process.run('start', …)`, but `start` is a cmd.exe builtin, not an
  executable: every Windows invocation threw ProcessException (swallowed to
  `false`), so no browser ever opened for CodeMie SSO (`/provider codemie
  sso`) or any other OAuth flow. The Windows branch now routes through
  `cmd /c start "" "<url>"` with the URL PRE-QUOTED — Dart's argument
  quoting wraps spaces/tabs only, and cmd splits an unquoted `&` into a
  second command. The platform dispatch is extracted into the injectable
  `browserLaunchCommand(url, {isMacOS, isLinux, isWindows})` (the repo's
  standard seam pattern), pinned by tests for every branch including the
  metacharacter URL; macOS `open` / Linux `xdg-open` paths are unchanged.
