/// The gh-2607 full revisit + GC pass (AC5): one deterministic sweep over
/// ALL notes applying the memory-lifecycle criteria —
///
/// - **duplicates**: notes whose normalized content fingerprint
///   (`memoryTextFingerprint`) matches an earlier note are "the same
///   fact" — the first-seen copy is kept, the rest are removed (the
///   at-least-once sync makes dupes across runners an expected state);
/// - **time-bounded facts**: text that only held while a problem was
///   unsolved ("currently", "for now", "temporary workaround",
///   "superseded", …) is exactly what the lifecycle rule says must rot
///   (docs/agents/memory-usage.md — supersede = delete + add, never leave
///   solved problems behind).
///
/// Pure and deterministic: no wall clock, no LLM — the same corpus always
/// revisits to the same decisions (a curated corpus test pins that, and
/// the removal report records what and why).
library;

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

/// One note as the engine sees it.
final class MemoryRevisitNote {
  const MemoryRevisitNote({required this.id, required this.text});

  final String id;
  final String text;
}

/// One removal decision: which note and why.
final class MemoryRevisitRemoval {
  const MemoryRevisitRemoval({required this.id, required this.reason});

  final String id;
  final String reason;
}

/// The pass outcome: removals (with reasons) and what survived.
final class MemoryRevisitReport {
  const MemoryRevisitReport({required this.removals, required this.keptIds});

  final List<MemoryRevisitRemoval> removals;
  final List<String> keptIds;

  List<String> get removedIds => [for (final r in removals) r.id];
}

/// The revisit engine (see the library docs).
abstract final class MemoryRevisit {
  /// Time-bounded fact markers: ONLY explicitly self-timed phrases —
  /// text that declares its own expiry ("for now", "temporary
  /// workaround", "superseded by"). The gh-2607 review rejected the
  /// original broad word list: "currently", "broken", "workaround",
  /// "obsolete" appear in genuinely durable facts ("auth is currently
  /// broken on Windows runners — use Linux"), and a substring match
  /// cannot tell "still true" from "stale" while the deletion propagates
  /// irreversibly to every replica. Word-bound anchored, plain case — no
  /// wall clock, no LLM, deterministic by construction. Deletions on
  /// these markers still require the explicit reap opt-in (the report
  /// alone names the candidates).
  static final _temporalMarkers = RegExp(
    r'\b(temporary\s+workaround|for\s+now|superseded\s+by)\b',
    caseSensitive: false,
  );

  /// Revisits [notes] (in store order): reports the removals (duplicates
  /// after the first occurrence, time-bounded facts) and the survivors.
  static MemoryRevisitReport revisit(List<MemoryRevisitNote> notes) {
    final removals = <MemoryRevisitRemoval>[];
    final keptIds = <String>[];
    final seenHashes = <String, String>{}; // fingerprint -> kept note id
    for (final note in notes) {
      final fingerprint = memoryTextFingerprint(note.text);
      final firstSeen = seenHashes[fingerprint];
      if (firstSeen != null) {
        removals.add(
          MemoryRevisitRemoval(
            id: note.id,
            reason:
                'duplicate of $firstSeen (same normalized content '
                'fingerprint)',
          ),
        );
        continue;
      }
      final marker = _temporalMarkers.firstMatch(note.text);
      if (marker != null) {
        removals.add(
          MemoryRevisitRemoval(
            id: note.id,
            reason:
                'time-bounded fact (matched "${marker.group(0)}" — solved '
                'problems must rot, supersede = delete + add)',
          ),
        );
        continue;
      }
      keptIds.add(note.id);
      seenHashes[fingerprint] = note.id;
    }
    return MemoryRevisitReport(removals: removals, keptIds: keptIds);
  }
}
