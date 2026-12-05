// The gh-2632 exit-line members of [AgentCli]: the one-line `token usage:`
// leg-economics record printed at every run exit (headless -p success and
// error/abort, REPL exit, wire-serve session close).
//
// Surface rules follow the gh-1292 fa-tokens mirror: the line rides
// [CliIO.writeln] — stderr on headless hosts, where the captured leg log
// greps it (`^token usage:`) — and NEVER [CliIO.write]: headless stdout
// stays the pipeable assistant-prose stream (issue #774 AC3). TUI sessions
// keep the diagnostics channel clean (the line still lands in fa.log via
// [logDiagnostic]), and the fa.log copy stays greppable by keeping the
// `token usage:` prefix at the head of the diagnostic message.

import 'package:meta/meta.dart';

import 'agent_cli.dart';

/// Usage-exit-line (gh-2632) members of [AgentCli].
extension AgentCliRunUsage on AgentCli {
  /// Prints the leg's `token usage:` line: one [logDiagnostic] copy (the
  /// durable fa.log record) plus one [CliIO.writeln] copy when the CLI is
  /// not a TUI (line-mode REPL, headless, wire-serve) — the captured
  /// leg-log surface. Never throws: a formatting/redaction failure must
  /// not flip an exit.
  /// Internal: shared across the agent_cli facade files.
  @internal
  void printRunUsageLine() {
    final String line;
    try {
      line = runUsage.line(at: waitingClock());
    } on Object catch (error) {
      logDiagnostic('token usage line failed: $error');
      return;
    }
    logDiagnostic(line);
    if (!useTui) {
      io.writeln(config.redactionPipeline?.redact(line) ?? line);
    }
  }
}
