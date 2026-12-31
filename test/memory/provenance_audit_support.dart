// gh-2880 — the corpus-audit engine behind
// `provenance_record_test.dart`.
//
// The engine is a pure function over (corpus directory, record content,
// audited id sets): it returns every drift as a coded, actionable
// [ProvenanceViolation]. The audited id sets come from the FROZEN
// snapshot `test/memory/provenance_corpus_audit.json` (regenerated only
// as part of a new full corpus audit via
// `scripts/gen_memory_provenance_snapshot.dart`), which is what lets the
// guard stay green while the live corpus evolves:
//
// - audited-live ids must exist in `notes/` — or have moved to
//   `deleted/` WITH a reason entry in the record (a deliberate
//   `memory delete` of a pre-audit note, the gh-2794 supersede class);
// - audited tombstones must stay in `deleted/` and stay named in the
//   record;
// - the record's historical sections/literals must stay present and its
//   headline totals must agree with the snapshot;
// - post-audit corpus evolution — NEW note files (the normal
//   `memory_add`/auto-save path) and tombstones of post-audit ids — is
//   unconstrained beyond collisions and empty/frontmatter checks, so a
//   routine memory write never needs a record or test edit (#2877).
//
// The violation `code` constants are a stable API: the sandbox tests in
// `provenance_record_test.dart` assert on them.
import 'dart:io';

/// One drift finding: a stable [code] plus an actionable [message]
/// naming the exact id and the fixing action.
class ProvenanceViolation {
  const ProvenanceViolation(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

// Violation codes (stable — sandbox tests assert on them).
const recordMissingCode = 'recordMissing';
const markerMissingCode = 'markerMissing';
const recordTotalLiveMismatchCode = 'recordTotalLiveMismatch';
const recordTotalTombstoneMismatchCode = 'recordTotalTombstoneMismatch';
const localOnlyCountMismatchCode = 'localOnlyCountMismatch';
const localOnlyIdUnknownCode = 'localOnlyIdUnknown';
const restoredTombstoneUnknownCode = 'restoredTombstoneUnknown';
const auditedTombstoneMissingCode = 'auditedTombstoneMissingOnDisk';
const auditedTombstoneUnrecordedCode = 'auditedTombstoneUnrecorded';
const frozenDeletionUnlistedCode = 'frozenDeletionUnlisted';
const listedDeletionMissingCode = 'listedDeletionMissingOnDisk';
const auditedLiveMissingCode = 'auditedLiveMissing';
const auditedLiveTombstonedUnrecordedCode = 'auditedLiveTombstonedUnrecorded';
const idCollisionCode = 'idCollision';
const emptyNoteFileCode = 'emptyNoteFile';
const noteMissingFrontmatterCode = 'noteMissingFrontmatter';
const snapshotSelfInconsistentCode = 'snapshotSelfInconsistent';

/// Historical markers/sections the record must keep. These describe
/// COMPLETED audit history (gh-2607 restore, gh-2626 revisit + re-adds,
/// disclosed upstream defects, the wave + gh-2794 supersede sections) —
/// they never change when new notes are added, so pinning them costs
/// nothing and catches record corruption/rewrites.
const provenanceRequiredMarkers = <String>[
  '### Local-only notes kept',
  '### Tombstones (6 restored ids)',
  '### gh-2626 revisit',
  '### Store-maintenance deletions',
  '### gh-2794 supersede',
  '164 permanent deletions',
  'flutter_agent_memory#5',
  'unreadable',
  'n_0451_138e',
  'n_0452_49a4',
];

/// Delete-then-re-add ORIGINALS whose tombstone the record names in bare
/// form (the prose says `n_0004 → n_0451_138e`), exempted from the
/// section-list requirement — their accounting lives in the narrative.
const supersededReAddOriginals = <String>{'n_0004_428c0edd'};

final _fingerprintSuffix = RegExp(r'^(.*)_[0-9a-fA-F]{8}\.md$');
final _bareMentionPrefix = RegExp(r'^(.+)_[0-9a-f]{8}$');
final _noteIdInText = RegExp(r'n_[0-9]{3,4}(?:_[0-9a-f]{4})?');
final _deletionBullet = RegExp(r'^- (n_[0-9a-z_]+) —', multiLine: true);
final _liveTotal = RegExp(r'(\d+)\s+live\s+notes');
final _tombstoneTotal = RegExp(r'(\d+)\s+tombstones');
final _localOnlyProseCount = RegExp(
  r'(\d+)\s+ids?\s+from\s+(the\s+)?local[-\s]only',
);
final _sectionBoundary = RegExp(r'\n###? ');

/// `<id>_<fp8>.md` → id (strip the trailing 8-hex fingerprint suffix),
/// mirroring MemoryFileMirror.idFromEntityFileName (legacy bare names
/// keep the whole base).
String idOf(String baseName) {
  final m = _fingerprintSuffix.firstMatch(baseName);
  return m?.group(1) ?? baseName.replaceAll('.md', '');
}

/// The id as the record's prose tends to spell it: legacy
/// double-fingerprint names (e.g. `n_0004_428c0edd`) are mentioned in
/// their bare form (`n_0004`).
String _bareMentionKey(String id) =>
    _bareMentionPrefix.firstMatch(id)?.group(1) ?? id;

bool _mentionedIn(String record, String id) =>
    record.contains(id) || record.contains(_bareMentionKey(id));

Set<String> _idsIn(Directory corpusDir, String sub) {
  final dir = Directory('${corpusDir.path}/$sub');
  if (!dir.existsSync()) return {};
  return dir
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .map(idOf)
      .toSet();
}

/// The record body from the start of `headerPrefix` up to the next
/// `## `/`### ` header (or EOF), or null when the header is absent.
String? _section(String content, String headerPrefix) {
  final start = content.indexOf(headerPrefix);
  if (start < 0) return null;
  final rest = content.substring(start + headerPrefix.length);
  final boundary = _sectionBoundary.firstMatch(rest);
  return boundary == null ? rest : rest.substring(0, boundary.start);
}

int? _firstCount(String content, RegExp pattern) {
  final m = pattern.firstMatch(content);
  return m == null ? null : int.parse(m.group(1)!);
}

/// Runs the full corpus audit. See the library docs for the contract.
List<ProvenanceViolation> provenanceAuditViolations({
  required Directory corpusDir,
  required String record,
  required Set<String> auditedLive,
  required Set<String> auditedTombstones,
}) {
  final violations = <ProvenanceViolation>[];
  final recordPath = '${corpusDir.path}/PROVENANCE.md';
  final restoreHint =
      'restore it from git history (git checkout HEAD -- $recordPath)';
  final snapshotHint =
      'regenerating the snapshot is only valid as part of a NEW full corpus '
      'audit: dart run scripts/gen_memory_provenance_snapshot.dart';

  void add(String code, String message) =>
      violations.add(ProvenanceViolation(code, message));

  // ── snapshot self-consistency ──
  final selfCollision = auditedLive.intersection(auditedTombstones);
  if (selfCollision.isNotEmpty) {
    add(
      snapshotSelfInconsistentCode,
      'the audit snapshot is self-inconsistent — audited as BOTH live and '
      'tombstoned: ${selfCollision.join(', ')}; $snapshotHint',
    );
  }

  // ── the record itself ──
  if (record.trim().isEmpty) {
    add(
      recordMissingCode,
      'the provenance record is missing or empty — $restoreHint',
    );
  }
  for (final marker in provenanceRequiredMarkers) {
    if (!record.contains(marker)) {
      add(
        markerMissingCode,
        "the record lost the required historical marker '$marker' — "
        '$restoreHint; historical sections are immutable audit trail',
      );
    }
  }

  final liveTotal = _firstCount(record, _liveTotal);
  if (liveTotal == null) {
    add(
      recordTotalLiveMismatchCode,
      'the record no longer states its live-note total ("<n> live notes") '
      '— the headline totals must agree with the frozen audit snapshot '
      '(${auditedLive.length} live); $restoreHint',
    );
  } else if (liveTotal != auditedLive.length) {
    add(
      recordTotalLiveMismatchCode,
      "the record's stated live total ($liveTotal) disagrees with the "
      'frozen audit snapshot (${auditedLive.length} audited live ids) — '
      'update the headline totals ONLY as part of a new full corpus '
      'audit; $snapshotHint',
    );
  }

  final tombstoneTotal = _firstCount(record, _tombstoneTotal);
  if (tombstoneTotal == null) {
    add(
      recordTotalTombstoneMismatchCode,
      'the record no longer states its tombstone total ("<n> tombstones") '
      '— the headline totals must agree with the frozen audit snapshot '
      '(${auditedTombstones.length} tombstones); $restoreHint',
    );
  } else if (tombstoneTotal != auditedTombstones.length) {
    add(
      recordTotalTombstoneMismatchCode,
      "the record's stated tombstone total ($tombstoneTotal) disagrees "
      'with the frozen audit snapshot (${auditedTombstones.length} '
      'audited tombstone ids) — update the headline totals ONLY as part '
      'of a new full corpus audit; $snapshotHint',
    );
  }

  // Kept local-only section: the id list, its stated count, and the
  // audited set must agree.
  final localOnlyBody = _section(record, '### Local-only notes kept');
  if (localOnlyBody != null) {
    final listed = _noteIdInText
        .allMatches(localOnlyBody)
        .map((m) => m.group(0)!)
        .toSet();
    final statedCount = _firstCount(record, _localOnlyProseCount);
    if (statedCount == null) {
      add(
        localOnlyCountMismatchCode,
        "the record no longer states the kept local-only count ('<n> id(s) "
        "from local-only') — restore the split sentence next to the "
        "'### Local-only notes kept' list; $restoreHint",
      );
    } else if (statedCount != listed.length) {
      add(
        localOnlyCountMismatchCode,
        "the '### Local-only notes kept' list holds ${listed.length} ids "
        "but the record's prose claims $statedCount — align the list "
        'with its stated count',
      );
    }
    for (final id in listed.difference(auditedLive)) {
      add(
        localOnlyIdUnknownCode,
        "local-only kept id '$id' is not part of the audited live set — "
        '$restoreHint or $snapshotHint',
      );
    }
  }

  // Restored-tombstone section: its ids must be audited tombstones.
  final restoredBody = _section(record, '### Tombstones (6 restored ids)');
  final restoredSectionIds = restoredBody == null
      ? <String>{}
      : _noteIdInText.allMatches(restoredBody).map((m) => m.group(0)!).toSet();
  if (restoredBody != null) {
    for (final id in restoredSectionIds.difference(auditedTombstones)) {
      add(
        restoredTombstoneUnknownCode,
        "restored tombstone id '$id' is not part of the audited tombstone "
        'set — $restoreHint or $snapshotHint',
      );
    }
  }

  // ── the corpus on disk ──
  final notesIds = _idsIn(corpusDir, 'notes');
  final deletedIds = _idsIn(corpusDir, 'deleted');

  for (final id in auditedTombstones.difference(deletedIds)) {
    add(
      auditedTombstoneMissingCode,
      "'$id' is an audited tombstone but no deleted/ file carries it — the "
      "tombstone file was removed or altered; restore it "
      '(git checkout HEAD -- ${corpusDir.path}/deleted/) or, if this is '
      'a new full corpus audit, $snapshotHint',
    );
  }

  for (final id in auditedTombstones.where((id) => !_mentionedIn(record, id))) {
    add(
      auditedTombstoneUnrecordedCode,
      "audited tombstone '$id' is no longer mentioned anywhere in the "
      'record — restore its entry (a deletion bullet or the restored '
      'ids line); $restoreHint',
    );
  }

  final listedDeletions = _deletionBullet
      .allMatches(record)
      .map((m) => m.group(1)!)
      .toSet();
  for (final id in listedDeletions.difference(deletedIds)) {
    add(
      listedDeletionMissingCode,
      "the record lists deletion '$id' but no deleted/ file carries it — "
      'restore the tombstone file',
    );
  }

  final frozenUnlisted = auditedTombstones
      .difference(supersededReAddOriginals)
      .difference(restoredSectionIds)
      .difference(listedDeletions);
  for (final id in frozenUnlisted) {
    add(
      frozenDeletionUnlistedCode,
      "audited tombstone '$id' is no longer enumerated with a reason in a "
      'deletion section — every frozen deletion stays listed until a '
      'new full corpus audit; $restoreHint',
    );
  }

  for (final id in auditedLive.where(
    (id) => !notesIds.contains(id) && !deletedIds.contains(id),
  )) {
    add(
      auditedLiveMissingCode,
      "'$id' is audited-live but exists neither in notes/ nor deleted/ — "
      'the note was silently removed; restore it (git checkout HEAD -- '
      '${corpusDir.path}/notes/) or record its deletion in the record '
      'with a reason',
    );
  }

  for (final id in auditedLive.intersection(deletedIds)) {
    if (!_mentionedIn(record, id)) {
      add(
        auditedLiveTombstonedUnrecordedCode,
        "'$id' is audited-live but now has a deleted/ tombstone without a "
        "provenance entry — append '- $id — <reason>' to the matching "
        'deletion section in the record (see the gh-2794 supersede '
        'section for the format); deleting a pre-audit note is a '
        'deliberate action that updates the record',
      );
    }
  }

  final collisions = notesIds.intersection(deletedIds);
  for (final id in collisions) {
    add(
      idCollisionCode,
      "id '$id' exists in BOTH notes/ and deleted/ — a live file and a "
      'tombstone collide; deletion wins, so remove the live file',
    );
  }

  final notesDir = Directory('${corpusDir.path}/notes');
  if (notesDir.existsSync()) {
    for (final f in notesDir.listSync(recursive: true)) {
      if (f is! File) continue;
      final note = f.readAsStringSync();
      final name = f.uri.pathSegments.last;
      if (note.trim().isEmpty) {
        add(
          emptyNoteFileCode,
          "note file '$name' in notes/ is empty — a live id must carry "
          'content (restore it or delete it properly via memory delete)',
        );
      } else if (!note.startsWith('---')) {
        add(
          noteMissingFrontmatterCode,
          "note file '$name' in notes/ has no '---' frontmatter header",
        );
      }
    }
  }

  return violations;
}
