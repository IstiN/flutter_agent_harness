# gh-2497 plan — make the bash tool's shell environment explicit

Ticket: expose what `sh -c` actually runs on each host (dash on
Debian/Ubuntu runners vs bash-POSIX on macOS) as runtime guidance, plus an
evidence-based hint when a command fails with dash-only syntax markers.
Spawn contract stays `sh -c` (guidance, not a shell switch).

## Tasks

- [x] T1 Core capability: `ShellFlavor` enum + `ShellFlavorReporting`
  interface in `lib/src/env/execution_env.dart`.
  - what: pure-Dart enum `ShellFlavor { bash, dash, busybox, unknown }` and
    `abstract interface class ShellFlavorReporting { Future<ShellFlavor> shellFlavor(); }`,
    documented next to `Shell`/`BackgroundShell`.
  - verify: `dart analyze lib/src/env/execution_env.dart` clean.
- [x] T2 IO detection: new `lib/src/env/shell_identity_io.dart`.
  - what: POSIX probe script constant (`$BASH_VERSION` check → bash-POSIX;
    else `readlink` of `command -v sh` → dash / busybox / unknown),
    pure classifier `shellFlavorFromProbeOutput()`, memoized
    `detectShellFlavor()` (Windows → unknown, errors → unknown);
    `LocalShell implements ShellFlavorReporting` with memoized
    `shellFlavor()` + `@visibleForTesting` override/memo-reset seams;
    export from `lib/io.dart`.
  - verify: new `test/env/shell_flavor_io_test.dart` — classifier table
    (bash/dash/busybox/unknown), probe script is POSIX-only
    (no `[[`, no arrays, no process substitution), override seam honored;
    live probe on the test host returns a non-throwing value.
- [x] T3 Forwarding: decorators keep or hide the capability honestly.
  - what: `ForwardingShellFlavorReporting` mixin in
    `delegating_execution_env.dart` (unknown when the delegate cannot
    report); mixed into `CwdOverrideEnv`, `SessionVarsExecutionEnv`,
    `SecretsExecutionEnv`; explicit forward in core
    `SandboxedExecutionEnv`.
  - verify: new decorator test — a wrapped `LocalShell` (probe overridden
    to dash) still reports dash through `CwdOverrideEnv` +
    `SessionVarsExecutionEnv`; a non-reporting delegate answers unknown;
    `dart analyze` clean.
- [x] T4 Bash tool guidance (one-shot, runtime, conditional).
  - what: pure `shellFlavorGuidance(ShellFlavor)` text builder in
    `builtin_tools_bash.dart` (dash/busybox → POSIX-only line naming the
    shell; bash → bash-POSIX line; unknown → null = no line); a
    once-per-tool-instance `_ShellGuidance` holder that probes the env
    lazily and APPENDS the line to the first successful result (post-
    tail-truncation, so long output cannot cut it).
  - verify: new tests in `test/tools/bash_shell_guidance_test.dart` —
    builder table; scripted env (`exec` canned, `shellFlavor()` → dash)
    gets the guidance exactly once across two calls; non-reporting env
    never gets it; unknown flavor never gets it.
- [x] T5 Error-marker hint (evidence-based).
  - what: pure `bashShellSyntaxHint(String output)` matcher for the three
    dash-only markers (`[: not found`, `Syntax error: "(" unexpected`,
    `Bad substitution`) → one fixed hint line suggesting
    `bash -c '…'`; wired into the three failure verdicts:
    `_runForegroundBash` exit≠0, `_bashFailureError` default branch,
    `_settledOutcome` exit≠0 (job path). No flavor gating — the marker IS
    the evidence.
  - verify (TDD, RED first): test with a scripted env whose `exec` returns
    exit 127 + `sh: 2: cmd.sh: [: not found` fails before the fix (no
    hint), passes after; one test per marker + negative (plain failure →
    no hint); job-path verdict carries the hint; multiple markers → the
    hint appears exactly once.
- [ ] T6 Gates + close-out.
  - what: format + analyze + full `dart test` (background job), AGENTS.md
    ceiling untouched (≤2800 lines/file), RCA, response.md.
  - verify: `dart format --output=none --set-exit-if-changed` clean;
    `dart analyze` clean; full suite green; git completion guard shows the
    leg's commits on `ai/gh-2497`.

## Decisions

- Guidance rides the bash tool RESULT once (first successful call), not the
  tool description: the description is priced into every request (gh-1835
  note pins an 8192-token fixture with ~13 tokens headroom), and the ticket
  asks for runtime guidance, not a static prompt blob.
- The flavor probe is memoized per process and fired lazily on the first
  bash call (the `_bashGuard` precedent — "init" = first capability use);
  no eager spawn at tool creation, so hosts that never run bash pay nothing.
- "One-time hint" = appended once per failing result (one line even when
  several markers match), evidence-based on the actual error text; not a
  session-once flag (a second, different bashism failure still deserves the
  hint).
- Capability rides the env via an optional interface (`BackgroundShell`
  precedent: `is`-probe + explicit decorator mixins, so wrapping never
  fakes the capability). Core decorators forward; flutter_app / browser_ext
  decorators stay honest-off (no guidance line) this leg — acceptance is
  the CLI/SDK path and unit tests.
- No change to `_childCommand`/spawn semantics (`sh -c` stays).

## Open questions

- None blocking. (Probe re-run on the experiment/headless-probe runner is
  the owner's rollout step; this leg delivers detection + guidance + hint +
  unit tests per the acceptance list.)
