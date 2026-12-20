/// The hosted-store replica for gh-2607 memory sync: the seam between a
/// replica (local cache or hosted backend) and the sync controller.
///
/// `KbMemoryReplica` adapts any package [KbStorage] (file-backed local
/// store today, `HttpKbStorage` for the hosted backend) to the replica
/// contract:
///
/// - **per-op event objects** under `sync/events/<sha256(opId)>.md` —
///   one whole-object write per op, never a read-modify-write of a
///   shared log (gh-2607 review: the original single `sync/events.jsonl`
///   file lost events when two runners pushed concurrently, because
///   `HttpKbStorage.writeFile` is a plain whole-file PUT — last writer
///   wins). Two runners pushing different ops touch different objects;
///   re-pushing the same op rewrites identical content (idempotent,
///   at-least-once safe);
/// - materialized `note/` entities so the store keeps working for every
///   other reader (search, list, the `<memory>` prompt section) — an add
///   writes the note, a delete removes the materialized copy while the
///   tombstone object stays;
/// - cursored pagination over the stamp-sorted op list: cursors are
///   post-parse indexes, so a delete racing a pull never yields the
///   deleted id twice (E3) and corrupt (torn) objects are skipped, never
///   fatal.
///
/// Pure Dart: the storage adapter does all I/O, so web stays compileable.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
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

  /// Appends [events] to the replication store (and materializes/retires
  /// the note entities). At-least-once: re-pushing an applied op id is
  /// deduped downstream by the merge engine, not here.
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

  /// The per-op event prefix: each op is its OWN object — one
  /// whole-object write per op, never a read-modify-write of a shared
  /// file (the old single `sync/events.jsonl` log lost events when two
  /// runners pushed concurrently over a plain whole-file PUT).
  static const eventDirPrefix = 'sync/events/';

  /// The per-op object path for [opId]: the URL/filename-safe sha256
  /// digest (op ids carry `@`/`:`/path characters; the JSON payload
  /// carries the verbatim opId). The same op always maps to the same
  /// object, so a re-push is an idempotent content rewrite.
  static String eventPath(String opId) =>
      '$eventDirPrefix${sha256.convert(utf8.encode(opId))}.md';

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
    final events = await _readAll();
    final end = cursor + pageSize;
    final slice = <MemorySyncEvent>[];
    var i = cursor;
    for (; i < events.length && i < end; i++) {
      slice.add(events[i]);
    }
    return ReplicaPullPage(
      events: slice,
      nextCursor: i < events.length ? i : null,
    );
  }

  @override
  Future<void> push(Iterable<MemorySyncEvent> events) async {
    for (final event in events) {
      // One whole-object write per op: two runners pushing different ops
      // touch different objects, so a concurrent push can never lose an
      // event (last-writer-wins over one shared file could). Re-pushing
      // the same op rewrites identical content — idempotent.
      await _storage.writeFile(
        eventPath(event.opId),
        jsonEncode(event.toJson()),
      );
      switch (event.kind) {
        case SyncOpKind.add:
          await _storage.writeEntity('note', event.noteId, _renderNote(event));
        case SyncOpKind.delete:
          await _storage.deleteEntity('note', event.noteId);
      }
    }
  }

  /// Every stored op, in stamp order — the merge engine's total order
  /// (counter, kind, runner id), op id as the final tie-break. Per-op
  /// objects have no inherent sequence, so the sort makes pulls
  /// deterministic on every storage. Corrupt (torn) objects are skipped,
  /// never fatal; only pages of this list are parsed per pull, so a page
  /// never re-reads the whole store's payloads.
  Future<List<MemorySyncEvent>> _readAll() async {
    final paths = await _storage.listFilePaths(eventDirPrefix);
    final events = <MemorySyncEvent>[];
    for (final path in paths) {
      if (!path.startsWith(eventDirPrefix)) continue;
      final raw = await _storage.readFile(path);
      if (raw == null || raw.isEmpty) continue;
      try {
        events.add(
          MemorySyncEvent.fromJson(
            (jsonDecode(raw) as Map).cast<String, dynamic>(),
          ),
        );
      } on Object {
        continue; // corrupt object — skip, never fatal
      }
    }
    events.sort(_stampOrder);
    return events;
  }

  static int _stampOrder(MemorySyncEvent a, MemorySyncEvent b) {
    final byStamp = a.stamp.compareTo(b.stamp);
    if (byStamp != 0) return byStamp;
    return a.opId.compareTo(b.opId);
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
    final markdown = KbMarkdownRenderer().renderNote(note, 'fa-sync');
    return event.sensitive ? withSensitiveFlag(markdown, true) : markdown;
  }
}
