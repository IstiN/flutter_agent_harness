/// Auto-backgrounding of long foreground bash calls (gh-1835): at the
/// liveness threshold a still-running foreground command is CONVERTED to a
/// background shell job — never killed, never restarted. The same process
/// keeps running (it started as a registry job from the beginning), the
/// pending tool call resolves exactly once with the backgrounded result,
/// and the MODEL decides what happens next: end the turn and let the
/// settle wake it, keep doing other work, or stop the job and retry
/// differently (gh-2494: polling is not a branch — `bash_job output`
/// stays for a purposeful inspection only).
///
/// The conversion notice rides the TOOL RESULT only (the channel decision
/// in gh-1835): the result lands exactly where the model is already
/// waiting, with zero extra turn and zero extra tokens for a separate
/// steering notification. The settle notification stays armed for the
/// converted job, so the later completion still wakes the model through
/// the existing settle → reaction mechanism, and the headless drain
/// (`headless.shellJobDrainMs`) awaits the job like any other live job.
///
/// Threshold config: `waiting.autoBackgroundSeconds` (default
/// [defaultShellAutoBackgroundSeconds]; `0` is the kill switch — legacy
/// foreground behavior). Hosts without the `BackgroundShell` capability
/// keep the legacy behavior too: without jobs there is nothing to convert
/// to, so the call waits for its result (or its timeout) as before.
///
/// The module is pure Dart (no IO, no dart:io) — the text builder is the
/// single source of the model-facing conversion notice.
library;

import '../agent/stuck_tool.dart' show stuckBackgroundHandbackSentence;

/// Default liveness threshold for the auto-background conversion
/// (`waiting.autoBackgroundSeconds`; `0` disables the feature): about the
/// same order as the display-only liveness reminders
/// (`waiting.toolLivenessSeconds`), so the model learns about a long
/// operation from the tool result instead of a terminal hint.
const defaultShellAutoBackgroundSeconds = 60;

/// The backgrounded tool-result text for a call converted at the liveness
/// threshold: job id, elapsed, log path, and the SHORT inline guidance —
/// if the duration is unexpected, stop the job (`bash_job stop`) and
/// retry differently; otherwise continue other work or end the turn (the
/// settle wakes the model; gh-2494 — `bash_job output` stays for a
/// purposeful inspection, not a poll loop).
///
/// The text is anchored on [stuckBackgroundHandbackSentence] so the loop's
/// background-hand-back recognition (`_isBackgroundHandback`) classifies it
/// as a real conversion for the stuck supervisor and the budget ladder —
/// the same anchor the steering hand-back uses, without embedding the
/// ambiguous marker word alone.
///
/// [carriedTimeout] names the agent-set cap the job still honors (gh-1835
/// timeout interaction: an explicit `timeout` above the threshold carries
/// over to the background job as its upper bound); null when the call had
/// no timeout — the job then runs until it exits or is stopped.
String autoBackgroundHandbackText({
  required String jobId,
  required String logPath,
  required Duration elapsed,
  Duration? carriedTimeout,
}) {
  final capLine = carriedTimeout == null
      ? ''
      : 'Timeout cap: the job still honors its '
            '${carriedTimeout.inSeconds}s timeout.\n';
  return '$stuckBackgroundHandbackSentence$jobId — auto-backgrounded after '
      '${elapsed.inSeconds}s at the liveness threshold. The process was NOT '
      'restarted; the same process keeps running.\n'
      'Job: $jobId\n'
      'Log: $logPath\n'
      '$capLine'
      '\n'
      'If this duration is unexpected: stop the job (bash_job action: stop, '
      'id: $jobId) and retry with a different approach or a bounded '
      'timeout. Otherwise continue other work or end your turn — you will '
      'be notified when it finishes (a purposeful inspection rides '
      'bash_job action: output, id: $jobId; a poll loop does not).';
}
