// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2423 C3 — the honest context notices (a facade library importing
/// `agent_cli.dart` so it reaches the CLI's public/@internal surface).
///
/// - [maybeEmitNearLimitNotice] — the near-limit notice: once per
///   compaction cycle (`nearLimitNoticeLatch`), when the pre-request
///   estimate reaches the near-limit point.
/// - [emitPostHideNotice] — the post-hide notice: exactly one per hide
///   pass, N from the hide records the pass appended (every mechanism),
///   X/Y from the live request estimate, W from the one window; it also
///   re-arms the near-limit latch (the context dropped — the next
///   crossing is a new cycle).
/// - [_deliverContextNotice] — the one delivery path: the model gets the
///   notice as a QUEUED `<system-notice>` synthetic user record riding
///   its next request as the last message (never a turn of its own); the
///   human gets the same line dim; the supervisor gets the
///   `context_notice` HEP frame.
///
/// Numbers are the harness's: the SAME basis as the compaction trigger,
/// the over-window guard and the status meter (`liveRequestTokens`,
/// `cliEffectiveContextWindow` — I4). Every text comes from the pure
/// builders in `compaction/context_notices.dart`, so the task executor
/// and every host tell the model the same thing.
library;

import 'dart:async';
import '../compaction/compaction.dart';
import '../context.dart';
import '../session/session_tree.dart';
import 'agent_cli.dart';

extension AgentCliContextNotices on AgentCli {
  /// The near-limit notice (gh-2423 C3, AC7). [tokens] is the live
  /// pre-request estimate on the trigger's basis. Emission is latched:
  /// armed at session start, one notice per compaction cycle, re-armed by
  /// every hide ([emitPostHideNotice]). In the soft-window regime
  /// (gh-2411: compaction skipped for the session) the notice must NOT
  /// fire — its last clause would be false; that regime gates this ONE
  /// call site.
  Future<void> maybeEmitNearLimitNotice(int tokens) async {
    if (!nearLimitNoticeLatch.armed) return;
    final window = _noticeContextWindow();
    if (!nearLimitReached(
      tokens: tokens,
      window: window,
      settings: effectiveCompactionSettings,
    )) {
      return;
    }
    if (!nearLimitNoticeLatch.take()) return;
    final line = nearLimitNoticeLine(
      tokens: tokens,
      window: window,
      estimated: _noticeNumbersEstimated,
    );
    await _deliverContextNotice(line);
    hep?.contextNotice(
      kind: 'near-limit',
      tokens: tokens,
      window: window,
      estimated: _noticeNumbersEstimated,
    );
  }

  /// The post-hide notice (gh-2423 C3, AC6). [knownHiddenRanges] is the
  /// hide-record id snapshot taken BEFORE the compaction run; the
  /// notice fires only when the run appended hides (a summary-only or
  /// zero-pass run hid nothing — no notice), naming the total (multi-pass:
  /// one notice, E4). [persistAtLeaf]: there is no next request in THIS
  /// run to ride (the over-window relief's retry, and the headless
  /// compact-on-exit after the drain) — the notice is persisted at the
  /// session leaf and mirrored into the live transcript at the same
  /// position instead of queued; the next run's first request carries it.
  /// [atRunExit] (gh-2507): the hide ran at the END of a headless run —
  /// the notice clause names the run-exit boundary.
  Future<void> emitPostHideNotice({
    required Set<String> knownHiddenRanges,
    required int tokensBefore,
    required int tokensNow,
    Session? session,
    bool persistAtLeaf = false,
    bool atRunExit = false,
  }) async {
    // `this.session` — the bare name is the parameter here (pre-partless
    // `session ??= _session`); the self-assign no-oped the fallback, so
    // callers without an explicit session (the post-run relief, the
    // exit compaction) never delivered their notice.
    session ??= this.session;
    if (session == null) return;
    final hidden = newlyHiddenRecordCount(
      await session.getEntries(),
      knownHiddenRanges,
    );
    if (hidden == 0) return;
    final window = _noticeContextWindow();
    final snapshot = await agent.workingSetStore?.load();
    final line = postHideNoticeLine(
      hiddenRecords: hidden,
      tokensNow: tokensNow,
      tokensBefore: tokensBefore,
      window: window,
      hasWorkingSet: snapshot != null && !snapshot.isClear,
      estimated: _noticeNumbersEstimated,
      atRunExit: atRunExit,
    );
    if (line.isEmpty) return;
    await _deliverContextNotice(line, persistAtLeaf: persistAtLeaf);
    hep?.contextNotice(
      kind: 'post-hide',
      tokens: tokensNow,
      window: window,
      hidden: hidden,
      estimated: _noticeNumbersEstimated,
    );
    // The context dropped: the next near-limit crossing is a new cycle.
    nearLimitNoticeLatch.rearm();
  }

  /// The ONE window the notices name (W): the model's effective context
  /// window — an exact setting, never a heuristic figure. The single
  /// place to re-point when the shared context-usage source of truth
  /// lands (gh-2394 follow-up).
  int _noticeContextWindow() => cliEffectiveContextWindow;

  /// The provenance of the notices' token figures. Today ALWAYS a
  /// heuristic estimate: every figure comes from the compaction
  /// trigger's own basis (`liveRequestTokens` — `estimateRequestTokens`
  /// over the live transcript plus the request overhead), and no
  /// provider reports the size of a request that was not sent yet. So
  /// the texts carry the `≈` and the HEP frame `estimate: true`; a
  /// provider-reported figure flips this ONE flag (and is preferred
  /// where it exists for the current request — none does today).
  static const bool _noticeNumbersEstimated = true;

  /// Hands [line] to the model and prints it once, dim. Default: a
  /// QUEUED notice (`Agent.queueContextNotice`) — the loop drains it
  /// right before it injects queued steering, so it rides the agent's
  /// NEXT request as the last message and is persisted there as a
  /// synthetic user record (the `<system-notice>` envelope keeps it
  /// machine content for every classifier). Deliberately NOT
  /// `agent.steer`: the steering queue's stop-check drain (issue #314)
  /// would open a whole extra model turn for a notice — and under a low
  /// trigger turn every notice into a notice → answer → hide → notice
  /// loop. [persistAtLeaf]: the run has no next injection point — the
  /// over-window relief builds its retry request from the relieved
  /// transcript without passing the injection point, and the headless
  /// compact-on-exit runs after the run's last request — so the notice
  /// is persisted at the session leaf first and mirrored into the
  /// agent's in-memory state at the same position; the relief returns
  /// that very state as the relieved transcript (and the sealed session
  /// hands it to the next run), so the retried request / the resumed
  /// session carries it and nothing stays queued.
  Future<void> _deliverContextNotice(
    String line, {
    bool persistAtLeaf = false,
  }) async {
    final message = UserMessage.text(contextNoticeEnvelope(line));
    io.writeln(style.dim(line));
    if (!persistAtLeaf) {
      agent.queueContextNotice(message);
      return;
    }
    await persistOneMessage(message);
    agent.state.messages = [...agent.state.messages, message];
  }
}
