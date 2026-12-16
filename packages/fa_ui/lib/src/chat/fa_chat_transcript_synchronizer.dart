// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_chat_core/flutter_chat_core.dart';

import 'chat_message_projection.dart';
import 'fa_chat_delta.dart';
import 'fa_chat_service.dart';

/// Reads the host's CURRENT snapshot: `(revision, messages)` in one
/// consistent read — the recovery path of the revision handshake (the
/// synchronizer never guesses, it re-reads).
typedef FaChatSnapshotLoader =
    (int revision, List<FaChatMessage> messages) Function();

/// One performance/security diagnostic event: operation type, revision,
/// row id, row counts, and a timing counter — never message text,
/// attachment bytes, tool arguments/results, or provider responses
/// (gh-2668 AC9).
final class FaChatDeltaDiagnostic {
  const FaChatDeltaDiagnostic({
    required this.op,
    required this.revision,
    this.id,
    required this.rows,
    required this.micros,
  });

  /// `init | append | update | remove | batch | reset | replay | gap |
  /// unknownId | malformed | drop | recovery | recovered`.
  final String op;

  /// The delta/snapshot revision involved.
  final int revision;

  /// The stable row id involved, when one exists.
  final String? id;

  /// Transcript row count after the operation.
  final int rows;

  /// Wall microseconds the operation took.
  final int micros;

  @override
  String toString() =>
      'FaChatDeltaDiagnostic(op: $op, revision: $revision, '
      'id: ${id == null ? '-' : '<id>'}, rows: $rows, micros: $micros)';
}

/// The fa_ui-side transcript reducer for the incremental chat protocol
/// (gh-2668): owns snapshot initialization, id-indexed delta application,
/// sequence validation, notice-run regrouping, and the conversion to
/// flutter_chat rows.
///
/// Whole-list projection happens ONLY for [FaChatDeltaReset],
/// [FaChatDeltaBatch], and snapshot initialization/recovery. After that,
/// a single-row append/update touches exactly one row: O(1) index lookup,
/// one per-row projection through the SAME code the whole-list path uses,
/// one controller operation. Unchanged rows are never reprojected, hashed
/// or diffed.
///
/// Recovery is bounded: an unknown id, a revision gap, or a malformed
/// delta schedules exactly ONE fresh snapshot via [loadSnapshot]; deltas
/// arriving while a recovery is pending are dropped (the fresh snapshot
/// supersedes them), so repeated malformed input cannot create an
/// infinite synchronous reset loop.
class FaChatTranscriptSynchronizer {
  /// Creates a synchronizer driving [controller].
  ///
  /// [loadSnapshot] enables self-service recovery. [onDiagnostic] receives
  /// content-free instrumentation events. [replaceAll] overrides how full
  /// snapshots land in the controller (the screen passes a non-animated
  /// variant so history loads appear as one frame); the default calls
  /// [ChatController.setMessages]. [insertRow] / [updateRow] / [removeRow]
  /// override the single-row controller ops the same way: the screen passes the
  /// `animated: false` variants because a removed row keeps its element
  /// (and its GlobalKey) mounted for the whole removal animation — a
  /// remove+re-append of the SAME id inside one frame (decrypted-history
  /// reload) would then reserve that GlobalKey twice and crash the tree.
  FaChatTranscriptSynchronizer({
    required ChatController controller,
    FaChatSnapshotLoader? loadSnapshot,
    void Function(FaChatDeltaDiagnostic event)? onDiagnostic,
    Future<void> Function(List<Message> rows)? replaceAll,
    Future<void> Function(Message row)? insertRow,
    Future<void> Function(Message oldRow, Message newRow)? updateRow,
    Future<void> Function(Message row)? removeRow,
  }) : _loadSnapshot = loadSnapshot,
       _onDiagnostic = onDiagnostic,
       _replaceAll = replaceAll ?? ((rows) => controller.setMessages(rows)),
       _insertRow = insertRow ?? ((row) => controller.insertMessage(row)),
       _updateRow =
           updateRow ??
           ((oldRow, newRow) => controller.updateMessage(oldRow, newRow)),
       _removeRow = removeRow ?? ((row) => controller.removeMessage(row));

  final FaChatSnapshotLoader? _loadSnapshot;
  final void Function(FaChatDeltaDiagnostic event)? _onDiagnostic;
  final Future<void> Function(List<Message> rows) _replaceAll;
  final Future<void> Function(Message row) _insertRow;
  final Future<void> Function(Message oldRow, Message newRow) _updateRow;
  final Future<void> Function(Message row) _removeRow;

  /// The projected flutter_chat rows — 1:1 with [messages], oldest first.
  final List<Message> _rows = [];

  /// The synced source transcript (1:1 with [_rows]).
  final List<FaChatMessage> _messages = [];

  /// Row id → row position. O(1) lookups per delta.
  final Map<String, int> _indexById = {};

  bool _disposed = false;
  bool _recoveryPending = false;

  /// The serialized mutation queue: every [apply] and [recover] chains
  /// onto it, so burst-delivered deltas never interleave their
  /// `await`-spanning state mutations (see [apply]). Null when nothing
  /// is in flight.
  Future<void>? _applyQueue;

  // ---- instrumentation counters (AC1) -----------------------------------
  int _deltasApplied = 0;
  int _fullProjections = 0;
  int _singleRowProjections = 0;
  int _recoveries = 0;

  /// Accepted single-row deltas (append/update/remove).
  int get deltasApplied => _deltasApplied;

  /// Whole-transcript projection passes (init, reset, batch, recovery).
  int get fullProjections => _fullProjections;

  /// Per-row projections (one row or one notice run member).
  int get singleRowProjections => _singleRowProjections;

  /// Scheduled snapshot recoveries.
  int get recoveries => _recoveries;

  /// The revision the next delta must carry (a `reset` re-baselines).
  int get baselineRevision => _baseline;
  int _baseline = -1;

  /// The projected transcript, oldest first.
  List<Message> get rows => List.unmodifiable(_rows);

  /// The synced source messages, oldest first.
  List<FaChatMessage> get messages => List.unmodifiable(_messages);

  /// The live backing row list — O(1) hand-off for the embedding screen
  /// (never mutate; [rows] is the safe copy).
  List<Message> get rowsView => _rows;

  /// True between a scheduled recovery and its snapshot landing.
  bool get recoveryPending => _recoveryPending;

  // ---- initialization / recovery ----------------------------------------

  /// Installs a full snapshot at [revision]: one whole-list projection,
  /// one controller replace-all pass. The initial load, and the landing
  /// zone of every recovery.
  Future<void> initialize(
    List<FaChatMessage> snapshot, {
    int revision = 0,
  }) async {
    if (_disposed) return;
    final watch = Stopwatch()..start();
    _messages
      ..clear()
      ..addAll(snapshot);
    _reprojectAll();
    await _replaceAll(_rows);
    _baseline = revision;
    _recoveryPending = false;
    _emit(
      FaChatDeltaDiagnostic(
        op: 'init',
        revision: revision,
        rows: _rows.length,
        micros: watch.elapsedMicroseconds,
      ),
    );
  }

  /// Re-reads the host snapshot through [FaChatSnapshotLoader] and
  /// reinstalls it. Safe after dispose (no-op). A missing loader clears
  /// the pending flag synchronously (nothing to install — the caller
  /// drives the recovery) and leaves the state to the caller.
  ///
  /// Serialized through the same queue as [apply]: a recovery must not
  /// interleave with an in-flight delta (see `_applyQueue`). The
  /// loader-less case is flag-only (no controller ops) and settles
  /// synchronously so `await apply` keeps clearing it.
  Future<void> recover() {
    if (_disposed) return Future.value();
    final loader = _loadSnapshot;
    if (loader == null) {
      _recoveryPending = false;
      return Future.value();
    }
    final previous = _applyQueue;
    final Future<void> recovered = previous == null
        ? _recoverNow(loader)
        : previous.then<void>(
            (_) => _recoverNow(loader),
            onError: (Object _) => _recoverNow(loader),
          );
    _applyQueue = recovered;
    void clearIfTail() {
      if (identical(_applyQueue, recovered)) _applyQueue = null;
    }

    unawaited(
      recovered.then<void>(
        (_) => clearIfTail(),
        onError: (Object _) {
          clearIfTail();
        },
      ),
    );
    return recovered;
  }

  Future<void> _recoverNow(FaChatSnapshotLoader loader) async {
    try {
      final (revision, snapshot) = loader();
      await initialize(snapshot, revision: revision);
      _emit(
        FaChatDeltaDiagnostic(
          op: 'recovered',
          revision: revision,
          rows: _rows.length,
          micros: 0,
        ),
      );
    } on Object {
      // Bounded recovery: a failed snapshot load never loops; the next
      // delta may schedule a fresh attempt.
      _recoveryPending = false;
      rethrow;
    }
  }

  /// Stops accepting deltas. The screen cancels its subscription on
  /// dispose; a late delta still reaching [apply] is ignored (AC10).
  void dispose() => _disposed = true;

  // ---- delta application -------------------------------------------------

  /// Applies [delta]. Returns whether the event was HANDLED:
  /// - true: applied, replay-dropped, or dropped during a pending recovery;
  /// - false: the delta triggered a snapshot recovery — the event itself
  ///   was not applied and must not be retried by the caller.
  ///
  /// Applies serialize: broadcast streams deliver a burst as separate
  /// callbacks while the previous apply is still suspended at a
  /// controller `await`, and `_messages`/`_rows`/`_indexById` mutate
  /// across those await points while `_baseline` advances only in the
  /// post-await epilogue — an interleaved prologue would misread the
  /// revision gate (spurious gap recovery, baseline rewind, ghost rows).
  /// Each call chains onto `_applyQueue`, so deltas apply strictly in
  /// arrival order even when a controller op suspends across event-loop
  /// turns.
  Future<bool> apply(FaChatDelta delta) {
    if (_disposed) return Future.value(false);
    final previous = _applyQueue;
    final Future<bool> applied = previous == null
        ? _applyNow(delta)
        : previous.then<bool>(
            (_) => _applyNow(delta),
            onError: (Object _) => _applyNow(delta),
          );
    _applyQueue = applied;
    void clearIfTail() {
      if (identical(_applyQueue, applied)) _applyQueue = null;
    }

    // Settle bookkeeping that never turns an errored apply into an
    // unhandled async exception (a malformed delta still surfaces to
    // THIS call's returned future).
    unawaited(
      applied.then<void>(
        (_) => clearIfTail(),
        onError: (Object _) {
          clearIfTail();
        },
      ),
    );
    return applied;
  }

  Future<bool> _applyNow(FaChatDelta delta) async {
    final watch = Stopwatch()..start();
    switch (delta) {
      case FaChatDeltaReset():
        await initialize(delta.messages, revision: delta.revision);
        return true;
      case FaChatDeltaBatch():
        return _applyBatch(delta, watch);
      case _:
        break;
    }
    if (_recoveryPending) {
      _emit(_event('drop', delta, _rows.length, watch));
      return true;
    }
    if (delta.revision <= _baseline) {
      // Idempotent by revision: an already-applied replay is a no-op.
      _emit(_event('replay', delta, _rows.length, watch));
      return true;
    }
    if (delta.revision > _baseline + 1) {
      return _scheduleRecovery(delta, 'gap', watch);
    }
    switch (delta) {
      case FaChatDeltaAppend():
        return _applyAppend(delta, watch);
      case FaChatDeltaUpdate():
        return _applyUpdate(delta, watch);
      case FaChatDeltaRemove():
        return _applyRemove(delta, watch);
      case FaChatDeltaReset() || FaChatDeltaBatch():
        return true; // handled above; unreachable
    }
  }

  Future<bool> _applyBatch(FaChatDeltaBatch delta, Stopwatch watch) async {
    if (_recoveryPending) {
      _emit(_event('drop', delta, _rows.length, watch));
      return true;
    }
    if (delta.revision <= _baseline) {
      _emit(_event('replay', delta, _rows.length, watch));
      return true;
    }
    if (delta.revision > _baseline + 1) {
      return _scheduleRecovery(delta, 'gap', watch);
    }
    await initialize(delta.messages, revision: delta.revision);
    _deltasApplied++;
    _emit(_event('batch', delta, _rows.length, watch));
    return true;
  }

  Future<bool> _applyAppend(FaChatDeltaAppend delta, Stopwatch watch) async {
    final message = delta.message;
    if (message.id == null) {
      return _scheduleRecovery(delta, 'malformed', watch, id: null);
    }
    _messages.add(message);
    final index = _messages.length - 1;
    if (_noticeRunStart(index) != null) {
      // The appended row joins (or starts) a notice run: recompute the
      // run's rows only — bounded by the run, never the transcript.
      final start = _noticeRunStart(index)!;
      await _replaceRange(start, index, watch: watch);
    } else {
      final row = _projectRow(index);
      _rows.add(row);
      _indexById[row.id] = index;
      await _insertRow(row);
    }
    _baseline = delta.revision;
    _deltasApplied++;
    _emit(_event('append', delta, _rows.length, watch, id: message.id));
    return true;
  }

  Future<bool> _applyUpdate(FaChatDeltaUpdate delta, Stopwatch watch) async {
    final message = delta.message;
    if (message.id == null) {
      return _scheduleRecovery(delta, 'malformed', watch, id: null);
    }
    final index = _indexById[message.id!];
    if (index == null) {
      return _scheduleRecovery(delta, 'unknownId', watch, id: message.id);
    }
    // The run range BEFORE the replacement (old membership) — an update
    // can split or merge a notice run, so the recompute range is the
    // union of the pre-change and post-change runs, never just the new
    // one.
    final oldStart = _noticeRunStart(index);
    final oldEnd = oldStart == null ? index : _noticeRunEnd(index);
    _messages[index] = message;
    var start = oldStart ?? index;
    var end = math.max(oldEnd, index);
    final newStart = _noticeRunStart(index);
    if (newStart != null) {
      start = math.min(start, newStart);
      end = math.max(end, _noticeRunEnd(index));
    }
    if (start == index && end == index && oldStart == null) {
      // Plain single-row update: O(1) lookup, one row projection, one
      // controller op — the streaming fast path.
      final oldRow = _rows[index];
      final newRow = _projectRow(index);
      _rows[index] = newRow;
      await _updateRow(oldRow, newRow);
    } else {
      await _replaceRange(start, end, watch: watch);
    }
    _baseline = delta.revision;
    _deltasApplied++;
    _emit(_event('update', delta, _rows.length, watch, id: message.id));
    return true;
  }

  Future<bool> _applyRemove(FaChatDeltaRemove delta, Stopwatch watch) async {
    final index = _indexById[delta.id];
    if (index == null) {
      return _scheduleRecovery(delta, 'unknownId', watch, id: delta.id);
    }
    // Structural edit: drop the row, then reproject the suffix so the
    // positional metadata (`transcriptIndex`) stays truthful for the
    // thinking tile's live gate. Removals are rare; the per-token path
    // never pays this.
    final removedRow = _rows[index];
    _messages.removeAt(index);
    _rows.removeAt(index);
    await _removeRow(removedRow);
    _reindex();
    for (var i = index; i < _messages.length; i++) {
      final oldRow = _rows[i];
      final newRow = _projectRow(i);
      if (!_rowEquals(oldRow, newRow)) {
        _rows[i] = newRow;
        await _updateRow(oldRow, newRow);
      }
    }
    // A removal can merge/shift notice runs around the gap — recompute
    // the affected run only.
    if (index < _messages.length && _noticeRunStart(index) != null) {
      await _replaceRange(
        _noticeRunStart(index)!,
        _noticeRunEnd(index),
        watch: watch,
      );
    }
    _baseline = delta.revision;
    _deltasApplied++;
    _emit(_event('remove', delta, _rows.length, watch, id: delta.id));
    return true;
  }

  Future<bool> _scheduleRecovery(
    FaChatDelta delta,
    String reason,
    Stopwatch watch, {
    String? id,
  }) {
    if (_recoveryPending) return Future.value(true);
    _recoveryPending = true;
    _recoveries++;
    _emit(
      FaChatDeltaDiagnostic(
        op: reason,
        revision: delta.revision,
        id: id,
        rows: _rows.length,
        micros: watch.elapsedMicroseconds,
      ),
    );
    // Scheduled, never synchronous: the caller gets false immediately and
    // the snapshot lands via [recover] (microtask — see below).
    scheduleMicrotask(() {
      if (!_recoveryPending || _disposed) return;
      unawaited(_runRecovery());
    });
    return Future.value(false);
  }

  Future<void> _runRecovery() async {
    try {
      await recover();
    } on Object catch (error) {
      // Logged by shape only — never message contents.
      assert(() {
        // ignore: avoid_print
        print('chat delta recovery failed: $error');
        return true;
      }());
      _recoveryPending = false;
    }
  }
  // ---- projection helpers (parity through shared code) -------------------

  void _reprojectAll() {
    final projected = projectFaChatMessages(_messages);
    _rows
      ..clear()
      ..addAll(projected);
    _fullProjections++;
    _indexById.clear();
    for (var i = 0; i < _rows.length; i++) {
      _indexById[_rows[i].id] = i;
    }
  }

  Message _projectRow(int index) {
    _singleRowProjections++;
    return projectFaChatMessage(_messages, index);
  }

  /// Replaces rows for the source range [start]..[end] (inclusive) by
  /// reprojecting exactly that range and reconciling controller ops.
  Future<void> _replaceRange(
    int start,
    int end, {
    required Stopwatch watch,
  }) async {
    for (var i = start; i <= end && i < _messages.length; i++) {
      final newRow = _projectRow(i);
      if (i >= _rows.length) {
        _rows.add(newRow);
        _indexById[newRow.id] = i;
        await _insertRow(newRow);
        continue;
      }
      final oldRow = _rows[i];
      _indexById.remove(oldRow.id);
      _indexById[newRow.id] = i;
      if (_rowEquals(oldRow, newRow)) {
        _rows[i] = newRow;
        continue;
      }
      _rows[i] = newRow;
      await _updateRow(oldRow, newRow);
    }
  }

  void _reindex() {
    _indexById.clear();
    for (var i = 0; i < _rows.length; i++) {
      _indexById[_rows[i].id] = i;
    }
  }

  /// The start of the notice run containing [index], or null when the
  /// message is not a run member (a notice or a transparent empty
  /// assistant turn inside one). Mirrors the projection's grouping
  /// neighborhood exactly.
  int? _noticeRunStart(int index) {
    if (index < 0 || index >= _messages.length) return null;
    if (!_isRunMember(index)) return null;
    var start = index;
    while (start > 0 && _isRunMember(start - 1)) {
      start--;
    }
    return start;
  }

  int _noticeRunEnd(int index) {
    var end = index;
    while (end + 1 < _messages.length && _isRunMember(end + 1)) {
      end++;
    }
    return end;
  }

  bool _isRunMember(int index) =>
      isFaSystemNoticeContent(_messages[index].content) ||
      _isEmptyAssistant(_messages[index]);

  bool _isEmptyAssistant(FaChatMessage chat) =>
      chat.role == 'assistant' &&
      chat.content.trim().isEmpty &&
      chat.attachments.isEmpty;

  /// Row equality for the controller reconciliation (same predicate shape
  /// as the screen's `_messageChanged`).
  bool _rowEquals(Message a, Message b) {
    if (a.runtimeType != b.runtimeType) return false;
    if (a.id != b.id) return false;
    return switch (a) {
      TextMessage textA => textA.text == (b as TextMessage).text,
      // ignore: unnecessary_cast
      CustomMessage customA =>
        customA.metadata?.toString() ==
            // ignore: unnecessary_cast
            (b as CustomMessage).metadata?.toString(),
      ImageMessage imageA =>
        // ignore: unnecessary_cast
        imageA.source == (b as ImageMessage).source &&
            // ignore: unnecessary_cast
            imageA.text == (b as ImageMessage).text,
      _ => true,
    };
  }

  void _emit(FaChatDeltaDiagnostic event) {
    _onDiagnostic?.call(event);
  }

  FaChatDeltaDiagnostic _event(
    String op,
    FaChatDelta delta,
    int rows,
    Stopwatch watch, {
    String? id,
  }) => FaChatDeltaDiagnostic(
    op: op,
    revision: delta.revision,
    id: id,
    rows: rows,
    micros: watch.elapsedMicroseconds,
  );
}
