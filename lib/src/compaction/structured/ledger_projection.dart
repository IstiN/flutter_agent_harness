// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a BSD-style license found in the
// LICENSE file in the root directory of this source tree.

/// The structured engine's checkpoint-projection vocabulary: the ledger
/// view the walk sees, the per-record projection it weighs, the picked
/// range it folds, and the pure helpers that walk them.
///
/// Extracted from `engine.dart` (PR gh-2804's loc-gate lap): the library
/// aggregate must stay under the crap4dart `loc` cap, and these members
/// are pure functions over their explicit arguments — no engine state.
library;

import '../../session/session_record.dart';
import 'ledger.dart';
import 'projection.dart';

/// The ledger view the checkpoint walk sees: the projection's ledger,
/// view state, visible records, seq index and the whole (post
/// classic-transform) branch path.
final class LedgerView {
  const LedgerView(this.ledger, this.state, this.visible, this.seqs, this.path);

  final ContextLedger ledger;
  final StructuredViewState state;
  final List<SessionRecord> visible;
  final RecordSeqIndex seqs;

  /// The whole (post-classic-transform) branch: visible AND hidden
  /// records. The checkpoint walk projects this to weigh hidden records
  /// at their marker size (issue #387 consolidation).
  final List<SessionRecord> path;
}

/// One record in the projected checkpoint walk: its id and its wire
/// cost (payload tokens for visible records, marker tokens for hidden).
final class ProjectedEntry {
  const ProjectedEntry(this.recordId, this.tokens);

  final String recordId;
  final int tokens;
}

/// The checkpoint range a pass picked: its boundary record ids, every
/// record id it covers, and the view it was measured against.
final class CkptRange {
  const CkptRange({
    required this.firstRecordId,
    required this.lastRecordId,
    required this.coveredRecordIds,
    required this.state,
    required this.visible,
    required this.seqs,
  });

  final String firstRecordId;
  final String lastRecordId;
  final List<String> coveredRecordIds;
  final StructuredViewState state;
  final List<SessionRecord> visible;
  final RecordSeqIndex seqs;
}

/// Projects the view's branch path into per-record wire costs: visible
/// records at their payload size, hidden records at their marker size
/// (issue #387 — the walk must see marker overhead or it can never
/// consolidate it).
List<ProjectedEntry> projectedEntries(LedgerView view) {
  final projected = <ProjectedEntry>[];
  for (final record in view.path) {
    if (!view.state.isCovered(record.id) && projectsStructured(record)) {
      final seq = view.seqs.seqOf(record.id) ?? 0;
      final hidden = view.state.hiddenRecordIds.contains(record.id);
      projected.add(
        ProjectedEntry(
          record.id,
          hidden ? hiddenMarkerTokens(record, seq) : recordTokens(record),
        ),
      );
    }
  }
  return projected;
}

/// The projected records a checkpoint may fold: not a pin (issue #1379
/// tier 2), not the newest real user turn (gh-2411), not open mail.
List<ProjectedEntry> foldableEntries(
  LedgerView view,
  List<ProjectedEntry> projected,
  Set<String> userTurn,
  Set<String> openMail,
) {
  return [
    for (final entry in projected)
      if (!nonFoldable(view, entry.recordId, userTurn) &&
          !isProtectedMail(view, entry.recordId, openMail))
        entry,
  ];
}

/// The keep-recent walk over the FOLDABLE path only: walk backward from
/// the newest foldable entry until [seededBudget] is exhausted; the cut
/// lands on the first entry that no longer fits. A non-positive seed
/// (the protected turn outweighed the budget) keeps nothing foldable —
/// the whole foldable prefix folds.
int keepRecentCut(List<ProjectedEntry> foldable, int seededBudget) {
  if (seededBudget <= 0) return foldable.length;
  var tailBudget = seededBudget;
  for (var i = foldable.length - 1; i >= 0; i--) {
    tailBudget -= foldable[i].tokens;
    if (tailBudget <= 0) return i;
  }
  return foldable.length;
}

/// Snap a walk cut inward at group boundaries: a range never splits a
/// pair.
int snapInwardAtGroupBoundary(
  List<ProjectedEntry> foldable,
  int cut,
  ContextLedger ledger,
) {
  var snapped = cut;
  while (snapped > 1 && sharesGroup(foldable, snapped, ledger)) {
    snapped--;
  }
  return snapped;
}

/// The ids a checkpoint range covers: every member plus each member's
/// whole pair group.
Set<String> coveredRecordIds(
  ContextLedger ledger,
  List<ProjectedEntry> members,
) {
  final coveredIds = <String>{};
  for (final member in members) {
    coveredIds.add(member.recordId);
    coveredIds.addAll(ledger.groupOf(member.recordId));
  }
  return coveredIds;
}

/// Whether [recordId]'s whole pair group can never fold into a
/// checkpoint: a pin (issue #1379 tier 2) or the newest real user turn
/// (gh-2411).
bool nonFoldable(LedgerView view, String recordId, Set<String> userTurn) {
  final group = view.ledger.groupOf(recordId);
  return group.any(
    (id) => view.state.pinnedRecordIds.contains(id) || userTurn.contains(id),
  );
}

/// Whether [recordId]'s pair group contains inbound mail awaiting a
/// reply — folding it would fold an unanswered question.
bool isProtectedMail(LedgerView view, String recordId, Set<String> openMail) {
  if (openMail.isEmpty) return false;
  final group = view.ledger.groupOf(recordId);
  return group.any(openMail.contains);
}

/// Whether the entries on both sides of a walk cut share a pair group —
/// the cut must snap inward so a range never splits a pair.
bool sharesGroup(List<ProjectedEntry> entries, int cut, ContextLedger ledger) {
  if (cut >= entries.length) return false;
  return ledger
      .groupOf(entries[cut - 1].recordId)
      .contains(entries[cut].recordId);
}

/// The ledger entries a hide pass may pick: everything before the
/// protected recency tail ([protectLastN]), minus exempt entries.
List<LedgerEntry> hideableEntries(ContextLedger ledger, int protectLastN) {
  final tailStart = ledger.entries.length - protectLastN < 0
      ? 0
      : ledger.entries.length - protectLastN;
  return [
    for (var i = 0; i < tailStart; i++)
      if (!ledger.entries[i].exempt) ledger.entries[i],
  ];
}

/// Returns the group's token weight, or null when vetoed (a member in
/// [protectedTail]).
int? hideableGroupTokens(
  Map<String, int> tokensById,
  Iterable<String> group,
  Set<String> protectedTail,
) {
  var groupTokens = 0;
  for (final id in group) {
    if (protectedTail.contains(id)) return null;
    groupTokens += tokensById[id] ?? 0;
  }
  return groupTokens;
}

/// The diagnostic name of the ledger's largest entry — the exhaustion
/// receipt's "largest remaining record" hint.
String largestEntry(ContextLedger ledger) {
  LedgerEntry largest = ledger.entries.first;
  for (final entry in ledger.entries) {
    if (entry.tokens > largest.tokens) largest = entry;
  }
  return '[${largest.seq}] ${largest.kind} ~${largest.tokens}tok';
}
