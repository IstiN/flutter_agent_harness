library;

import 'dart:convert';

import '../../agent/agent_loop.dart' show StreamCallShape, StreamFunction;
import '../../cancel_token.dart' show CancelToken;
import '../../context.dart';
import '../../model.dart' show Model;
import '../../types.dart';
import '../cache_policy.dart';
import 'ledger.dart';

/// The live-edge floor shared by every hide path (judge picks, the
/// deterministic fallback, LRU re-hide, agent hide — issue #1379 tier 2):
/// the last N ledger entries are never hidden, whoever asks.
const int hideProtectTailEntries = 8;

/// answer (null = failed call — caller treats as no-op).
///
/// The engine passes a PER-CALL [CancelToken] (gh-2096): a budget timeout
/// aborts only the in-flight call — the retry and the later LM stages of
/// the run keep a live token. The token is optional positional so fake
/// judges in tests may ignore it; the real adapter forwards it to the
/// provider stream, where a cancel kills the underlying HTTP call.
typedef HideJudgeFn =
    Future<String?> Function(String ledgerText, [CancelToken? cancelToken]);

/// The judged attempt's measured shape (gh-2096): the rendered judge
/// input's entry count, its estimated token size, and the wall-clock time
/// the attempt consumed — the timeout-diagnosis payload that lets an
/// operator tell a slow-reasoning class from a wedged/queueing endpoint.
typedef JudgeAttemptShape = ({int entries, int tokens, Duration elapsed});

/// Parses judge output into numeric ids.
///
/// Accepts a bare JSON array of numbers or strings, optionally wrapped in
/// a markdown fence. Range strings (`"7-8"`) expand. Returns `null` when
/// the output contains no JSON array (the no-op signal); an empty array
/// parses to an empty set.
Set<int>? parseHidePicks(String output) {
  final start = output.indexOf('[');
  final end = output.lastIndexOf(']');
  if (start < 0 || end <= start) return null;
  try {
    final decoded = jsonDecode(output.substring(start, end + 1));
    if (decoded is! List) return null;
    final ids = <int>{};
    for (final item in decoded) {
      ids.addAll(_parsePickItem(item));
    }
    return ids;
  } catch (_) {
    return null;
  }
}

/// A judge range pick, e.g. `"7-8"`.
final RegExp _pickRangePattern = RegExp(r'^(\d+)\s*-\s*(\d+)$');

/// One array item to ids: an int, a numeric string, or a range string
/// (bounded at 10k so a degenerate `"1-99999999"` cannot explode).
/// Anything else (junk, non-positive, over-long ranges) contributes
/// nothing.
Set<int> _parsePickItem(Object? item) {
  int? single;
  if (item is int) {
    single = item;
  } else if (item is String) {
    final trimmed = item.trim();
    final range = _pickRangePattern.firstMatch(trimmed);
    if (range != null) {
      final lo = int.parse(range.group(1)!);
      final hi = int.parse(range.group(2)!);
      if (lo <= hi && hi - lo < 10000) {
        return {for (var i = lo; i <= hi; i++) i};
      }
      return const {};
    }
    single = int.tryParse(trimmed);
  } else {
    return const {};
  }
  return single != null && single > 0 ? {single} : const {};
}

/// Narrows judge picks to ids that are safe to hide.
///
/// - ids the ledger does not know (hallucinated) are dropped;
/// - `·exempt` real user turns are dropped (F8);
/// - the last [protectLastN] ledger entries are dropped (live edge — the
///   working set the model is actively reasoning over);
/// - every surviving pick snaps OUTWARD to its whole pair group (D6), and
///   a group touching the protected tail is dropped entirely (a hidden
///   call with a live result orphans the wire).
Set<String> validateHidePicks(
  Set<int> picks,
  ContextLedger ledger, {
  int protectLastN = hideProtectTailEntries,
  Set<String> pinnedRecordIds = const {},
}) {
  final protected = protectedTailIds(ledger, protectLastN);
  final result = <String>{};
  for (final pick in picks) {
    final entry = ledger.entryAtSeq(pick);
    if (entry == null || entry.exempt) continue;
    final group = ledger.groupOf(entry.recordId);
    if (group.any(protected.contains)) continue;
    if (group.any(pinnedRecordIds.contains)) continue;
    result.addAll(group);
  }
  return result;
}

/// Adapts a provider [StreamFunction] into a [HideJudgeFn].
///
/// Mirrors [streamFunctionSummarizer]: a standalone request with the
/// judge system prompt plus the ledger as a single user message, routed
/// through the [CompactionCachePolicy] (gh-2101) — the default affine
/// policy gives the run's judge calls ONE stable routing session id with
/// the `short` retention ([CompactionCachePolicy.judgeRetention]), so the
/// pass ladder's calls stop re-paying the full uncached input price and
/// the shared ledger prefix is served from the cache the previous pass
/// wrote; [CompactionCachePolicy.isolated] reproduces the legacy
/// `cacheRetention: 'none'` + fresh-id-per-call shape. Temperature 0 and
/// `max_tokens` ≥ 1500 (F2) are the model-role/adapter's responsibility —
/// the same place the summarizer's pi clamp divergence lives.
/// [onUsage] receives the call's provider-reported usage when given.
///
/// The cancel token arrives PER CALL (gh-2096): the engine cancels it on
/// the call's budget expiry and forwards run-wide cancels (a user abort,
/// a total-budget kill) into it, so an abort still reaches the provider
/// layer (issue #515) while a judge timeout leaves the rest of the run
/// untouched.
HideJudgeFn streamFunctionHideJudge(
  StreamFunction streamFunction,
  Model model, {
  required String system,
  void Function(String delta)? onDelta,
  CompactionCachePolicy? cachePolicy,
  void Function(Usage usage)? onUsage,
}) {
  final policy = cachePolicy ?? CompactionCachePolicy.affine();
  return (String ledgerText, [CancelToken? cancelToken]) async {
    try {
      final stream = policy.runWith(
        () => streamFunction(
          model,
          Context(
            systemPrompt: system,
            messages: [UserMessage.text(ledgerText)],
          ),
          cancelToken: cancelToken,
        ),
        CompactionCallClass.judge,
        // gh-2895 (AC1): the judge is a mechanical JSON task — extended
        // reasoning off on the wire (each wired adapter lands its own
        // dialect's disable shape).
        shape: const StreamCallShape(disableThinking: true),
      );
      if (onDelta != null) {
        stream.listen((event) {
          final delta = switch (event) {
            TextDeltaEvent(:final delta) => delta,
            ThinkingDeltaEvent(:final delta) => delta,
            _ => null,
          };
          if (delta != null && delta.isNotEmpty) onDelta(delta);
        });
      }
      final response = await stream.result;
      // Usage is reported for every answered call — the metrics fold what
      // was actually spent, even when the answer itself is unusable.
      if (onUsage != null && _hasMeteredUsage(response.usage)) {
        onUsage(response.usage);
      }
      return _hideJudgeResponseText(response);
    } catch (_) {
      return null;
    }
  };
}

/// gh-2101: whether the provider reported metered usage worth folding.
/// An all-zero usage reports nothing — the pass metrics render absent,
/// never a fake zero (a 0-token answer carries no cost/cache signal).
bool _hasMeteredUsage(Usage usage) {
  return usage.totalTokens != 0 ||
      usage.input != 0 ||
      usage.cacheRead != 0 ||
      usage.cacheWrite != 0;
}

/// Judge response to hide-list text: `null` on aborted/errored calls or
/// when no non-empty text block came back (F1), else the joined text.
String? _hideJudgeResponseText(AssistantMessage response) {
  switch (response.stopReason) {
    case StopReason.aborted:
    case StopReason.error:
      return null;
    default:
      final text = response.content
          .whereType<TextContent>()
          .map((block) => block.text)
          .join('\n')
          .trim();
      return text.isEmpty ? null : text;
  }
}
