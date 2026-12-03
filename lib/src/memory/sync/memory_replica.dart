/// The hosted-store replica for gh-2607 memory sync: the seam between a
/// replica (local cache or hosted backend) and the sync controller.
///
/// `KbMemoryReplica` adapts any package [KbStorage] (file-backed local
/// store today, `HttpKbStorage` for the hosted backend) to the replica
/// contract:
///
/// - an append-only `sync/events.jsonl` replication log (at-least-once:
///   events are never rewritten, pulls are replayable);
/// - materialized `note/` entities so the store keeps working for every
///   other reader (search, list, the `<memory>` prompt section) — an add
///   writes the note, a delete removes the materialized copy while the
///   tombstone stays in the log;
/// - cursored pagination over the log: cursors are post-parse indexes,
///   so a delete racing a pull never yields the deleted id twice (E3)
///   and corrupt (torn) log lines are skipped, never fatal.
///
/// Pure Dart: the storage adapter does all I/O, so web stays compileable.
library;

import 'dart:convert';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

import 'memory_sync_event.dart';

/// The replica contract the sync controller programs against (fake in the
/// ITs, [KbMemoryReplica] in production).
abstract interface class MemoryReplica {
  /// Whether the backend answers at all (E1: unreachable → offline mode).
  Future<bool> isReachable();

  /// Reads up to [pageSize] events after [cursor]. [ReplicaPullPage.nextCursor]
  /// is null once the end is reached; the same cursor returns the same
  /// events (at-least-once pulls).
  Future<ReplicaPullPage> pull({int cursor = 0, int pageSize = 200});

  /// Appends [events] to the replication log (and materializes/retires the
  /// note entities). At-least-once: re-pushing an applied op id is deduped
  /// downstream by the merge engine, not here.
  Future<void> push(Iterable<MemorySyncEvent> events);
}

/// One page of a [MemoryReplica.pull].
final class ReplicaPullPage {
  const ReplicaPullPage({required this.events, this.nextCursor});

  final List<MemorySyncEvent> events;

  /// The cursor to pass to the next [MemoryReplica.pull]; null = end.
  final int? nextCursor;
}

/// The [MemoryReplica] over a package [KbStorage] (see the library docs).
final class KbMemoryReplica implements MemoryReplica {
  KbMemoryReplica(this._storage);

  /// The replication log path, relative to the store root.
  static const eventLogPath = 'sync/events.jsonl';

  /// Deterministic epoch for the materialized notes' date frontmatter:
  /// the logical stamp counter orders notes (no wall clock anywhere, E7).
  static final _epoch = DateTime.utc(1970);

  final KbStorage _storage;

  @override
  Future<bool> isReachable() async {
    try {
      await _storage.loadContext();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<ReplicaPullPage> pull({int cursor = 0, int pageSize = 200}) async {
    final events = await _readLog();
    final end = cursor + pageSize;
    final slice = <MemorySyncEvent>[];
    var i = cursor;
    for (; i < events.length && i < end; i++) {
      slice.add(events[i]);
    }
    return ReplicaPullPage(events: slice, nextCursor: i < events.length ? i : null);
  }

  @override
  Future<void> push(Iterable<MemorySyncEvent> events) async {
    final lines = await _readLog();
    for (final event in events) {
      lines.add(event);
      switch (event.kind) {
        case SyncOpKind.add:
          await _storage.writeEntity('note', event.noteId, _renderNote(event));
        case SyncOpKind.delete:
          await _storage.deleteEntity('note', event.noteId);
      }
    }
    await _writeLog(lines);
  }

  /// The parsed log (corrupt lines skipped — a torn write must not strand
  /// pulls; the log is append-only so a re-push re-serializes cleanly).
  Future<List<MemorySyncEvent>> _readLog() async {
    final raw = await _storage.readFile(eventLogPath);
    if (raw == null || raw.isEmpty) return <MemorySyncEvent>[];
    final events = <MemorySyncEvent>[];
    for (final line in raw.split('\n')) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = (jsonDecode(line) as Map).cast<String, dynamic>();
        events.add(MemorySyncEvent.fromJson(decoded));
      } on Object {
        continue; // corrupt line — skip, never fatal
      }
    }
    return events;
  }

  Future<void> _writeLog(List<MemorySyncEvent> events) async {
    final buffer = StringBuffer();
    for (final event in events) {
      buffer.writeln(jsonEncode(event.toJson()));
    }
    await _storage.writeFile(eventLogPath, buffer.toString());
  }

  /// Materializes an add event as the package's note markdown so any
  /// other reader (search/list/prompt section) sees the same note.
  String _renderNote(MemorySyncEvent event) => renderSyncNote(event);

  /// The note markdown for a sync add event — shared with the local-cache
  /// materialization path (remote adds land as the same markdown).
  static String renderSyncNote(MemorySyncEvent event) {
    final stamp = event.stamp;
    final date = _epoch.add(Duration(days: stamp.counter)).toIso8601String();
    final note = Note(
      id: event.noteId,
      text: event.text ?? '',
      area: 'project',
      topics: const [],
      tags: event.tags,
      author: stamp.runnerId,
      date: date.substring(0, 10),
      answersQuestions: const [],
      links: const [],
    );
    return KbMarkdownRenderer().renderNote(note, 'fa-sync');
  }
}
