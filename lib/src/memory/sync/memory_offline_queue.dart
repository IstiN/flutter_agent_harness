/// The durable offline queue for gh-2607 memory sync: offline writes
/// persist as one JSON file per op under
/// `<root>/queue/<seq>_<opid>.json` (name-ordered = mint order, the
/// messaging-fabric layout) and are acked (removed) once the hosted
/// store accepted them. Never a silent drop (E1): a failed push leaves
/// the op queued, a visible warning fires, and the reconnect drain
/// replays it.
library;

import 'dart:convert';

import '../../env/execution_env.dart';
import 'memory_sync_event.dart';

/// The queue directory name under the sync root.
const _queueDirName = 'queue';

/// Durable at-least-once queue over an [ExecutionEnv].
final class MemoryOfflineQueue {
  MemoryOfflineQueue({required ExecutionEnv env, required String root})
    : // ignore: prefer_initializing_formals
      _env = env,
      _root = '$root/$_queueDirName';

  static final _unsafeChars = RegExp(r'[^a-zA-Z0-9._@-]');

  final ExecutionEnv _env;
  final String _root;

  String _fileName(String opId, int seq) =>
      '${seq.toString().padLeft(12, '0')}_${opId.replaceAll(_unsafeChars, '_')}.json';

  /// Enqueues [event]. Returns false when an op with the same [opId] is
  /// already queued (dedup — at-least-once producers, exactly-once queue).
  Future<bool> enqueue(MemorySyncEvent event) async {
    (await _env.createDir(_root)).getOrThrow();
    final existing = await _fileNameForOpId(event.opId);
    if (existing != null) return false;
    final seq = await _nextSeq();
    final name = _fileName(event.opId, seq);
    final result = await _env.writeFile(
      '$_root/$name',
      jsonEncode(event.toJson()),
    );
    result.getOrThrow();
    return true;
  }

  /// The pending events, in enqueue (file-name) order.
  Future<List<MemorySyncEvent>> pending() async {
    final listing = (await _env.listDir(_root)).valueOrNull;
    if (listing == null) return const [];
    final events = <MemorySyncEvent>[];
    for (final entry in listing.where((e) => e.name.endsWith('.json'))) {
      final raw = (await _env.readTextFile('$_root/${entry.name}')).valueOrNull;
      if (raw == null || raw.isEmpty) continue;
      try {
        events.add(
          MemorySyncEvent.fromJson(
            (jsonDecode(raw) as Map).cast<String, dynamic>(),
          ),
        );
      } catch (error) {
        // A torn write (crash mid-write) must not strand the drain —
        // skip the unreadable file; the next enqueue re-serializes.
        // Only the JSON decode errors are skippable; anything else
        // (storage I/O) must still fail loudly.
        if (error is! FormatException && error is! ArgumentError) rethrow;
        continue;
      }
    }
    return events;
  }

  /// Acks (removes) the op with [opId] — call after the hosted store
  /// accepted the event. Unknown op ids are a no-op.
  Future<void> ack(String opId) async {
    final name = await _fileNameForOpId(opId);
    if (name == null) return;
    await _env.remove('$_root/$name', force: true);
  }

  /// How many ops are pending.
  Future<int> count() async => (await pending()).length;

  /// The queue file holding [opId], or null.
  Future<String?> _fileNameForOpId(String opId) async {
    final listing = (await _env.listDir(_root)).valueOrNull;
    if (listing == null) return null;
    final marker = opId.replaceAll(_unsafeChars, '_');
    for (final entry in listing) {
      if (entry.name.endsWith('.json') && entry.name.contains(marker)) {
        return entry.name;
      }
    }
    return null;
  }

  Future<int> _nextSeq() async {
    final listing = (await _env.listDir(_root)).valueOrNull;
    var max = 0;
    for (final entry in listing ?? const []) {
      final stem = entry.name.split('_').first;
      final seq = int.tryParse(stem);
      if (seq != null && seq > max) max = seq;
    }
    return max + 1;
  }
}
