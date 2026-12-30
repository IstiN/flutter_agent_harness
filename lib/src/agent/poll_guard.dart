/// The anti-poll guard (gh-2495): a pure, provider-agnostic detector for
/// the sleep+status POLLING loop the gh-2461 identical-call guard cannot
/// see. The observed degeneration (factory run 46186528757): 201 ×
/// `bash sleep 55; echo tick` interleaved with 214 × `bash_job
/// output/status`, job ids sh-1…sh-213 all DIFFERENT — every call is
/// distinct, so byte-identical streak detection never fires, while each
/// cycle burns a full-history model turn waiting on work the headless
/// drain would have woken for.
///
/// Mechanism (the sibling shape of `loop_guard.dart`): a turn whose every
/// tool call is poll-shaped — a `bash` call whose command is composed
/// ONLY of no-op tick segments (sleep / echo / printf / true / :, no
/// redirections or substitutions), or a `bash_job` status/output read —
/// is one poll cycle. The cycle's identity is the SORTED SET of shape
/// labels (`bash:tick`, `bash_job:status`, `bash_job:output`): id-agnostic
/// by construction, because the ids vary every cycle. Whether the cycle
/// learned anything is the STATE SIGNATURE: the cycle's tool-result texts
/// with job-id tokens normalized — identical signatures across cycles
/// mean the log tail did not move and the job state did not change, so
/// the turn produced no new information.
///
/// Thresholds: at [noticeThreshold] (default 3) consecutive UNCHANGED
/// cycles the loop injects ONE enveloped `<system-notice>` ("end your
/// turn — the headless drain will wake you / arm a single shell-side
/// watcher with a break condition"), the same synthetic-envelope channel
/// as the gh-2461 guard. If polling then continues to [abortThreshold]
/// (default 6), the run ends with an honest `StopReason.error` — an
/// unattended poll loop must never burn unbounded provider cycles. A
/// cycle with NEW substantive output (log tail moved), a turn with any
/// substantive call, a text answer, and a user/steering message all
/// reset the streak; a cycle whose every result is an error is
/// transparent (the tool-misuse breaker's jurisdiction, issue #862, same
/// doctrine as the identical-call guard). Composes with the gh-2461
/// guard as a DISTINCT rule set: distinct streaks, and the loop applies
/// at most one verdict per turn (the identical-call verdict wins the
/// same-turn tie — no double notice on one call).
library;

import '../context.dart';
import '../types.dart';

/// Consecutive unchanged poll cycles before the corrective
/// `<system-notice>` rides the next request. The ticket's N: three
/// no-information cycles are already the disease; a legitimate wait
/// rarely spends even two.
const int defaultAntiPollNoticeThreshold = 3;

/// Consecutive unchanged poll cycles that end the run with an honest
/// error — three more poll cycles AFTER the notice were ignored. 0 (or
/// any non-positive value) disables the abort (the notice still fires).
const int defaultAntiPollAbortThreshold = 6;

/// Job-id token, as printed in tool args and results: the short legacy
/// form `sh-<n>` and the collision-proof form `sh-<n>-<micros><random>`.
/// Normalizing these tokens makes both the cycle identity and the state
/// signature id-agnostic — the whole point of the guard (gh-2461 misses
/// exactly because ids vary). The `\b` keeps `bash-5` (the word ends
/// before `sh`) and other `*sh-` strings out of the match.
final RegExp _jobIdToken = RegExp(r'\bsh-\d+(?:-[0-9A-Za-z]+)*');

/// Whether the `bash` [command] is a no-op tick: split over the shell
/// separators (`;`, `&&`, `||`, newlines), EVERY segment must be a bare
/// sleep / echo / printf / true / : — no redirections (`>`), no command
/// substitution (`$`), no pipes. A command that could produce new
/// information or mutate anything is NOT a tick, so a legitimate watch
/// (`sleep 5; tail -50 x.log`) never classifies as polling.
bool isNoOpTickCommand(String command) {
  final trimmed = command.trim();
  if (trimmed.isEmpty) return false;
  // `%` is printf format syntax, not a shell metacharacter — only
  // redirection, substitution and pipes can make a segment substantive.
  if (trimmed.contains(RegExp(r'[><$`]'))) return false;
  final segments = trimmed.split(RegExp(r';|&&|\|\||\n'));
  if (segments.isEmpty) return false;
  // `||` was consumed as a separator above, so any surviving `|` inside
  // a segment is a single pipe — the documented contract rejects it
  // (gh-2495 rework PRRT_kwDOTXdlLc7KTVnr: `echo tick | tee /tmp/t.log`
  // writes a file, `echo ping | nc host` hits the network; those are
  // substantive, never no-information ticks).
  if (segments.any((segment) => segment.contains('|'))) return false;
  var sawSegment = false;
  for (final raw in segments) {
    final segment = raw.trim();
    if (segment.isEmpty) continue;
    sawSegment = true;
    if (!_isNoOpSegment(segment)) return false;
  }
  return sawSegment;
}

bool _isNoOpSegment(String segment) {
  final firstSpace = segment.indexOf(' ');
  final head = firstSpace < 0 ? segment : segment.substring(0, firstSpace);
  final tail = firstSpace < 0 ? '' : segment.substring(firstSpace + 1).trim();
  switch (head) {
    case 'sleep':
      return tail.isNotEmpty && !tail.contains(RegExp(r'[^0-9a-zA-Z]'));
    case 'echo':
    case 'printf':
    case 'true':
    case ':':
      return true;
    default:
      return false;
  }
}

/// The shape label of one poll-shaped tool call, or `null` when the call
/// is NOT poll-shaped (a substantive call, a bash command that could do
/// work, a `bash_job stop`). The label carries the tool and the ACTION —
/// never the job id — so consecutive cycles reading fresh job ids keep
/// the same shape.
String? pollToolShapeKey(ToolCall call) {
  switch (call.name) {
    case 'bash':
      final command = call.arguments['command'];
      if (command is String && isNoOpTickCommand(command)) return 'bash:tick';
      return null;
    case 'bash_job':
      final action = call.arguments['action'];
      if (action == 'status' || action == 'output') return 'bash_job:$action';
      return null;
    default:
      return null;
  }
}

/// The cycle identity of one assistant turn: the SORTED set of shape
/// labels — `null` when the turn is not a poll cycle (no tool calls, or
/// any call is substantive). Sorting makes the identity order-insensitive
/// and id-agnostic: two cycles with the same mix of ticks and job reads
/// are the same cycle kind.
List<String>? pollTurnShape(AssistantMessage message) {
  final keys = <String>[];
  for (final block in message.content) {
    if (block is! ToolCall) continue;
    final key = pollToolShapeKey(block);
    if (key == null) return null;
    keys.add(key);
  }
  if (keys.isEmpty) return null;
  return keys..sort();
}

/// The state signature of one poll cycle's tool results: every result's
/// text with job-id tokens normalized, prefixed by its error flag. Two
/// cycles with the same signature learned nothing new — the log tail did
/// not move and no job changed state.
String pollCycleSignature(List<ToolResultMessage> results) {
  return [
    for (final result in results)
      '${result.isError ? '!' : '='}'
          '${_normalizeJobIds(_resultText(result))}',
  ].join('\n');
}

String _resultText(ToolResultMessage result) => result.content
    .whereType<TextContent>()
    .map((block) => block.text)
    .join('\n');

String _normalizeJobIds(String text) =>
    text.replaceAllMapped(_jobIdToken, (_) => 'sh-<job>');

/// What the loop must do after one assistant turn.
enum PollGuardAction { none, injectNotice, abortRun }

/// The verdict for one assistant turn: the action plus the exact message
/// text it carries (the enveloped notice, or the honest abort error).
final class PollGuardVerdict {
  const PollGuardVerdict(this.action, [this.text = '']);

  /// Convenience verdicts.
  const PollGuardVerdict.none() : this(PollGuardAction.none);

  final PollGuardAction action;

  /// The notice line (enveloped) or the abort error text; empty for none.
  final String text;
}

/// The streak state for ONE agent-loop run. The loop creates it at run
/// start (fresh prompt = fresh streak) and feeds every healthy assistant
/// turn after the tool phase, together with that turn's tool results.
final class AntiPollLoopGuard {
  /// Creates a guard. [noticeThreshold] ≤ 0 disables the whole guard (the
  /// loop then passes no verdicts); [abortThreshold] ≤ 0 disables only the
  /// abort.
  AntiPollLoopGuard({
    this.noticeThreshold = defaultAntiPollNoticeThreshold,
    this.abortThreshold = defaultAntiPollAbortThreshold,
  }) : assert(
         noticeThreshold > 0,
         'noticeThreshold must be positive — ≤ 0 means "disabled" and the '
         'guard cannot be constructed in that state',
       );

  /// Consecutive unchanged poll cycles before the notice arms.
  final int noticeThreshold;

  /// Consecutive unchanged poll cycles that end the run (0 disables).
  final int abortThreshold;

  /// The recent-cycle ring (gh-2495 rework PRRT_kwDOTXdlLc7KTVpi): the
  /// last two `(shapeKey, signature)` pairs. Matching ANY recent cycle —
  /// not only the immediately previous one — keeps a poller that
  /// ALTERNATES its read mix (status ↔ output) advancing instead of
  /// restarting the basis every flip; two distinct pairs cover strict
  /// alternation, the degenerate neighbor of the ticket's observed
  /// stable-mix loop. A brand-new pair still restarts the basis at 1.
  final List<(String, String)> _recentCycles = <(String, String)>[];
  int _streak = 0;
  bool _noticeDeliveredThisStreak = false;

  /// How many consecutive unchanged poll cycles the streak stands at.
  int get streak => _streak;

  /// A user/steering message joined between turns — the loop is no longer
  /// unattended; the polling-streak evidence resets.
  void resetStreak() {
    _recentCycles.clear();
    _streak = 0;
    _noticeDeliveredThisStreak = false;
  }

  /// Folds one assistant turn plus its tool results. Verdict order: a
  /// non-poll turn or a cycle with a NEW (shape, signature) pair resets;
  /// a cycle matching ANY of the recent-cycle ring entries advances and
  /// may arm the notice (once per streak) or end the run. A turn with no
  /// tool results is transparent (nothing executed); a cycle whose every
  /// result is an error is transparent too — failing calls are the
  /// tool-misuse breaker's jurisdiction (issue #862), never this
  /// guard's.
  PollGuardVerdict acceptTurn(
    AssistantMessage message, {
    List<ToolResultMessage> results = const <ToolResultMessage>[],
  }) {
    final shape = pollTurnShape(message);
    if (shape == null) {
      resetStreak();
      return const PollGuardVerdict.none();
    }
    if (results.isEmpty) return const PollGuardVerdict.none();
    if (results.every((result) => result.isError)) {
      return const PollGuardVerdict.none();
    }
    final shapeKey = shape.join('|');
    final signature = pollCycleSignature(results);
    final cycle = (shapeKey, signature);
    if (_recentCycles.contains(cycle)) {
      _streak++;
    } else {
      _recentCycles.add(cycle);
      while (_recentCycles.length > 2) {
        _recentCycles.removeAt(0);
      }
      _streak = 1;
      _noticeDeliveredThisStreak = false;
    }
    if (_streak >= abortThreshold && abortThreshold > 0) {
      return PollGuardVerdict(
        PollGuardAction.abortRun,
        antiPollAbortError(shape, _streak),
      );
    }
    // The `noticeThreshold > 0` mirror keeps the documented ≤ 0 disable
    // honest in release builds too (asserts are debug-only).
    if (_streak >= noticeThreshold &&
        noticeThreshold > 0 &&
        !_noticeDeliveredThisStreak) {
      _noticeDeliveredThisStreak = true;
      return PollGuardVerdict(
        PollGuardAction.injectNotice,
        antiPollNoticeText(shape, _streak),
      );
    }
    return const PollGuardVerdict.none();
  }
}

/// The enveloped corrective notice the loop injects as a synthetic user
/// message — the gh-2423 C3 context-notice envelope, so every classifier
/// (`isSyntheticUserText`) reads it as machine content. The text names
/// the poll shape and the two escapes the environment actually offers:
/// end the turn (the headless drain / idle-wake re-enters when the job
/// settles) or arm ONE shell-side watcher with a break condition.
String antiPollNoticeText(List<String> shape, int streak) {
  return '<system-notice>\n'
      'anti-poll guard: this is cycle $streak of a polling loop '
      '(${shape.join(' + ')}) with no new output since the first cycle — '
      'sleep/tick calls and repeated job status/output reads of unchanged '
      'state produce no information. Do NOT keep polling. End your turn: '
      'when only background jobs remain, the headless drain (or the '
      'interactive idle-wake) re-enters the session when a job settles. '
      'If you must wait in-shell, arm ONE watcher with a break condition '
      '(e.g. `bash background: true` on `until <cond>; do sleep 5; done` '
      'with a timeout) instead of repeated manual checks.\n'
      '</system-notice>';
}

/// The honest terminal the run ends with once the unchanged polling blows
/// past the abort threshold: it names the pattern, the cycle count, and
/// the notice that was ignored — an unattended poll loop must never burn
/// unbounded provider cycles.
String antiPollAbortError(List<String> shape, int streak) {
  return 'anti-poll guard: $streak consecutive poll cycles '
      '(${shape.join(' + ')}) produced no new output, including after the '
      'anti-poll notice — the run stops here instead of burning unbounded '
      'provider cycles on a polling loop. End the turn and let the '
      'headless drain wake the session when a background job settles.';
}
