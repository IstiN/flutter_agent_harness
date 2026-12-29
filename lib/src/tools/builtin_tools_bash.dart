/// The `bash` tool ([shellTool], a ported subset of pi's `tools/bash.ts`) and the `bash_job` tool ([bashJobTool]): foreground runs with transient-failure retries, the yield-aware job path, password-prompt detection wiring, and background-job status/output/stop actions. Split out of `builtin_tools.dart` to keep that file under the repo line gate; now a standalone library in the same facade family (cross-file privates promoted with `@internal`).
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../agent/agent_loop.dart';
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import '../approval/bash_interceptor.dart';
import '../approval/bash_shape_redaction.dart';
import '../cancel_token.dart';
import '../env/execution_env.dart';
import '../redact/redaction_types.dart';
import '../types.dart';

import 'bash_auto_background.dart';
import 'builtin_tools.dart';
import 'builtin_tools_truncate.dart';
import 'job_id_resolution.dart';
import 'password_prompt.dart';
import '../task/subagent_scope.dart';
import 'shell_jobs.dart';

typedef StringStringPair = (String, String?);

/// Maximum shell timeout: pi clamps at the int32 max milliseconds.
/// Internal: shared across the builtin_tools facade files.
@internal
const maxTimeoutMs = 2147483647;

/// Backoff between bash retry attempts.
/// Internal: shared across the builtin_tools facade files.
@internal
const bashRetryBackoff = Duration(seconds: 1);

/// Output-silence window before a pending password-ask match fires the
/// sheet (issue #367); parameterized for tests.
/// Internal: shared across the builtin_tools facade files.
@internal
const bashPasswordQuiet = Duration(milliseconds: 250);

// ---------------------------------------------------------------------------
// bash (ported subset of pi's tools/bash.ts)
// ---------------------------------------------------------------------------

Duration _resolveTimeout(num timeoutSeconds) {
  if (!timeoutSeconds.isFinite || timeoutSeconds <= 0) {
    throw StateError('Invalid timeout: must be a finite number of seconds');
  }
  final timeoutMs = (timeoutSeconds * 1000).round();
  if (timeoutMs > maxTimeoutMs) {
    throw StateError(
      'Invalid timeout: maximum is ${maxTimeoutMs / 1000} seconds',
    );
  }
  return Duration(milliseconds: timeoutMs);
}

String _appendStatus(String text, String status) {
  return text.isEmpty ? status : '$text\n\n$status';
}

/// The dash-only syntax failure markers (gh-2497): the exact stderr shapes
/// the POSIX shells (dash, busybox ash) emit when fed a bash-only
/// construct — `[[ ]]` is command-not-found, process substitution dies at
/// parse, and `${var,,}`-style expansions are `Bad substitution`. Matched
/// against the RAW failing output (before tail truncation — a marker at
/// the head of a huge log must still count as evidence).
const List<String> _shellSyntaxFailureMarkers = [
  '[: not found',
  'Syntax error: "(" unexpected',
  'Bad substitution',
];

/// The evidence-based hint text (gh-2497): appended to the bash tool's
/// failure verdict exactly when [_shellSyntaxFailureMarkers] matched the
/// actual failure output. Pure, flavor-agnostic — the marker IS the
/// evidence, on any host.
const String _shellSyntaxHintText =
    '[shell] That failure reads as a bash-only construct under a '
    'POSIX-only sh - rerun it wrapped in `bash -c \'...\'` when you need '
    'bash syntax ([[ ]], arrays, <( ), == in [ ]).';

/// The bash-only-syntax failure hint for [output] (a command's raw
/// stdout/stderr or an exec error's captures), or null when nothing in it
/// is dash-only syntax evidence. One hint even when several markers match.
String? bashShellSyntaxHint(String output) =>
    _shellSyntaxFailureMarkers.any(output.contains)
    ? _shellSyntaxHintText
    : null;

/// The runtime guidance line for [flavor] (gh-2497): names the actual
/// shell behind `sh -c` and teaches its limits once, at runtime — never a
/// static prompt blob. `unknown` teaches nothing (no guessed lessons).
String? shellFlavorGuidance(ShellFlavor flavor) => switch (flavor) {
  ShellFlavor.dash =>
    '[shell] `sh` here is dash: POSIX only - no `[[ ]]`, arrays, '
        "`<( )` or `==` in `[ ]`; wrap bash-only syntax in `bash -c '...'`.",
  ShellFlavor.busybox =>
    '[shell] `sh` here is busybox ash: POSIX only - no `[[ ]]`, arrays, '
        "`<( )` or `==` in `[ ]`; wrap bash-only syntax in `bash -c '...'`.",
  ShellFlavor.bash =>
    "[shell] `sh` here is bash (POSIX mode): bashisms mostly work but "
        "subtle differences remain - use `bash -c '...'` when you need full "
        'bash.',
  ShellFlavor.cmd =>
    "[shell] The `bash` tool here runs Windows cmd.exe (spawned as `cmd "
        "/c`): use %VAR% not \$VAR, bare `cd` prints the cwd (no `pwd`), "
        'double quotes mangle through the spawn layer (avoid them), expect '
        '`where`/`findstr`/`dir` instead of POSIX coreutils (`git grep` '
        'works); escape hatch: `powershell -Command <cmdlet>`.',
  ShellFlavor.unknown => null,
};

/// The gh-2497 one-shot guidance carrier for one [shellTool] instance:
/// probes the env's flavor lazily (null reporting = no capability, no
/// probe) and hands the guidance line out exactly once — the first
/// successful result appends it, later results stay clean.
final class _ShellGuidance {
  _ShellGuidance(ShellFlavorReporting? reporting)
    : _probe = reporting?.shellFlavor();

  final Future<ShellFlavor>? _probe;
  Future<String?>? _memo;
  bool _taken = false;

  /// The guidance line once, then always null.
  Future<String?> take() {
    if (_taken) return Future<String?>.value();
    _taken = true;
    return _memo ??= _resolve();
  }

  Future<String?> _resolve() async {
    final probe = _probe;
    if (probe == null) return null;
    try {
      return shellFlavorGuidance(await probe);
    } on Object {
      return null;
    }
  }
}

/// Extracts the effective timeout in whole seconds from a shell timeout
/// error message (`timeout: 0:00:30` — the shape both LocalShell and the
/// WASI sandbox emit), or null when no parseable duration is present.
/// Sub-second caps round up to 1 so the text never claims "after 0s".
int? timeoutSecondsFromMessage(String message) {
  final match = RegExp(
    r'timeout:\s*(\d+):(\d{1,2}):(\d{1,2})',
  ).firstMatch(message);
  if (match == null) return null;
  final seconds =
      int.parse(match.group(1)!) * 3600 +
      int.parse(match.group(2)!) * 60 +
      int.parse(match.group(3)!);
  return seconds > 0 ? seconds : 1;
}

/// The honest timeout status line (gh-1444 AC5): the model's own cap when
/// it passed one, else the shell's effective cap — the job's recorded exec
/// timeout, or the duration parsed from the exec error's
/// `timeout: <duration>` message — never "unknown seconds". When no cap is
/// recoverable at all the line states the timeout without inventing a
/// number.
String bashTimeoutStatus({
  num? timeoutArg,
  Duration? effectiveTimeout,
  String? errorMessage,
}) {
  if (timeoutArg != null) {
    return 'Command timed out after ${_formatTimeoutSeconds(timeoutArg)} '
        'seconds';
  }
  final seconds = effectiveTimeout?.inSeconds;
  if (seconds != null && seconds > 0) {
    return 'Command timed out after $seconds seconds';
  }
  final parsed = errorMessage == null
      ? null
      : timeoutSecondsFromMessage(errorMessage);
  if (parsed != null) {
    return 'Command timed out after $parsed seconds';
  }
  return 'Command timed out';
}

/// Renders a timeout argument the way the model passed it (whole numbers
/// stay whole, fractions keep their digits).
String _formatTimeoutSeconds(num seconds) {
  if (seconds == seconds.truncate()) {
    return '${seconds.truncate()}';
  }
  return '$seconds';
}

/// Foreground sleep deny threshold (issue #1349): a bare `sleep` longer
/// than this is rejected at call validation. A bare long sleep is never
/// legitimate foreground work — it parks the whole turn (steering and the
/// cancel path cannot reach the agent while the call stays open) — while
/// real long work (builds, test suites) keeps its foreground path.
const int maxForegroundSleepSeconds = 60;

/// One `sleep` duration argument: a plain number or a GNU-suffixed one
/// (`30`, `1.5s`, `2m`, `1h`, `7d`, case-insensitive).
final RegExp _sleepDurationArg = RegExp(
  r'^(\d+(?:\.\d+)?)([smhd]?)$',
  caseSensitive: false,
);

/// The total requested duration in seconds iff [command] is a BARE
/// `sleep <duration>…` (nothing but sleep and its duration arguments),
/// else null. Deliberately conservative (issue #1349): sleeps wrapped in
/// shell constructs are phase 2 — extend detection only if the deny data
/// shows the class survives.
///
/// Known false negatives — intentional phase-1 bypasses, recorded where
/// the deny data is collected (phase 2 candidates, dmtools-agents#767):
/// quoted durations (`sleep "300"`), env prefixes (`FOO=1 sleep 300`),
/// case variants (`SLEEP 300`), and trailing separators (`sleep 300;`).
double? bareForegroundSleepSeconds(String command) {
  final words = command.trim().split(RegExp(r'\s+'));
  if (words.first != 'sleep' || words.length < 2) return null;
  var total = 0.0;
  for (final word in words.skip(1)) {
    final match = _sleepDurationArg.firstMatch(word);
    if (match == null) return null;
    final value = double.parse(match.group(1)!);
    total += switch (match.group(2)!.toLowerCase()) {
      'm' => value * 60,
      'h' => value * 3600,
      'd' => value * 86400,
      _ => value, // '' | 's'
    };
  }
  return total;
}

/// The instructive validation denial for a bare long foreground `sleep`,
/// or null when the command may run in the foreground. The caller gates on
/// `timeout == null` (an explicit timeout is a deliberate bail cap — the
/// call unwinds there, steering and cancel included) and passes [canJob]
/// so the escape advice matches what the environment actually offers —
/// background advice would dead-end in a no-jobs host.
String? foregroundSleepDenial(String command, {required bool canJob}) {
  final seconds = bareForegroundSleepSeconds(command);
  if (seconds == null || seconds <= maxForegroundSleepSeconds) return null;
  final label = seconds == seconds.truncateToDouble()
      ? '${seconds.truncate()}'
      : '$seconds';
  final escape = canJob
      ? 'Re-run it with background: true: the command keeps running as a '
            'job, the job id returns immediately, and a settle '
            'notification wakes you when it finishes — end your turn and '
            'let it wake you instead of waiting.'
      : 'Background jobs are not supported in this environment; bound the '
            'wait with an explicit timeout (seconds) instead — the call '
            'unwinds at the cap, so steering and cancel can reach you.';
  return 'Denied: a bare foreground sleep of ${label}s parks the whole '
      'turn — owner steering and cancel cannot reach the agent while the '
      'call stays open. $escape Never poll in the foreground.';
}

/// Creates the `bash` tool: executes a shell command via [ExecutionEnv.exec]
/// and returns stdout followed by stderr, truncated to the last
/// [defaultToolMaxLines] lines / [defaultToolMaxBytes] bytes. A non-zero
/// exit code, timeout, or abort throws (the loop turns it into an error
/// tool result, pi semantics).
///
/// With [jobs] (and an environment implementing [BackgroundShell]) the tool
/// gains three background behaviors:
///
/// - `background: true` starts the command detached and returns immediately
///   with the job id; completion is reported back as a follow-up message,
///   and when only the job remains the model ends its turn — the notice
///   wakes it (gh-2494; `bash_job` inspection/stop stays for purposeful
///   use).
/// - Foreground runs still block, but a user steering message mid-run
///   (the loop's soft-yield token, see [currentYieldToken]) moves the command
///   into a background job WITHOUT killing it: the tool call answers with the
///   job id and a partial-output tail, and the user message is delivered at
///   the next step boundary.
/// - Auto-background (gh-1835): a foreground run still going after
///   [autoBackgroundAfter] (the liveness threshold, default
///   [defaultShellAutoBackgroundSeconds]; `Duration.zero` disables) is
///   CONVERTED to a background job — the same process keeps running, the
///   pending tool call resolves exactly once with the backgrounded result
///   (job id, elapsed, log path, inline guidance), and the model decides:
///   end the turn and let the settle wake it, or stop and retry
///   differently. An explicit `timeout` at or below the threshold keeps the
///   classic foreground path (the cap fires first, behavior unchanged); one
///   above the threshold carries over to the job as its cap. Hosts without
///   the jobs capability keep the legacy foreground behavior.
AgentTool shellTool(
  ExecutionEnv env, {
  ShellJobRegistry? jobs,
  Duration retryBackoff = bashRetryBackoff,
  PasswordPromptCallback? onPasswordPrompt,
  Duration passwordQuiet = bashPasswordQuiet,
  Duration autoBackgroundAfter = const Duration(
    seconds: defaultShellAutoBackgroundSeconds,
  ),

  /// The host's resolved redaction config for the shape interceptor
  /// (issue #1408 AC3, review 5456649624): the same `redact:` section
  /// steers command rewriting and result/job-log masking. Null = the
  /// default config (vendor shapes on) for direct tool users; the CLI
  /// passes its boot-resolved config (disabled when redaction is off).
  RedactionConfig? redactionConfig,

  /// Live snapshot of the values the host registered as secrets
  /// (`request_secret`, preconfig keys): those literals are EXEMPT from
  /// command rewriting so an approved value still materializes while the
  /// pipeline masks it in transcripts (review 5456649624).
  Set<String> Function()? approvedSecretLiterals,
}) {
  // Issue #2201: adoption (and its prompt line) rides the jobs capability
  // — no registry or a no-jobs environment teaches nothing.
  final canAdopt = jobs != null && jobs.isSupported;
  final ShellFlavorReporting? flavorReporting = switch (env) {
    final ShellFlavorReporting r => r,
    _ => null,
  };
  final shellGuidance = _ShellGuidance(flavorReporting);
  return AgentTool(
    name: bashToolName,
    label: 'bash',
    tier: ApprovalTier.exec,
    description: _shellToolDescription(
      autoBackgroundAfter,
      survivorAdoption: canAdopt,
    ),
    parameters: const {
      'type': 'object',
      'properties': {
        'command': {
          'type': 'string',
          'description': 'The bash command to execute',
        },
        'timeout': {
          'type': 'number',
          'description': 'Timeout in seconds (optional, no default timeout)',
        },
        'background': {
          'type': 'boolean',
          'description':
              'Run detached and return the job id immediately (optional, '
              'default false). Use for long-running commands.',
        },
        'stdin': {
          'type': 'string',
          'description':
              'Optional text written to the command\'s stdin right after '
              'start (a password/passphrase the USER supplied via the ask '
              'tool, or "y\\n"). Use when the command prompts for input, '
              'e.g. ssh-add or sudo. Never invent secrets — ask first.',
        },
      },
      'required': ['command'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final result = await _executeShellCall(
        env,
        jobs,
        arguments: arguments,
        cancelToken: cancelToken,
        retryBackoff: retryBackoff,
        onPasswordPrompt: onPasswordPrompt,
        passwordQuiet: passwordQuiet,
        autoBackgroundAfter: autoBackgroundAfter,
        redactionConfig: redactionConfig,
        approvedSecretLiterals: approvedSecretLiterals,
      );
      // gh-2497: the first successful result carries the shell-environment
      // guidance, appended AFTER the output (tail truncation keeps the
      // tail — a head-prefixed notice would be cut exactly when the output
      // is long, the _settledInlineResult lesson). Failures are coached by
      // the evidence-based syntax hint instead. The line rides the LAST
      // text block — a second content block breaks the tool-result
      // contract (`content.single` consumers, gh-2497 rework).
      final guidance = await shellGuidance.take();
      if (guidance == null) return result;
      final merged = [...result.content];
      var lastText = -1;
      for (var i = 0; i < merged.length; i++) {
        if (merged[i] is TextContent) lastText = i;
      }
      if (lastText >= 0) {
        final block = merged[lastText] as TextContent;
        merged[lastText] = TextContent(text: '${block.text}\n$guidance');
      } else {
        merged.add(TextContent(text: guidance));
      }
      return ToolExecutionResult(content: merged, terminate: result.terminate);
    },
  );
}

/// The `bash` tool description. The gh-1835 auto-background sentence joins
/// only when the threshold is armed (`Duration.zero` = the kill switch —
/// legacy foreground behavior, so the model must not be taught the
/// conversion it will never get). The #2201 adoption sentence joins only
/// when the jobs capability is live — hosts without it (web, mobile,
/// memory envs) must not be taught adoption either, which also keeps the
/// gh-1835 8192-token wiring fixture byte-identical (its memory env has
/// no jobs capability).
///
/// Token-budget note (gh-1835 CI): the description is priced into every
/// request estimate at 4 chars/token, and the host_agent_wiring telemetry
/// fixture runs a full 27-tool stack at an 8192-token window with ~13
/// tokens of headroom on main. The wording is deliberately tight — do not
/// expand it without re-checking that fixture.
String _shellToolDescription(
  Duration autoBackgroundAfter, {
  required bool survivorAdoption,
}) =>
    'Execute a bash command in the working directory; returns stdout and '
    'stderr, truncated to the last $defaultToolMaxLines lines or '
    '${defaultToolMaxBytes ~/ 1024}KB. Timeouts you '
    'set are retried automatically (${bashToolMaxRetries + 1} attempts '
    'total) as [bash attempt N]; environment-default timeouts fail once '
    'with the partial output. For long-running commands (builds, servers, '
    'watchers) pass background: true — you get the job id immediately and '
    'a notice when it finishes; when only the job remains, end your turn '
    '(bash_job inspects). A '
    'foreground command still running when the user sends a message is '
    'moved to a background job untouched (never killed).'
    '${autoBackgroundAfter > Duration.zero ? ' A command still running after ${autoBackgroundAfter.inSeconds}s is moved to a background job automatically (never restarted); carried timeouts are NOT auto-retried — retry if the completion notice reports a timeout.' : ''}'
    '${survivorAdoption ? ' A `cmd &`/nohup survivor of a call is adopted as a tracked job (completion reported; no captured output or exit code).' : ''}';

/// The `bash` tool call body ([shellTool]'s `execute`): parse the
/// arguments, then dispatch — `background: true` fast path, the bare-sleep
/// denial, or the foreground run. Split out of the [shellTool] closure so
/// the tool factory stays under the CRAP ratchet (crap4dart.yaml pins the
/// threshold at 12.0): the closure's decision points live in the small
/// helpers below, each independently covered by the bash tool tests.
Future<ToolExecutionResult> _executeShellCall(
  ExecutionEnv env,
  ShellJobRegistry? jobs, {
  required Map<String, dynamic> arguments,
  required CancelToken? cancelToken,
  required Duration retryBackoff,
  required PasswordPromptCallback? onPasswordPrompt,
  required Duration passwordQuiet,
  required Duration autoBackgroundAfter,
  required RedactionConfig? redactionConfig,
  required Set<String> Function()? approvedSecretLiterals,
}) async {
  cancelToken?.throwIfCancelled();
  final command = arguments['command'] as String;
  final (effectiveCommand, rewriteNotice) = _rewriteShellCommand(
    command,
    redactionConfig: redactionConfig,
    approvedSecretLiterals: approvedSecretLiterals,
  );
  final timeoutArg = arguments['timeout'] as num?;
  final timeout = timeoutArg == null ? null : _resolveTimeout(timeoutArg);
  final background = arguments['background'] as bool? ?? false;
  final stdinData = arguments['stdin'] as String?;
  final canJob = jobs != null && jobs.isSupported;

  // Voice mode forces background: true, but a host without detached jobs
  // (and any caller that asked for background there) cannot start a job.
  // Run the command in the foreground instead of failing the tool call.
  if (background && canJob) {
    return _startBackgroundBash(
      env,
      jobs,
      effectiveCommand,
      timeout: timeout,
      stdinData: stdinData,
      rewriteNotice: rewriteNotice,
    );
  }

  // Issue #1349: a bare long foreground sleep is rejected at call
  // validation — it parks the turn; background: true is the fix. An
  // explicit `timeout` is a deliberate bail cap (the call unwinds at
  // the cap, so steering and cancel reach the agent), not a park.
  final sleepDenial = _foregroundSleepDenialResult(
    command,
    timeout: timeout,
    canJob: canJob,
  );
  if (sleepDenial != null) return sleepDenial;

  return _runForegroundBashCall(
    env,
    jobs,
    effectiveCommand,
    stdinData: stdinData,
    timeout: timeout,
    timeoutArg: timeoutArg,
    cancelToken: cancelToken,
    retryBackoff: retryBackoff,
    onPasswordPrompt: onPasswordPrompt,
    passwordQuiet: passwordQuiet,
    autoBackgroundAfter: autoBackgroundAfter,
    rewriteNotice: rewriteNotice,
  );
}

/// Issue #1408 AC3: the shape interceptor rewrites recognized secret
/// SHAPES (and only those — key-like-but-unmatched text, e.g. a filename
/// the agent is creating, stays byte-identical) and the result notice
/// names every rewrite so the agent sees what changed instead of
/// discovering corruption by I/O error. Returns the effective command and
/// the rewrite notice (null when nothing matched).
///
/// gh-1952 display-only contract (I1 / AC5): this helper is the single
/// execution-feed seam — the foreground path, the yield-aware job path and
/// the `background: true` path all receive [command] from it, so ONE
/// argv-preservation property test over the tool pins all of them (see
/// `test/approval/bash_shape_redaction_test.dart` and the redaction e2e's
/// gh-1952 group). Redaction ON vs OFF is byte-identical for every
/// non-secret value; persisted-call replay (records reload as context,
/// never re-executed) and steering rewrites (soft-yield hands the SAME
/// process to a background job, gh-1835) cannot re-author argv.
StringStringPair _rewriteShellCommand(
  String command, {
  required RedactionConfig? redactionConfig,
  required Set<String> Function()? approvedSecretLiterals,
}) {
  final rewrite = redactBashCommandSecretShapes(
    command,
    config: redactionConfig ?? const RedactionConfig(),
    approvedLiterals: approvedSecretLiterals?.call() ?? const {},
  );
  return (rewrite?.command ?? command, rewrite?.notice);
}

/// The bare-long-sleep foreground denial ([foregroundSleepDenial]) as the
/// tool result, or null when the call may run in the foreground: the
/// denial applies only without `background: true` and only without an
/// explicit `timeout` (issue #1349 — a deliberate bail cap is not a park).
ToolExecutionResult? _foregroundSleepDenialResult(
  String command, {
  required Duration? timeout,
  required bool canJob,
}) {
  if (timeout != null) return null;
  final denial = foregroundSleepDenial(command, canJob: canJob);
  if (denial == null) return null;
  return ToolExecutionResult.text(denial);
}

/// The `background: true` fast path of [shellTool]: start the command as a
/// registry job and return the job id immediately (the completion notice
/// and `bash_job` management are the model's follow-up handles). Without
/// the jobs capability the honest degradation text returns instead.
Future<ToolExecutionResult> _startBackgroundBash(
  ExecutionEnv env,
  ShellJobRegistry? jobs,
  String command, {
  required Duration? timeout,
  required String? stdinData,
  required String? rewriteNotice,
}) async {
  if (jobs == null || !jobs.isSupported) {
    return ToolExecutionResult.text(
      'Background execution is not supported in this environment — '
      'run the command in the foreground with an explicit timeout.',
    );
  }
  final entry = await jobs.start(
    command,
    options: ShellExecOptions(
      cwd: env.cwd,
      timeout: timeout,
      // gh-1455: no caller cancel token — a background job outlives
      // this call and is stopped through `bash_job stop` only; the
      // registry firewalls stray tokens too.
      stdinData: stdinData,
    ),
  );
  return ToolExecutionResult.text(
    '${rewriteNotice == null ? '' : '$rewriteNotice\n'}'
    'Started background job ${entry.id}.\n'
    'Log: ${entry.logPath}\n'
    'You will be notified when it finishes; when only this job remains, '
    'do other work or end your turn — the notice wakes you, so never '
    'sleep or poll in a loop. bash_job (action: status | output | stop) '
    'is for a purposeful inspection or stop.',
  );
}

/// The gh-1835 auto-background gate: with the jobs capability and the
/// threshold armed (and a timeout that cannot fire before it) the
/// foreground call runs as a registry job from the start, so the
/// conversion at the threshold changes NOTHING about the process — same
/// pid/group/log, no re-execution. `autoBackgroundAfter == Duration.zero`
/// is the kill switch (legacy foreground behavior).
bool _autoBackgroundActive(
  bool canJob,
  Duration autoBackgroundAfter,
  Duration? timeout,
) =>
    canJob &&
    autoBackgroundAfter > Duration.zero &&
    (timeout == null || timeout > autoBackgroundAfter);

/// The foreground run dispatch: with the jobs capability and either a
/// yield token (steering) or the gh-1835 auto-background threshold armed,
/// the command runs through the yield-aware job path ([_shellViaJob]) so it
/// can move to the background mid-flight untouched; otherwise the classic
/// inline exec ([_runForegroundBash]) runs it.
Future<ToolExecutionResult> _runForegroundBashCall(
  ExecutionEnv env,
  ShellJobRegistry? jobs,
  String command, {
  required String? stdinData,
  required Duration? timeout,
  required num? timeoutArg,
  required CancelToken? cancelToken,
  required Duration retryBackoff,
  required PasswordPromptCallback? onPasswordPrompt,
  required Duration passwordQuiet,
  required Duration autoBackgroundAfter,
  required String? rewriteNotice,
}) {
  final canJob = jobs != null && jobs.isSupported;
  final autoConvertActive = _autoBackgroundActive(
    canJob,
    autoBackgroundAfter,
    timeout,
  );

  // Yield-aware foreground run: executed as a job from the start so a
  // steering message can move it to the background mid-flight without
  // killing the process. Settled before any yield → identical result to
  // the classic inline path. With auto-background armed the same path
  // also converts at the liveness threshold — with or without a yield
  // token.
  if (canJob && (currentYieldToken() != null || autoConvertActive)) {
    return _shellViaJob(
      env,
      jobs,
      command,
      stdinData: stdinData,
      timeout: timeout,
      timeoutArg: timeoutArg,
      cancelToken: cancelToken,
      yieldToken: currentYieldToken(),
      autoBackgroundAfter: autoConvertActive ? autoBackgroundAfter : null,
      onPasswordPrompt: onPasswordPrompt,
      passwordQuiet: passwordQuiet,
      rewriteNotice: rewriteNotice,
    );
  }

  return _runForegroundBash(
    env,
    jobs,
    command,
    timeout: timeout,
    timeoutArg: timeoutArg,
    cancelToken: cancelToken,
    stdinData: stdinData,
    retryBackoff: retryBackoff,
    rewriteNotice: rewriteNotice,
  );
}

/// The inline foreground bash run with transient-failure retry: a
/// timeout-class failure (the model's own cap, or an outer future cap on a
/// hung transport) is retried up to [bashToolMaxRetries] times — a hung
/// network call should be retried, not fail the turn (user report: a
/// stalled `gh` API call killed the whole run). Aborts and real command
/// failures (non-zero exit, exec errors) are never retried. Every retry
/// lands in the result as a `[bash attempt N]` notice so the model knows
/// earlier attempts hung or timed out.
///
/// With the jobs capability, live processes the script left behind
/// (issue #2201: `cmd &`, nohup) are adopted into the registry before the
/// verdict is rendered — including on the non-zero-exit path — and ONE
/// adoption notice rides the result either way.
Future<ToolExecutionResult> _runForegroundBash(
  ExecutionEnv env,
  ShellJobRegistry? jobs,
  String command, {
  required Duration? timeout,
  required num? timeoutArg,
  required CancelToken? cancelToken,
  required String? stdinData,
  required Duration retryBackoff,
  String? rewriteNotice,
}) async {
  final notices = <String>[?rewriteNotice];
  for (var attempt = 1; ; attempt++) {
    final canRetry = attempt <= bashToolMaxRetries;
    final Result<ShellExecResult, ExecutionError> result;
    try {
      result = await env.exec(
        command,
        options: ShellExecOptions(
          cwd: env.cwd,
          timeout: timeout,
          cancelToken: cancelToken,
          stdinData: stdinData,
        ),
      );
    } on TimeoutException {
      // An outer layer's future cap fired (transport hang); the exec
      // itself never answered.
      if (!canRetry) rethrow;
      notices.add(
        '[bash attempt $attempt/${bashToolMaxRetries + 1} hung — '
        'retrying]',
      );
      await Future<void>.delayed(retryBackoff);
      continue;
    }

    if (result.isErr) {
      final error = result.errorOrNull!;
      // A timeout/cancel is an Err, not a ShellExecResult. Adopt its
      // survivors here too, before a retry or failure throw can discard
      // the process evidence (issue #2276).
      await _adoptExecSurvivors(jobs, command, error.survivors, notices);
      final retryNotice = _execRetryNotice(
        error,
        timeoutArg: timeoutArg,
        attempt: attempt,
        canRetry: canRetry,
      );
      if (retryNotice != null) {
        notices.add(retryNotice);
        await Future<void>.delayed(retryBackoff);
        continue;
      }
      throw _bashFailureError(error, notices, timeoutArg);
    }

    final execResult = result.valueOrNull!;
    // Issue #2201: adopt survivors BEFORE the exit-code verdict — a
    // script may leave live children behind a failing exit too. The
    // notice joins the retry notices so it rides both the success text
    // and any failure throw below.
    await _adoptExecSurvivors(jobs, command, execResult.survivors, notices);
    final rawOutput = _bashOutput(execResult);
    if (execResult.exitCode != 0) {
      var verdict = _appendStatus(
        '${_retryNoticePrefix(notices)}${_truncateBashOutput(rawOutput)}',
        'Command exited with code ${execResult.exitCode}',
      );
      // gh-2497: the hint matches the RAW output (pre-truncation) so a
      // marker at the head of a huge log still counts as evidence.
      final syntaxHint = bashShellSyntaxHint(rawOutput);
      if (syntaxHint != null) verdict = _appendStatus(verdict, syntaxHint);
      throw StateError(verdict);
    }
    final output = _truncateBashOutput(rawOutput);
    final text = output.isEmpty ? '(no output)' : output;
    return ToolExecutionResult.text('${_retryNoticePrefix(notices)}$text');
  }
}

/// The retry notice for a retryable exec Err, or null when the failure is
/// final. Two retry classes (issue #2415 + gh-1444 C5):
///
/// - a timeout the MODEL passed is a transient-failure candidate (a hung
///   network call under a deliberate bail cap) and is retried; a
///   SHELL-default timeout (no timeout argument) is the harness's own cap
///   firing — re-running a long command up to 3× parks the turn ("looked
///   stuck"), so it fails once with the honest text and the captured
///   partial output;
/// - fd-table exhaustion (EMFILE) gets exactly ONE retry after a settle
///   beat, because drains that are mid-flight when the first spawn hits
///   the limit often finish within it. A second EMFILE is a hard
///   environmental wall — the typed fd-pressure text (operational, no
///   "uncaught exception" mislabel) reports it as-is.
String? _execRetryNotice(
  ExecutionError error, {
  required num? timeoutArg,
  required int attempt,
  required bool canRetry,
}) {
  if (error.code == ExecutionErrorCode.fdExhausted) {
    if (!canRetry || attempt != 1) return null;
    return '[bash attempt $attempt hit fd pressure (too many open files) '
        '— retrying once]';
  }
  if (error.code == ExecutionErrorCode.timeout &&
      canRetry &&
      timeoutArg != null) {
    return '[bash attempt $attempt/${bashToolMaxRetries + 1} timed out'
        ' after ${timeoutArg}s — '
        'retrying]';
  }
  return null;
}

/// The user-visible error for a non-retryable bash exec failure. A
/// dash-only syntax marker in the error's captures or message (gh-2497)
/// appends the evidence-based `bash -c` hint — the same coaching the
/// exit-code verdict gets.
StateError _bashFailureError(
  ExecutionError error,
  List<String> notices,
  num? timeoutArg,
) {
  // gh-1053 (review rework): a killed call's error carries the captured
  // partial output — render it so the model sees WHERE the call stalled,
  // not just the verdict.
  final syntaxHint = bashShellSyntaxHint(
    '${error.stdout}\n${error.stderr}\n${error.message}',
  );
  StateError finish(String message) => syntaxHint == null
      ? StateError(message)
      : StateError(_appendStatus(message, syntaxHint));
  return switch (error.code) {
    ExecutionErrorCode.aborted => finish(
      _bashFailureWithCapture(error, _appendStatus('', 'Command aborted')),
    ),
    ExecutionErrorCode.timeout => finish(
      _bashFailureWithCapture(
        error,
        _appendStatus(
          _retryNoticePrefix(notices),
          bashTimeoutStatus(
            timeoutArg: timeoutArg,
            errorMessage: error.message,
          ),
        ),
      ),
    ),
    _ => finish('${_retryNoticePrefix(notices)}$error'),
  };
}

/// The issue #2201 adoption step of the inline foreground run: hand the
/// exec's survivors to the registry and surface ONE adoption notice in
/// the result notices. No-op without the jobs capability or when the
/// scan found nothing. Split out so [_runForegroundBash] stays under the
/// CRAP ratchet.
Future<void> _adoptExecSurvivors(
  ShellJobRegistry? jobs,
  String command,
  List<ShellSurvivor> survivors,
  List<String> notices,
) async {
  if (jobs == null || !jobs.isSupported || survivors.isEmpty) return;
  final adopted = await jobs.adoptSurvivors(command, survivors, notify: false);
  if (adopted.isNotEmpty) {
    notices.add(adoptedSurvivorsNoticeText(adopted, source: command));
  }
}

/// Appends the killed call's partial capture (stderr after stdout, each
/// tail-truncated to the tool budget) to a bash failure message.
String _bashFailureWithCapture(ExecutionError error, String message) {
  final parts = <String>[
    if (error.stdout.isNotEmpty)
      '--- partial stdout ---\n${_truncateBashOutput(error.stdout)}',
    if (error.stderr.isNotEmpty)
      '--- partial stderr ---\n${_truncateBashOutput(error.stderr)}',
  ];
  return parts.isEmpty ? message : '$message\n${parts.join('\n')}';
}

/// Joins exec stdout and stderr (stderr after stdout).
String _bashOutput(ShellExecResult execResult) {
  final parts = <String>[
    if (execResult.stdout.isNotEmpty) execResult.stdout,
    if (execResult.stderr.isNotEmpty) execResult.stderr,
  ];
  return parts.join('\n');
}

/// Truncates command output to the tail, annotating what was cut.
String _truncateBashOutput(String output) {
  final truncation = truncateTail(output);
  if (!truncation.truncated) return output;
  final startLine = truncation.totalLines - truncation.outputLines + 1;
  final endLine = truncation.totalLines;
  var notice =
      '\n\n[Showing lines $startLine-$endLine of ${truncation.totalLines}';
  if (truncation.truncatedBy == TruncatedBy.bytes) {
    notice += ' (${formatToolSize(defaultToolMaxBytes)} limit)';
  }
  return '${truncation.content}$notice.]';
}

/// Prepends the retry notices (if any) to a tool result so the model sees
/// that earlier attempts hung or timed out before this one succeeded.
String _retryNoticePrefix(List<String> notices) =>
    notices.isEmpty ? '' : '${notices.join('\n')}\n';

/// The yield-aware foreground bash path: the command runs as a registry job
/// from the start; settling before the yield token fires produces the
/// classic inline result, a yield moves it to the background untouched, and
/// — when [autoBackgroundAfter] is armed (gh-1835) — a run still going at
/// the liveness threshold converts to the background with the
/// backgrounded tool result while the process keeps running untouched.
Future<ToolExecutionResult> _shellViaJob(
  ExecutionEnv env,
  ShellJobRegistry jobs,
  String command, {
  String? stdinData,
  required Duration? timeout,
  required num? timeoutArg,
  required CancelToken? cancelToken,
  required CancelToken? yieldToken,
  required Duration? autoBackgroundAfter,
  PasswordPromptCallback? onPasswordPrompt,
  required Duration passwordQuiet,
  String? rewriteNotice,
}) async {
  // Live stdin + password-ask detection (issue #367): the channel keeps
  // the pipe open so an answer reaches the RUNNING process; the detector
  // watches the live output stream and, on a password ask, calls the host
  // (the masked sheet) and writes the answer through the channel. The
  // password itself never appears in the transcript — only in the sheet.
  final channel = onPasswordPrompt == null ? null : LiveStdinChannel();
  final detector = onPasswordPrompt == null
      ? null
      : PasswordPromptDetector(
          onPrompt: (title) async {
            final answer = await onPasswordPrompt(title);
            channel!.write('${answer ?? ''}\n');
          },
          quiet: passwordQuiet,
        );
  final entry = await jobs.start(
    command,
    options: ShellExecOptions(
      cwd: env.cwd,
      timeout: timeout,
      // gh-1455: no caller cancel token — the job must survive a run
      // abort; the run unwind below hands it to the background instead.
      stdinData: stdinData,
      liveStdin: channel,
    ),
  );
  final outputSub = detector == null
      ? null
      : entry.job.output.listen(detector.feed);
  try {
    return await _awaitJobOutcome(
      env,
      jobs,
      entry,
      yieldToken,
      cancelToken: cancelToken,
      timeoutArg: timeoutArg,
      rewriteNotice: rewriteNotice,
      autoBackgroundAfter: autoBackgroundAfter,
    );
  } finally {
    await outputSub?.cancel();
    detector?.dispose();
  }
}

/// The three ways [_awaitJobOutcome]'s race can resolve.
enum _JobOutcome {
  /// The job settled: classic inline result (the settle notice is
  /// suppressed — the result is already here).
  settled,

  /// The yield/cancel token fired: the existing hand-back (steering, run
  /// abort, or supervisor follow-up classification).
  unwound,

  /// The gh-1835 liveness threshold fired: the conversion — the job keeps
  /// running in the background and the tool call answers with the
  /// backgrounded result (settle notice stays armed).
  converted,
}

Future<ToolExecutionResult> _awaitJobOutcome(
  ExecutionEnv env,
  ShellJobRegistry jobs,
  ShellJobEntry entry,
  CancelToken? yieldToken, {
  CancelToken? cancelToken,
  required num? timeoutArg,
  String? rewriteNotice,
  Duration? autoBackgroundAfter,
}) async {
  // The gh-1835 conversion timer: fires once at the liveness threshold.
  // Cancelled the moment the race resolves, so a settled/unwound call can
  // never be converted afterwards (exactly-once resolution).
  final conversion = Completer<void>();
  final conversionTimer = autoBackgroundAfter == null
      ? null
      : Timer(autoBackgroundAfter, conversion.complete);
  _JobOutcome outcome;
  try {
    outcome = await Future.any<_JobOutcome>([
      entry.settled.then((_) => _JobOutcome.settled),
      // gh-1455: the RUN aborting (Agent.abort, the idle watchdog) must not
      // kill the job either — it unwinds this call exactly like a yield,
      // handing the still-running process to the background.
      if (yieldToken != null)
        yieldToken.onCancel.then((_) => _JobOutcome.unwound),
      if (cancelToken != null)
        cancelToken.onCancel.then((_) => _JobOutcome.unwound),
      if (conversionTimer != null)
        conversion.future.then((_) => _JobOutcome.converted),
    ]);
  } finally {
    conversionTimer?.cancel();
  }

  switch (outcome) {
    case _JobOutcome.converted:
      return _autoBackgroundResult(entry, rewriteNotice: rewriteNotice);
    case _JobOutcome.unwound:
      return _backgroundHandbackResult(
        env,
        jobs,
        entry,
        yieldToken,
        cancelToken: cancelToken,
        rewriteNotice: rewriteNotice,
      );
    case _JobOutcome.settled:
      return _settledInlineResult(
        env,
        entry,
        timeoutArg: timeoutArg,
        rewriteNotice: rewriteNotice,
      );
  }
}

/// The gh-1835 conversion branch: the pending tool call resolves with the
/// backgrounded result (job id, elapsed, log path, inline guidance). The
/// settle notification is deliberately NOT suppressed — the model chose (or
/// defaulted to) waiting on the settle, and the headless drain still sees
/// the job.
Future<ToolExecutionResult> _autoBackgroundResult(
  ShellJobEntry entry, {
  String? rewriteNotice,
}) async {
  final elapsed = DateTime.now().difference(entry.startedAt);
  final text = autoBackgroundHandbackText(
    jobId: entry.id,
    logPath: entry.logPath,
    elapsed: elapsed,
    carriedTimeout: entry.timeout,
  );
  return ToolExecutionResult.text(
    rewriteNotice == null ? text : '$rewriteNotice\n$text',
  );
}

/// gh-1455: the supervisor's cancel_retry cancel (StuckCallFollowUp on the
/// CALL token) is a cancel-and-RETRY, not a background conversion — this
/// predicate tells that case apart from a run abort / steering yield.
bool _isSupervisorAbort(CancelToken? cancelToken, CancelToken? yieldToken) =>
    cancelToken != null &&
    cancelToken.isCancelled &&
    cancelToken.cancelReason is StuckCallFollowUp &&
    !(yieldToken?.isCancelled ?? false);

/// The unwound-call branch of [_awaitJobOutcome]: the supervisor's
/// cancel-retry fails the call exactly like the pre-gh-1455 token-kill did
/// (so the supervisor reclassifies the attempt and retries) — but the job
/// itself keeps running (the gh-1455 firewall keeps caller tokens out of
/// job space). Every other unwind hands the still-running job to the
/// background with an honest summary.
Future<ToolExecutionResult> _backgroundHandbackResult(
  ExecutionEnv env,
  ShellJobRegistry jobs,
  ShellJobEntry entry,
  CancelToken? yieldToken, {
  CancelToken? cancelToken,
  String? rewriteNotice,
}) async {
  if (_isSupervisorAbort(cancelToken, yieldToken)) {
    final log = await env.readTextFile(entry.logPath);
    var output = log.isErr ? '' : log.valueOrNull!;
    if (output.endsWith('\n')) {
      output = output.substring(0, output.length - 1);
    }
    throw StateError(_appendStatus(output, 'Command aborted'));
  }
  // gh-1455: the supervisor cancels the CALL token (StuckCallFollowUp)
  // while steering cancels the phase yield — a cancel from either means
  // the handback must name its real cause, so check both reasons.
  final supervisorMoved =
      yieldToken?.cancelReason is StuckCallFollowUp ||
      (cancelToken?.cancelReason is StuckCallFollowUp);
  final tail = await jobs.tail(entry.id, maxLines: 20);
  final handback = stuckBackgroundHandbackText(
    jobId: entry.id,
    logPath: entry.logPath,
    supervisorMoved: supervisorMoved,
    partialOutput: tail,
  );
  return ToolExecutionResult.text(
    rewriteNotice == null ? handback : '$rewriteNotice\n$handback',
  );
}

/// The settled-inline branch of [_awaitJobOutcome]: report exactly like
/// the synchronous path and suppress the registry's settle notification
/// (the result is already here).
Future<ToolExecutionResult> _settledInlineResult(
  ExecutionEnv env,
  ShellJobEntry entry, {
  required num? timeoutArg,
  String? rewriteNotice,
}) async {
  entry.suppressSettleNotification();
  final log = await env.readTextFile(entry.logPath);
  // The log file is newline-terminated; the inline result is not.
  var rawOutput = log.isErr ? '' : log.valueOrNull!;
  if (rawOutput.endsWith('\n')) {
    rawOutput = rawOutput.substring(0, rawOutput.length - 1);
  }
  // Issue #1408 AC3 (review 5456649624): the notice rides AFTER
  // tail-truncation — truncateTail keeps the TAIL, so a head-prefixed
  // notice is cut exactly when the output is long enough to truncate,
  // silently defeating the "the agent sees the rewrite" contract.
  final truncation = truncateTail(rawOutput);
  var output = !truncation.truncated
      ? rawOutput
      : '${truncation.content}\n\n[Showing lines '
            '${truncation.totalLines - truncation.outputLines + 1}-'
            '${truncation.totalLines} of ${truncation.totalLines}.]';
  if (rewriteNotice != null) output = '$rewriteNotice\n$output';
  return _settledOutcome(
    entry,
    output,
    timeoutArg: timeoutArg,
    // gh-2497: the hint matches the RAW log (pre-truncation) so a marker
    // at the head of a huge job log still counts as evidence.
    syntaxHint: bashShellSyntaxHint(rawOutput),
  );
}

/// The settled-job verdict: timeout / cancel / non-zero exit all throw the
/// evidence-carrying StateError the bash contract has always had. A
/// non-null [syntaxHint] (gh-2497: dash-only syntax evidence in the job
/// log) rides the non-zero-exit verdict only.
ToolExecutionResult _settledOutcome(
  ShellJobEntry entry,
  String output, {
  required num? timeoutArg,
  String? syntaxHint,
}) {
  final exitCode = entry.exitCode ?? -1;
  if (entry.stopReason == 'timeout') {
    throw StateError(
      _appendStatus(
        output,
        bashTimeoutStatus(
          timeoutArg: timeoutArg,
          effectiveTimeout: entry.timeout,
        ),
      ),
    );
  }
  if (entry.stopReason == 'cancelled') {
    throw StateError(_appendStatus(output, 'Command aborted'));
  }
  if (exitCode != 0) {
    var verdict = _appendStatus(output, 'Command exited with code $exitCode');
    if (syntaxHint != null) verdict = _appendStatus(verdict, syntaxHint);
    throw StateError(verdict);
  }
  return ToolExecutionResult.text(output.isEmpty ? '(no output)' : output);
}

/// Creates the `bash_job` tool: inspect and stop the session's background
/// shell jobs (see [ShellJobRegistry]).
AgentTool bashJobTool(ShellJobRegistry jobs) {
  return AgentTool(
    name: 'bash_job',
    label: 'bash job',
    // `stop` kills a process, so the whole tool sits at the write tier
    // (task_send precedent); status/output are plain reads.
    tier: ApprovalTier.write,
    description:
        'Manage background shell jobs (from bash background: true, and '
        'adopted cmd & / nohup survivors). Waiting on a job is passive: '
        'when only the job remains, end your turn — the settle notice '
        'wakes you; do not sleep or poll in a loop. Actions: "status" '
        'lists running + last 20 exited (all: true = every job; id = '
        'one), "output" tails a log (id, lines), "stop" kills a running '
        'job (id) — use status/output for a purposeful inspection (new '
        'evidence, an unexpected job), not as a wait loop.',
    parameters: const {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['status', 'output', 'stop'],
          'description': 'What to do with the job(s)',
        },
        'id': {
          'type': 'string',
          'description': 'The job id (e.g. sh-1); required for output/stop',
        },
        'lines': {
          'type': 'number',
          'description': 'Log tail size for output (default 50)',
        },
        'all': {
          'type': 'boolean',
          'description': 'status without id: list every exited job too',
        },
      },
      'required': ['action'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final action = arguments['action'] as String;
      final id = arguments['id'] as String?;
      final lines = (arguments['lines'] as num?)?.toInt();
      final all = arguments['all'] as bool? ?? false;
      return switch (action) {
        'status' => _bashJobStatusResult(jobs, id, all: all),
        'output' => await _bashJobOutputResult(jobs, id, lines),
        'stop' => await _bashJobStopResult(jobs, id),
        _ => throw StateError('unknown bash_job action: $action'),
      };
    },
  );
}

/// How many exited jobs the no-id `status` listing shows beyond the running
/// ones (gh-1438 AC3 — the production storm dumped 1600+ exited rows).
const _statusExitedLimit = 20;

ToolExecutionResult _bashJobStatusResult(
  ShellJobRegistry jobs,
  String? id, {
  required bool all,
}) => id == null
    ? _bashJobStatusListing(jobs, all)
    : _bashJobStatusLookup(jobs, id);

/// The no-id `status` listing: every running job, plus the most recent
/// exited ones up to [_statusExitedLimit] unless [all] — gh-1438 AC3, the
/// production storm dumped 1600+ exited rows.
ToolExecutionResult _bashJobStatusListing(ShellJobRegistry jobs, bool all) {
  final everything = jobs.jobs;
  if (everything.isEmpty) {
    return ToolExecutionResult.text('No background jobs this session.');
  }
  // gh-1459 ask #4: a no-id status sweep is the model looking at every
  // running job — each counts as a probe for the headless drain's
  // liveness leg.
  for (final entry in everything) {
    if (entry.isRunning) entry.markProbed();
  }
  if (all) {
    return ToolExecutionResult.text(
      everything.map(_shellJobStatusLine).join('\n'),
    );
  }
  final running = [
    for (final entry in everything)
      if (entry.isRunning) entry,
  ];
  final exited = [
    for (final entry in everything)
      if (!entry.isRunning) entry,
  ]..sort(_bySettledDescending);
  final shown = exited.take(_statusExitedLimit).toList();
  final lines = [
    ...running.map(_shellJobStatusLine),
    ...shown.map(_shellJobStatusLine),
    if (exited.length > shown.length)
      '… ${exited.length - shown.length} more exited job(s) not shown '
          '(${exited.length} exited total, logs stay in .fah/bash_jobs/) — '
          'pass all: true to list every job.',
  ];
  return ToolExecutionResult.text(lines.join('\n'));
}

/// The with-id `status` result. gh-1459 ask #4: a status probe of a
/// resolved job counts as liveness for the headless drain's liveness leg.
ToolExecutionResult _bashJobStatusLookup(ShellJobRegistry jobs, String id) {
  final lookup = jobs.lookup(id);
  switch (lookup) {
    case ShellJobHit(:final entry):
      entry.markProbed();
    case ShellJobNearMiss(:final entry):
      entry.markProbed();
    case ShellJobPrefixAmbiguous():
    case ShellJobUnknownId():
  }
  return switch (lookup) {
    ShellJobHit(:final entry) => ToolExecutionResult.text(
      _shellJobStatusLine(entry),
    ),
    ShellJobNearMiss(:final entry) => ToolExecutionResult.text(
      '${_staleIdNote(lookup.id, entry.id)}\n'
      '${_shellJobStatusLine(entry)}\n'
      '${_resolvedStateLine(entry)}',
    ),
    ShellJobPrefixAmbiguous(:final entries) => ToolExecutionResult.text(
      _ambiguousText(lookup.id, entries),
    ),
    ShellJobUnknownId(:final closestIds) => ToolExecutionResult.text(
      _unknownIdText(
        jobs,
        lookup.id,
        closestIds,
        gcNote: _statusUnknownText(jobs, lookup.id, closestIds),
      ),
    ),
  };
}

/// The `status` unknown-id flow: malformed ids dead-end with the shortest
/// error (E3), GC'd ids render the honest compacted note, everything else
/// gets the plain closest-ids result (AC2).
String _statusUnknownText(
  ShellJobRegistry jobs,
  String id,
  List<String> closestIds,
) {
  if (parseShellJobIdParts(id) == null) {
    throw StateError('unknown background job: $id');
  }
  return _unknownIdText(jobs, id, closestIds, gcNote: _gcStatusNote(jobs, id));
}

Future<ToolExecutionResult> _bashJobOutputResult(
  ShellJobRegistry jobs,
  String? id,
  int? lines,
) async {
  if (id == null) throw StateError('bash_job output requires an id');
  final maxLines = lines ?? 50;
  final lookup = jobs.lookup(id);
  switch (lookup) {
    case ShellJobHit(:final entry):
      // gh-1459 ask #4: reading the job's log is the model probing it —
      // it counts as liveness for the drain's liveness leg.
      entry.markProbed();
      // Issue #2201 AC3 / #2265: adopted jobs with no harness log keep
      // the honest adopted-explanation; a boot re-adopted native job
      // (kept id ⇒ derivable log) tails its real file like any native
      // job.
      if (entry.isAdopted) {
        return _adoptedOutputResult(jobs, entry, maxLines);
      }
      return ToolExecutionResult.text(
        await _exactOutputText(jobs, entry, maxLines),
      );
    case ShellJobNearMiss(:final entry):
      entry.markProbed();
      final tail = await jobs.tail(entry.id, maxLines: maxLines);
      return ToolExecutionResult.text(
        '${_staleIdNote(lookup.id, entry.id)}\n'
        '${tail.isEmpty ? '(no output yet)' : tail}\n'
        '${_resolvedStateLine(entry)}',
      );
    case ShellJobPrefixAmbiguous(:final entries):
      return ToolExecutionResult.text(_ambiguousText(lookup.id, entries));
    case ShellJobUnknownId(:final closestIds):
      return _unknownOutputResult(jobs, lookup.id, closestIds, maxLines);
  }
}

/// The `bash_job output` answer for an adopted job (issue #2201 AC3,
/// #2265): a foreign survivor (or a log deleted since adoption —
/// `tailFromLog` returns null) gets the adopted-explanation, never an
/// empty-log reading; a native-identifiable job tails its real harness
/// log under the same line cap as the native path.
Future<ToolExecutionResult> _adoptedOutputResult(
  ShellJobRegistry jobs,
  ShellJobEntry entry,
  int maxLines,
) async {
  final logPath = entry.logPath;
  final tail = logPath.isEmpty
      ? null
      : await jobs.tailFromLog(logPath, maxLines: maxLines);
  if (tail == null) {
    return ToolExecutionResult.text(adoptedJobOutputText(entry));
  }
  return ToolExecutionResult.text(
    '${tail.isEmpty ? '(no output)' : tail}\n'
    'Tail of $logPath — the harness log captured by the original run '
    '(adopted; no exit code — not our child).',
  );
}

/// The unknown-id `output` flow: malformed ids dead-end with the shortest
/// error (E3), GC'd ids fall back to the on-disk log while it exists (AC4)
/// or degrade to the clean error once it is gone (E2), and everything else
/// gets the plain closest-ids result (AC2).
Future<ToolExecutionResult> _unknownOutputResult(
  ShellJobRegistry jobs,
  String id,
  List<String> closestIds,
  int maxLines,
) async {
  if (parseShellJobIdParts(id) == null) {
    throw StateError('unknown background job: $id');
  }
  final gcPath = jobs.prunedLogPath(id);
  if (gcPath != null) {
    final tail = await jobs.tailFromLog(gcPath, maxLines: maxLines);
    if (tail == null) throw StateError('unknown background job: $id');
    return ToolExecutionResult.text(
      'Job $id already exited; its log was compacted out of the registry. '
      'Tail from disk:\n'
      '${tail.isEmpty ? '(no output)' : tail}',
    );
  }
  return ToolExecutionResult.text(_unknownIdText(jobs, id, closestIds));
}

/// Issue #2201: the pre-stop honest wording for a job that is already
/// done — an adopted job has no exit code to report (liveness-only), a
/// registry-native job reports its real one. Null when [entry] still
/// runs (the caller proceeds to stop it).
ToolExecutionResult? _alreadyFinishedStopResult(
  ShellJobEntry entry,
  String id,
) {
  if (entry.isRunning) return null;
  return ToolExecutionResult.text(
    entry.isAdopted
        ? '$id already exited (adopted — liveness-only, no exit code)'
        : '$id already finished (exit code ${entry.exitCode})',
  );
}

/// Issue #2201 r3: `ShellJobEntry.stop` re-verifies the #478 start tag
/// before signaling. When the guard refused — the process was already
/// gone, or its pid was recycled onto a stranger — nothing was signaled,
/// so "Stopped" would be a lie. Null when the stop ran normally.
ToolExecutionResult? _refusedAdoptedStopResult(ShellJobEntry entry, String id) {
  // gh-2413: the pid's identity could not be verified (no start tag ever
  // recorded) — nothing was signaled and the job keeps running; the
  // honest answer names the refusal and the manual way out.
  if (entry.isAdopted && entry.isRunning && entry.stopRefused) {
    return ToolExecutionResult.text(
      '$id NOT stopped: its pid ${entry.pid} cannot be verified (no start '
      'time was recorded for it — a recycled pid would be a stranger\'s '
      'process), so nothing was signaled. It stays tracked; kill '
      'pid ${entry.pid} manually if you are sure it is the job.',
    );
  }
  if (entry.isRunning || !entry.isAdopted || entry.stopReason != null) {
    return null;
  }
  return ToolExecutionResult.text(
    '$id already exited (adopted — liveness-only, no exit code)',
  );
}

/// The post-stop result for a resolved entry (issue #2260): bare
/// "Stopped" only when the whole process group verified gone. An adopted
/// stop on a host without group leadership (or with a failed
/// verification scan) killed only the leader; a partial kill names the
/// surviving members; a leader that survived the kill rounds is never
/// claimed stopped. All keep the manifest record (the boot sweep reaps
/// the group through it — but only once the leader is gone; it skips
/// live leaders). Kept a tiny flat ladder — each branch unit-pinned in
/// adopted_shell_jobs_test (the CRAP ratchet reads their coverage).
ToolExecutionResult _stoppedAdoptedResult(ShellJobEntry entry, String id) {
  final survivors = entry.stopSurvivors;
  if (survivors != null && survivors.isNotEmpty) {
    final pids = stopSurvivorPidList(survivors);
    if (stopLeaderSurvived(entry)) {
      return ToolExecutionResult.text(
        '$id is still running (pid ${entry.pid}) — the stop signals '
        'did not take it down, and ${survivors.length} process group '
        'member(s) remain alive: $pids. The job record is kept, but '
        'the boot sweep skips live leaders — this group needs manual '
        'cleanup (kill -9).',
      );
    }
    return ToolExecutionResult.text(
      'Stopped the leader $id — ${survivors.length} process group '
      'member(s) still running: $pids. The job record is kept; the '
      'next boot reaps the survivors.',
    );
  }
  if (survivors == null) {
    return ToolExecutionResult.text(
      'Stopped the leader $id (pid ${entry.pid}); its process group '
      'could not be verified on this host — group members may remain. '
      'The job record is kept; the next boot reaps any survivors.',
    );
  }
  return ToolExecutionResult.text('Stopped $id');
}

/// The unknown-id stop ladder (gh-1438 AC5): the destructive action
/// NEVER acts on a resolved guess — malformed ids keep the shortest
/// error, GC'd ids are honestly done, and every other unknown id gets
/// the closest-ids hint only.
ToolExecutionResult _unknownJobStopResult(ShellJobRegistry jobs, String id) {
  if (parseShellJobIdParts(id) == null) {
    throw StateError('unknown background job: $id');
  }
  if (jobs.prunedLogPath(id) != null) {
    return ToolExecutionResult.text(
      'Job $id already exited (its log was compacted out of the registry) — '
      'nothing to stop.',
    );
  }
  final hint = closestShellJobIds(id, [for (final j in jobs.jobs) j.id]);
  final buffer = StringBuffer(
    'Unknown background job: $id — stop requires the exact job id '
    '(it never acts on a resolved guess).',
  );
  if (hint.isEmpty) {
    buffer.write(' No jobs are retained this session.');
  } else {
    buffer.write(' Closest retained job ids:');
    for (final candidate in hint) {
      final entry = jobs.job(candidate);
      buffer.write(
        '\n- ${entry == null ? candidate : _shellJobStatusLine(entry)}',
      );
    }
  }
  return ToolExecutionResult.text(buffer.toString());
}

Future<ToolExecutionResult> _bashJobStopResult(
  ShellJobRegistry jobs,
  String? id,
) async {
  if (id == null) throw StateError('bash_job stop requires an id');
  final entry = jobs.job(id);
  if (entry != null) {
    final already = _alreadyFinishedStopResult(entry, id);
    if (already != null) return already;
    // The stopping agent already receives the stop result inline; the
    // settle notice would be redundant — and for a voice subagent's job it
    // would wake the main chat on the exit (-15) after cancellation. A
    // DIFFERENT agent stopping someone else's job keeps the notice so the
    // owner learns its job was stopped.
    final ownsJob = activeSubagentId() == entry.ownerSubagentId;
    if (ownsJob) entry.suppressSettleNotification();
    await entry.stop();
    final refused = _refusedAdoptedStopResult(entry, id);
    if (ownsJob && refused != null && entry.isRunning) {
      entry.restoreSettleNotification();
    }
    return refused ?? _stoppedAdoptedResult(entry, id);
  }
  return _unknownJobStopResult(jobs, id);
}

/// "[Job id X] was not found — resolved to [Y] (same `sh-<n>-` prefix)."
String _staleIdNote(String requested, String resolved) =>
    'Job id $requested was not found — resolved to $resolved '
    '(same sh-<n>- prefix).';

/// The exit-state sentence a resolved near-miss carries after its tail
/// (AC1 for exited, edge case E4 for running).
String _resolvedStateLine(ShellJobEntry entry) {
  if (entry.isRunning) {
    return '${entry.id} is still running — use ${entry.id} for further calls.';
  }
  // Issue #2201: adopted jobs never have an exit code.
  if (entry.isAdopted) {
    return '${entry.id} already exited '
        '(no exit code — adopted, liveness-only; ${_settledAgo(entry)}) — '
        'stop polling the stale id.';
  }
  return '${entry.id} already exited '
      '(exit code ${entry.exitCode}, ${_settledAgo(entry)}) — '
      'stop polling the stale id.';
}

/// The one-line context an exact-id `output` gains once the job exited
/// ("unchanged, plus exited-Nm-ago context").
Future<String> _exactOutputText(
  ShellJobRegistry jobs,
  ShellJobEntry entry,
  int maxLines,
) async {
  final tail = await jobs.tail(entry.id, maxLines: maxLines);
  if (entry.isRunning) return tail.isEmpty ? '(no output yet)' : tail;
  return '${tail.isEmpty ? '(no output)' : tail}\n'
      '${entry.id} already exited '
      '(exit code ${entry.exitCode}, ${_settledAgo(entry)}).';
}

String _settledAgo(ShellJobEntry entry) {
  final settledAt = entry.settledAt;
  if (settledAt == null) return 'just now';
  return shellJobSettledAgo(DateTime.now().difference(settledAt));
}

/// E1: a requested id shares its numeric part with several retained jobs —
/// listed, never silently picked.
String _ambiguousText(String requested, List<ShellJobEntry> entries) {
  final buffer = StringBuffer(
    'Job id $requested matches several jobs (shared sh-<n>- prefix) — '
    'no resolution; use the exact id:',
  );
  for (final entry in entries) {
    buffer.write('\n- ${_shellJobStatusLine(entry)}');
  }
  return buffer.toString();
}

/// AC2: the never-registered wording with the ≤3 closest retained ids.
/// [gcNote] (a GC'd id seen through a read action) replaces the whole text.
String _unknownIdText(
  ShellJobRegistry jobs,
  String id,
  List<String> closestIds, {
  String? gcNote,
}) {
  if (gcNote != null) return gcNote;
  final buffer = StringBuffer(
    'Job id $id was never registered in this session — do not retry it.',
  );
  if (closestIds.isEmpty) {
    buffer.write(' No jobs are retained this session.');
  } else {
    buffer.write(' Closest retained job ids:');
    for (final candidate in closestIds) {
      final entry = jobs.job(candidate);
      buffer.write(
        '\n- ${entry == null ? candidate : _shellJobStatusLine(entry)}',
      );
    }
  }
  return buffer.toString();
}

/// The `status` rendering of a GC'd id (no tail read — AC4 scopes the
/// on-disk fallback to `output`).
String? _gcStatusNote(ShellJobRegistry jobs, String id) {
  final gcPath = jobs.prunedLogPath(id);
  if (gcPath == null) return null;
  return 'Job $id already exited; its log was compacted out of the registry '
      '(log file: $gcPath — read it with bash_job output or the read tool).';
}

/// Exited jobs newest-settled first — the job the agent is most likely
/// polling for leads. Never-settled stragglers sort last.
int _bySettledDescending(ShellJobEntry a, ShellJobEntry b) {
  final epoch = DateTime.fromMillisecondsSinceEpoch(0);
  return (b.settledAt ?? epoch).compareTo(a.settledAt ?? epoch);
}

String _shellJobStatusLine(ShellJobEntry entry) {
  final String state;
  if (entry.isRunning) {
    // Issue #2201: adopted jobs are liveness-only — no exit code will
    // ever exist, so say what the entry IS while it runs.
    state = entry.isAdopted ? 'running (adopted pid ${entry.pid})' : 'running';
  } else if (entry.isAdopted) {
    state = 'exited (adopted; no exit code — liveness-only tracking)';
  } else {
    state = 'exited(${entry.exitCode})';
  }
  // gh-1604: first/last ~120 chars of the flattened command — a multi-KB
  // pipeline never renders in full into the wall again.
  final command = shellJobCommandLabel(entry.command);
  // gh-1438: exited rows carry their age — a settled-but-never-collected
  // job is the exact thing stale-id polling hunts for.
  final ago = entry.isRunning ? '' : ' — exited ${_settledAgo(entry)}';
  // Issue #2201: a foreign adopted job has no harness log; the honest
  // pointer replaces the path. Issue #2265: a boot re-adopted native job
  // resolved its real log — name it like a native job.
  final log = entry.isAdopted && entry.logPath.isEmpty
      ? 'no captured log — output in its own redirect'
      : 'log: ${entry.logPath}';
  return '${entry.id}: $state — $command ($log)$ago';
}
