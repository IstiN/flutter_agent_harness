/// Logical (Lamport) stamp ordering for gh-2607 memory sync.
///
/// Every memory sync event carries a [SyncStamp] minted from the
/// replica-local [MemoryClock]. Ordering is the conflict-free deletion
/// contract:
///
/// - a higher counter wins (causally-later events);
/// - at an EQUAL counter a **delete beats an add** — a stale add racing a
///   delete never resurrects the note;
/// - at an equal counter and kind the runner id breaks the tie, so any two
///   replicas compare any two stamps identically (total order, no wall
///   clock — machines with skewed clocks still converge, E7).
///
/// A strictly newer same-id add wins by ordering; the id scheme (sequential
/// index + content-hash suffix) means a genuinely new note always mints a
/// new id, so that case is a re-creation, not a resurrection.
library;

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

/// The two sync operations a replica can carry for one note id.
enum SyncOpKind { add, delete }

/// The wire name of each op kind (stable JSON contract).
const _kindNames = {SyncOpKind.add: 'add', SyncOpKind.delete: 'delete'};

SyncOpKind _kindFromName(Object? name) => switch (name) {
  'add' => SyncOpKind.add,
  'delete' => SyncOpKind.delete,
  _ => throw ArgumentError.value(name, 'kind', 'unknown sync op kind'),
};

/// (counter, kind, runnerId) with the total order described above.
final class SyncStamp implements Comparable<SyncStamp> {
  const SyncStamp({
    required this.counter,
    required this.kind,
    required this.runnerId,
  });

  /// Rebuilds a stamp from its [SyncStamp.toJson] map. Unknown kind
  /// names throw [ArgumentError] — a corrupt queue file must surface,
  /// not silently reorder.
  factory SyncStamp.fromJson(Map<String, dynamic> json) => SyncStamp(
    counter: (json['counter'] as num).toInt(),
    kind: _kindFromName(json['kind']),
    runnerId: json['runnerId'] as String,
  );

  /// The replica-local Lamport counter.
  final int counter;

  /// The op kind — ranks into the comparison (delete > add at one counter).
  final SyncOpKind kind;

  /// The runner/agent identity that minted the event (tie-break + audit).
  final String runnerId;

  int get _kindRank => kind == SyncOpKind.delete ? 1 : 0;

  @override
  int compareTo(SyncStamp other) {
    if (counter != other.counter) return counter.compareTo(other.counter);
    if (_kindRank != other._kindRank) return _kindRank - other._kindRank;
    return runnerId.compareTo(other.runnerId);
  }

  bool operator >(SyncStamp other) => compareTo(other) > 0;
  bool operator <(SyncStamp other) => compareTo(other) < 0;

  @override
  bool operator ==(Object other) =>
      other is SyncStamp &&
      counter == other.counter &&
      kind == other.kind &&
      runnerId == other.runnerId;

  @override
  int get hashCode => Object.hash(counter, kind, runnerId);

  @override
  String toString() => '$runnerId@$counter:${_kindNames[kind]}';

  Map<String, dynamic> toJson() => {
    'counter': counter,
    'kind': _kindNames[kind],
    'runnerId': runnerId,
  };
}

/// Per-replica Lamport clock: a monotonically increasing counter with the
/// runner id attached. `tick` mints local events; `observe` lifts the
/// counter past a foreign stamp so the next local event outranks everything
/// this replica has seen (the classic Lamport receive rule). No wall clock
/// anywhere (E7).
final class MemoryClock {
  MemoryClock({required this.runnerId, int seed = 0}) : _counter = seed;

  String runnerId;
  int _counter;

  /// The current counter (the next tick is counter + 1).
  int get counter => _counter;

  /// Advances the counter and returns the new value.
  int tick() => ++_counter;

  /// Lifts the counter past [foreign] when the foreign counter is newer
  /// (the merge rule feeds every observed event stamp through here).
  void observe(int foreign) {
    if (foreign > _counter) _counter = foreign;
  }

  /// Mints an add event for [noteId] with a fresh stamp.
  MemorySyncEvent mintAdd({
    required String noteId,
    required String text,
    List<String> tags = const [],
    bool sensitive = false,
  }) {
    final counter = tick();
    return MemorySyncEvent(
      opId: '$runnerId@$counter:add',
      kind: SyncOpKind.add,
      noteId: noteId,
      stamp: SyncStamp(
        counter: counter,
        kind: SyncOpKind.add,
        runnerId: runnerId,
      ),
      text: text,
      tags: tags,
      sensitive: sensitive,
    );
  }

  /// Mints a delete (tombstone) event for [noteId] with a fresh stamp.
  MemorySyncEvent mintDelete({required String noteId}) {
    final counter = tick();
    return MemorySyncEvent(
      opId: '$runnerId@$counter:delete',
      kind: SyncOpKind.delete,
      noteId: noteId,
      stamp: SyncStamp(
        counter: counter,
        kind: SyncOpKind.delete,
        runnerId: runnerId,
      ),
    );
  }

  /// Mints an event from a DEQUEUED queue payload: the queue persists the
  /// original stamp and op id, so a replay after reconnect applies with the
  /// stamp the event was minted with (never a re-tick).
  MemorySyncEvent replay(MemorySyncEvent event) => event;
}

/// One memory sync event: an add (with the note payload) or a delete
/// (tombstone). Carries its own [stamp], a dedupable [opId] (at-least-once
/// delivery → exactly-once effect: applying the same opId twice is a
/// no-op) and a [contentHash] used by the revisit/migration dedup.
final class MemorySyncEvent {
  const MemorySyncEvent({
    required this.opId,
    required this.kind,
    required this.noteId,
    required this.stamp,
    this.text,
    this.tags = const [],
    this.sensitive = false,
  });

  /// Rebuilds an event from its [MemorySyncEvent.toJson] map.
  factory MemorySyncEvent.fromJson(Map<String, dynamic> json) {
    final kind = _kindFromName(json['kind']);
    return MemorySyncEvent(
      opId: json['opId'] as String,
      kind: kind,
      noteId: json['noteId'] as String,
      stamp: SyncStamp.fromJson((json['stamp'] as Map).cast<String, dynamic>()),
      text: json['text'] as String?,
      tags: (json['tags'] as List?)?.cast<String>() ?? const [],
      sensitive: json['sensitive'] == true,
    );
  }

  /// Stable identity for exactly-once application.
  final String opId;

  final SyncOpKind kind;

  /// The note id this event applies to (dedup by note id).
  final String noteId;

  final SyncStamp stamp;

  /// The note payload (add events only; null on deletes).
  final String? text;

  final List<String> tags;

  /// First-class sensitive flag carried alongside the payload so a remote
  /// materialization keeps the marking (0.2.6).
  final bool sensitive;

  /// Stable content hash of text + tags (migration/revisit dedup, E6).
  /// The package's text fingerprint (sha256 over the normalized text) plus
  /// a tag digest — equality means "the same fact", not "the same id".
  String get contentHash =>
      memoryTextFingerprint('$text\u{1e}${tags.join('\u{1f}')}');

  @override
  bool operator ==(Object other) =>
      other is MemorySyncEvent &&
      opId == other.opId &&
      kind == other.kind &&
      noteId == other.noteId &&
      stamp == other.stamp &&
      text == other.text &&
      sensitive == other.sensitive &&
      const ListEquality().equals(tags, other.tags);

  @override
  int get hashCode => Object.hash(opId, kind, noteId, stamp, text, sensitive);

  @override
  String toString() => 'MemorySyncEvent($opId, $noteId)';

  Map<String, dynamic> toJson() => {
    'opId': opId,
    'kind': _kindNames[kind],
    'noteId': noteId,
    'stamp': stamp.toJson(),
    if (text != null) 'text': text,
    if (tags.isNotEmpty) 'tags': tags,
    if (sensitive) 'sensitive': true,
  };
}

/// Element-wise list equality for [MemorySyncEvent.==].
class ListEquality {
  const ListEquality();

  bool equals(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
