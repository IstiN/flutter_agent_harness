// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa_ui/fa_ui.dart'
    show FaChatExpandControl, FaChatMessage, FaChatService;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'chat_compaction_rows.dart';

import 'agent_service.dart';
import 'agent_service_transcript.dart';

/// Windowed-history internals of [AgentService] (issue #135): the
/// paging/jump/view helpers BEHIND the [FaChatService] history
/// surface. The `@override` banner members themselves stay on the
/// class — an `implements` clause is satisfied only by real class
/// members — these helpers share its private state (same library).
extension AgentServiceHistory on AgentService {
  /// The windowed storage when the open session was opened windowed
  /// (issue #135); null for full-open sessions — no paging surface.
  WindowedSessionStorage? get _windowed {
    final storage = session?.getStorage();
    return storage is WindowedSessionStorage ? storage : null;
  }

  /// The gh-2554 browsable-history resolver behind
  /// [FaChatService.expandCompactionRange]: reads a control's hidden
  /// records straight from the session store (ids first, seq-span
  /// fallback on the full-open index) and projects them into chat rows.
  /// Returns null when the range cannot be resolved — the control shows
  /// its explicit unavailable note (E2, never a dead button).
  Future<List<FaChatMessage>?> expandCompactionRangeResolver(
    FaChatExpandControl control,
  ) async {
    final session = this.session;
    if (session == null) return null;
    final ids = await _resolveControlRecordIds(session, control);
    if (ids == null || ids.isEmpty) return null;
    List<SessionRecord> records;
    final reader = _windowed?.reader;
    if (reader != null) {
      try {
        final byId = await reader.readRecordsByIds(ids.toSet());
        records = [
          for (final id in ids)
            if (byId[id] != null) byId[id]!,
        ];
      } on Object {
        return null;
      }
      if (records.length != ids.length) return null;
    } else {
      final entries = await session.getEntries();
      final byId = {for (final entry in entries) entry.id: entry};
      records = [
        for (final id in ids)
          if (byId[id] != null) byId[id]!,
      ];
      if (records.length != ids.length) return null;
    }
    if (records.isEmpty) return null;
    // The slice projects through the same presentation-aware walk, so
    // markers INSIDE the revealed range render as their own cards and
    // controls — repeated expands walk further back (AC3).
    final rows = await session.projectPathForChat(records);
    final messages = chatRowsToFaChatMessages(rows, ordinaryRow: toChatMessage);
    revealedHistoryRows[controlKey(control)] = messages;
    // DATA-driven revealed state (gh-2554): flip the control's payload so
    // the label survives transcript rebuilds (the row's element shifts
    // when rows insert above it).
    final at = this.messages.indexWhere(
      (m) =>
          m.data is FaChatExpandControl &&
          controlKey(m.data as FaChatExpandControl) == controlKey(control),
    );
    if (at >= 0) {
      // The HOST inserts the resolved rows ABOVE the control (the fa_ui
      // contract: the resolver "resolves the hidden range's records and
      // inserts them above the control"). Without the splice the control
      // flips its label but nothing appears until the next unrelated
      // rebuild — the dead button gh-2554 E2 bans.
      this.messages.insertAll(at, messages);
      // The control shifted down by the insert; flip its payload now.
      final row = this.messages[at + messages.length];
      this.messages[at + messages.length] = FaChatMessage(
        role: row.role,
        content: row.content,
        data: (row.data as FaChatExpandControl).withRevealed(),
      );
      notify();
    }
    return messages;
  }

  /// The stable transcript key of an expand control: its record ids when
  /// the control names them, else its seq span.
  String controlKey(FaChatExpandControl control) {
    final ids = control.recordIds;
    if (ids != null && ids.isNotEmpty) return ids.join(',');
    return '${control.firstRecordId ?? ''}..${control.lastRecordId ?? ''}';
  }

  /// Resolves the record ids a control names. Span controls (checkpoint
  /// fold pointers) resolve positionally on the full-open index; a
  /// windowed session's resident window has no absolute aliases — those
  /// resolve through the reader only when the control carries explicit
  /// ids, else the range is unavailable (an honest note, never wrong
  /// rows).
  Future<List<String>?> _resolveControlRecordIds(
    Session session,
    FaChatExpandControl control,
  ) async {
    final ids = control.recordIds;
    if (ids != null && ids.isNotEmpty) return ids;
    final first = control.firstRecordId;
    final last = control.lastRecordId;
    if (first == null || first.isEmpty || last == null) return null;
    return _seqSpanIds(session, first, last);
  }

  /// The ids of the inclusive span [firstId]..[lastId] on the branch —
  /// positional resolution on the loaded entries (full-open). Below a
  /// windowed resident window the span is not addressable: null.
  Future<List<String>?> _seqSpanIds(
    Session session,
    String firstId,
    String lastId,
  ) async {
    final entries = await session.getEntries();
    final first = entries.indexWhere((entry) => entry.id == firstId);
    final last = entries.indexWhere((entry) => entry.id == lastId);
    if (first < 0 || last < first) return null;
    return [for (var i = first; i <= last; i++) entries[i].id];
  }

  /// Re-syncs the VIEW branch to the storage's CURRENT resident branch
  /// (issue #135 round 4, end-to-end memory bound): the view never
  /// re-accumulates records the residency cap evicted — transcript and
  /// ledger stay bounded by the same cache the storage enforces. The
  /// banners re-derive "more above/below" from the storage counts.
  Future<void> syncViewToWindow(WindowedSessionStorage windowed) async {
    final branch = await windowed.currentBranch();
    if (branch.isNotEmpty) viewBranch = branch;
  }

  int? _positionalRow(String messageId) {
    final index = int.tryParse(messageId.replaceFirst('msg-', ''));
    return index == null || index < 0 ? null : index;
  }

  /// A record-id jump on a FULL-OPEN session (the windowed-open
  /// fallback, issue #197 defect 4): everything is already loaded, so
  /// the jump is a scroll — resolve the record's transcript row and
  /// hand it to the scroll surface. `false` on an unknown record or one
  /// that projects no row. Fallback-open sessions are small by
  /// definition (that is why the full open won), so the prefix
  /// projection that finds the row costs nothing.
  Future<bool> _jumpLoadedRecord(String recordId) async {
    final session = this.session;
    if (session == null) return false;
    try {
      final branch = await session.getBranch();
      final pos = branch.indexWhere((record) => record.id == recordId);
      if (pos < 0) return false;
      final index =
          session.projectPath(branch.take(pos + 1).toList()).length - 1;
      if (index < 0) return false;
      scrollToMessageHandler?.call('msg-$index');
      return true;
    } on Object {
      return false;
    }
  }

  /// The AC6 byte-offset seek: hit id → window re-center → view sync.
  Future<bool> jumpToRecord(
    WindowedSessionStorage windowed,
    String recordId,
  ) async {
    if (loadingHistory || isStreaming) return false;
    final gen = loadGeneration;
    loadingHistory = true;
    notify();
    try {
      final branch = await windowed.jumpToRecord(recordId);
      if (branch.isEmpty || gen != loadGeneration) return false;
      await syncViewToWindow(windowed);
      await applyViewBranch();
      if (gen != loadGeneration) return false;
      await refreshHistoryAboveAfterWindowMove(windowed, gen);
      if (gen != loadGeneration) return false;
      historyLoadErrorValue = null;
      return true;
    } on Object catch (e) {
      historyLoadErrorValue = e is StateError ? e.message : e.toString();
      return false;
    } finally {
      loadingHistory = false;
      notify();
    }
  }

  /// Loads the optional exact history counts on explicit host request.
  /// Opening, live append, and ordinary paging never do this automatically:
  /// for a windowed multi-GiB session the first count is a whole-file
  /// newline scan. Scrollback needs only the bounded has-older edge flag.
  Future<void> loadHistoryCount() => _refreshHistoryAbove();

  /// Recomputes [historyAboveCount] from the window's own above-count
  /// (maintained incrementally by the storage; `null` = unknown — right
  /// after a jump until an edge is walked). Also lands the total record
  /// count (the terminal banner's N) through the same lazy memo.
  Future<void> _refreshHistoryAbove() async {
    final windowed = _windowed;
    if (windowed == null) return;
    final gen = loadGeneration;
    // A model/ledger record is not an earlier chat message. Prove the
    // negative before putting a "Load earlier" button over two messages.
    if (await windowed.hasChatAbove() == false) {
      // An explicit metadata request still fills the terminal banner's
      // total N even when there is no earlier CHAT message. Ordinary
      // paging/open never reaches this whole-file count by itself.
      try {
        await windowed.countRecords();
      } on Object {
        // A failed count leaves the banner without N, not a broken chat.
      }
      if (gen != loadGeneration) return;
      if (historyAboveCountValue != 0 || windowed.cachedTotalRecords != null) {
        historyAboveCountValue = 0;
        notify();
      }
      return;
    }
    // Best-effort: this runs unawaited (background banner count), so a
    // read failure here would escape as an unhandled zone error. A
    // failed count just leaves the count null - the banner renders
    // without the number.
    final int? count;
    try {
      // countAbove() quite correctly short-circuits once ordinary paging
      // knows the edge count. An EXPLICIT metadata request must still fill
      // the total: otherwise reaching the file top makes this API a no-op
      // and the terminal banner can never learn its N.
      await windowed.countRecords();
      count = await windowed.countAbove();
    } on Object {
      return;
    }
    if (gen != loadGeneration) return;
    if (historyAboveCountValue != count ||
        windowed.cachedTotalRecords != null) {
      historyAboveCountValue = count;
      notify();
    }
  }

  /// Cheap banner bookkeeping after a window move. Ordinary paging must
  /// not turn into a whole-file newline scan merely to label the button:
  /// until an exact count was explicitly requested, `null` means "more"
  /// and the storage's bounded edge flag tells us when the top is reached.
  Future<void> refreshHistoryAboveAfterWindowMove(
    WindowedSessionStorage windowed,
    int gen,
  ) async {
    final chatAbove = await windowed.hasChatAbove();
    if (gen != loadGeneration) return;
    if (chatAbove == false) {
      if (historyAboveCountValue == 0) return;
      historyAboveCountValue = 0;
      notify();
      return;
    }
    if (windowed.cachedTotalRecords != null) {
      await _refreshHistoryAbove();
      return;
    }
    final count = windowed.hasOlder ? null : 0;
    if (gen != loadGeneration || historyAboveCountValue == count) return;
    historyAboveCountValue = count;
    notify();
  }

  /// Rebuilds the visible transcript rows and the trajectory ledger
  /// from the VIEW branch (paging changes the view, never the provider
  /// context). Dynamic-message markers splice at [loadSession] only —
  /// widget records deep in paged history are rare enough that
  /// re-adopting the branch per page-in costs more than it buys.
  ///
  /// gh-2554: the rows project through [Session.projectPathForChat], so
  /// compaction-engine records render as their system cards/controls
  /// here too — the windowed view matches the full-open view.
  Future<void> applyViewBranch() async {
    final session = this.session;
    final branch = viewBranch;
    if (session == null || branch == null) return;
    final projected = await session.projectPathForChat(branch);
    final rebuilt = spliceRevealedHistory(
      chatRowsToFaChatMessages(projected, ordinaryRow: toChatMessage),
    );
    messages
      ..clear()
      ..addAll(await appendVoiceCallRows(session, rebuilt, branch: branch));
    await rebuildTrajectory(records: branch);
    notify();
  }

  /// Rebuilds the agent context, the visible transcript, and the ledger
  /// from [session]'s active branch as currently loaded. Everything
  /// loaded is by definition already on disk, so the persist cursor rides
  /// to the full length (nothing re-appends on the next persist).
  ///
  /// gh-2554: the transcript builds from the presentation rows —
  /// compaction cards/controls replace the raw marker user bubbles.
  Future<void> reprojectLoadedWindow(Session session) async {
    final context = await session.buildContext();
    final rows = await session.buildChatTranscriptRows();
    // Full-open external reload — same stale-anchor reset as [loadSession]
    // (issue #1332): disk records still carry generation-time usage.
    final projected = resetLoadedUsageAnchors(context.messages);
    agent.state.messages = projected;
    persistedCount = projected.length;
    final rebuilt = chatRowsToFaChatMessages(rows, ordinaryRow: toChatMessage);
    messages
      ..clear()
      ..addAll(await appendVoiceCallRows(session, rebuilt));
    await rebuildTrajectory();
    notify();
  }

  /// Resolves one compacted row's hidden records (issue #385 F4): reads
  /// them by id from the session file and projects bounded previews; a
  /// failed read degrades EVERY id to an explicit "not captured"
  /// placeholder instead of erroring the drill-in.
  Future<List<TrajectoryHiddenRecordPreview>> hiddenRecordsResolver(
    SessionChunkReader reader,
    TrajectoryCompactedRecord record,
  ) async {
    final ids = record.hiddenRecordIds ?? const <String>[];
    if (ids.isEmpty) return const [];
    try {
      final resolved = await reader.readRecordsByIds(ids.toSet());
      return projectHiddenRecordPreviews(recordIds: ids, resolved: resolved);
    } on Object {
      return [
        for (final id in ids)
          TrajectoryHiddenRecordPreview(
            id: id,
            type: 'missing',
            preview: '[hidden: not captured for this session]',
          ),
      ];
    }
  }

  /// History-page failure text for the banner: StateError messages are
  /// actionable (they carry the "why"), everything else stringifies.
  static String _historyErrorText(Object e) =>
      e is StateError ? e.message : e.toString();

  /// Pages the transcript back to the live tail (the body behind
  /// [AgentService.loadNewerHistory], issue #1159): jump-to-tail, flush
  /// the in-flight persist, reproject, re-append live rows, refresh the
  /// banner counts. Returns false — after surfacing the failure in
  /// [historyLoadErrorValue] — when a step failed or the load generation
  /// moved mid-flight (stale work must never land); success clears any
  /// stale [historyLoadErrorValue].
  Future<bool> jumpNewerHistory(
    WindowedSessionStorage windowed,
    int gen,
  ) async {
    try {
      if (!await _jumpAndFlushPersist(windowed, gen)) return false;
      if (!await _applyJumpedTailView(windowed, gen)) return false;
      historyLoadErrorValue = null;
      notify();
      return true;
    } on Object catch (e) {
      historyLoadErrorValue = _historyErrorText(e);
      notify();
      return false;
    }
  }

  /// Jumps the window to the tail (one bounded read, no chunk crawl)
  /// and lets an in-flight persist pass flush first so the branch read
  /// below observes just-finalized records: a turn boundary landing
  /// mid-jump must not leave its row stranded out of view until the
  /// next reprojection (review -FbK vanish variant). Best effort — a
  /// failed persist must not break the jump. Returns false when the
  /// load generation moved mid-flight.
  Future<bool> _jumpAndFlushPersist(
    WindowedSessionStorage windowed,
    int gen,
  ) async {
    await windowed.jumpToTail();
    if (gen != loadGeneration) return false;
    final pass = persistPass;
    if (pass == null) return true;
    try {
      await pass;
    } on Object {
      // Ignored: the next persist pass retries.
    }
    return gen == loadGeneration;
  }

  /// Re-centers the view on the jumped-to-tail window: reproject the
  /// view branch, re-append the live rows, refresh the banner counts.
  /// Returns false when the load generation moved mid-way (stale work
  /// must not land).
  Future<bool> _applyJumpedTailView(
    WindowedSessionStorage windowed,
    int gen,
  ) async {
    await syncViewToWindow(windowed);
    if (gen != loadGeneration) return false;
    await applyViewBranch();
    if (gen != loadGeneration) return false;
    // Live rows the projection cannot know — in-flight tool activity
    // tiles and the streaming assistant/thinking bubbles are plain rows
    // in [messages], not records yet. Re-read AFTER the rebuild
    // settles: capturing earlier races a mid-jump turn boundary into
    // re-appending a bubble the finalize already landed as a record —
    // a duplicate (review -FbK). There is no await between the rebuild
    // and this capture, so the fields are read atomically with the
    // projection snapshot.
    messages.addAll(liveTranscriptRows());
    await refreshHistoryAboveAfterWindowMove(windowed, gen);
    return gen == loadGeneration;
  }

  /// Jump within a FULL-OPEN session (the windowed-null fallback of
  /// [AgentService.jumpToMessage]): positional row keys resolve against
  /// the loaded transcript bounds, record ids via the loaded-record
  /// lookup.
  Future<bool> jumpLoadedTranscript(String messageId) async {
    if (_loadedRow(messageId)) return true;
    final index = _positionalRow(messageId);
    if (index == null) return _jumpLoadedRecord(messageId);
    return index >= 0 && index < messages.length;
  }

  /// gh-2668/#2697: a LOADED row id (the delta publisher's stable id, e.g.
  /// `chat-<n>`) is not a record id — the byte-offset record seek cannot
  /// resolve it, and the row is already in the view, so the surface's key
  /// pass IS the whole jump. Everything else keeps the record seek.
  Future<bool> jumpRecordOrRow(
    WindowedSessionStorage windowed,
    String messageId,
  ) async {
    if (_loadedRow(messageId)) return true;
    return jumpToRecord(windowed, messageId);
  }

  bool _loadedRow(String messageId) =>
      messages.any((row) => row.id == messageId);

  /// Positional `msg-<index>` jump with history paging (issue #135 AC6,
  /// the `msg-` branch of [AgentService.jumpToMessage]): pages older
  /// history in until the target row is loaded. Mid-run taps
  /// ([loadingHistory]/isStreaming) resolve against what is already
  /// loaded instead of paging.
  Future<bool> jumpPositional(
    WindowedSessionStorage windowed,
    String messageId,
  ) async {
    final index = _positionalRow(messageId);
    if (index == null) return false;
    if (loadingHistory || isStreaming) return index < messages.length;
    return _pageUntilRowVisible(windowed, index);
  }

  /// Runs the bounded page-older crawl with the history-banner error
  /// bookkeeping (a failed page surfaces in [historyLoadErrorValue]).
  Future<bool> _pageUntilRowVisible(
    WindowedSessionStorage windowed,
    int index,
  ) async {
    final gen = loadGeneration;
    loadingHistory = true;
    notify();
    try {
      return await _crawlOlderForRow(windowed, gen, index);
    } on Object catch (e) {
      historyLoadErrorValue = _historyErrorText(e);
      // Messages still reflect the last successful page-in (a page-in
      // and its visibility update have no await between them), so the
      // visibility answer is the crawl's own partial result.
      return index < messages.length;
    } finally {
      loadingHistory = false;
      notify();
    }
  }

  /// The bounded page-older crawl: up to 100 passes, until history runs
  /// out or the load generation moves (stale work must not land).
  Future<bool> _crawlOlderForRow(
    WindowedSessionStorage windowed,
    int gen,
    int index,
  ) async {
    var reached = index < messages.length;
    for (var pass = 0; !reached && pass < 100 && windowed.hasOlder; pass++) {
      final joined = await windowed.loadOlder();
      if (_olderPageSpent(joined, gen)) break;
      await syncViewToWindow(windowed);
      await applyViewBranch();
      reached = index < messages.length;
    }
    return reached;
  }

  /// Whether the crawl must stop: history ended (an empty join) or a
  /// newer load owns the state.
  bool _olderPageSpent(List<dynamic> joined, int gen) =>
      joined.isEmpty || gen != loadGeneration;
}
