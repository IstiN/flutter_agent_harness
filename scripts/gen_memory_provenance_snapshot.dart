/// Freezes the project-memory corpus audit into the generated snapshot
/// consumed by `test/memory/provenance_record_test.dart` (gh-2880).
///
/// The snapshot lists the audited id sets — every live id in `notes/`
/// and every tombstone id in `deleted/` (fingerprint suffixes stripped,
/// mirroring `MemoryFileMirror.idFromEntityFileName`) at the moment of a
/// **full corpus audit** (gh-2607 restore + gh-2626 revisit + the
/// 2026-12-26 store-maintenance wave + gh-2794 supersede, most recently
/// the gh-2880 freeze). The audit test pins those sets against disk and
/// against `.fah/memory/PROVENANCE.md` while letting the live corpus
/// evolve: routine `memory_add`/auto-save notes and tombstones of
/// post-audit notes need NO snapshot regeneration and NO record edit.
///
/// Regenerate ONLY as part of a new full corpus audit — together with a
/// matching update of the record's headline totals and the
/// `frozenLiveCount`/`frozenTombstoneCount` tripwires in the test:
///
/// ```sh
/// dart run scripts/gen_memory_provenance_snapshot.dart
/// # optional overrides: <corpusDir> <outFile>
/// dart run scripts/gen_memory_provenance_snapshot.dart \
///     /tmp/audited-corpus test/memory/provenance_corpus_audit.json
/// ```
library;

import 'dart:io';

const defaultCorpusDir = '.fah/memory';
const defaultOutFile = 'test/memory/provenance_corpus_audit.json';

String _idOf(String baseName) {
  final m = RegExp(r'^(.*)_[0-9a-fA-F]{8}\.md$').firstMatch(baseName);
  return m?.group(1) ?? baseName.replaceAll('.md', '');
}

Set<String> _idsIn(String corpusDir, String sub) {
  final dir = Directory('$corpusDir/$sub');
  if (!dir.existsSync()) {
    stderr.writeln('gen_memory_provenance_snapshot: missing $dir');
    exit(1);
  }
  return dir
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .map(_idOf)
      .toSet();
}

/// Formats `ids` as a JSON array with one id per line (stable diffs).
String _idArrayJson(Iterable<String> ids, String indent) {
  final sorted = ids.toList()..sort();
  if (sorted.isEmpty) return '[]';
  final rows = sorted.map((id) => '$indent  "$id"').join(',\n');
  return '[\n$rows\n$indent]';
}

void main(List<String> args) {
  final corpusDir = args.isNotEmpty ? args[0] : defaultCorpusDir;
  final outFile = args.length > 1 ? args[1] : defaultOutFile;

  final live = _idsIn(corpusDir, 'notes');
  final tombstones = _idsIn(corpusDir, 'deleted');
  final collisions = live.intersection(tombstones);
  if (collisions.isNotEmpty) {
    stderr.writeln(
      'gen_memory_provenance_snapshot: refusing to freeze a corpus with '
      'id collisions (live AND tombstoned): ${collisions.join(', ')}',
    );
    exit(1);
  }

  final frozenAt = DateTime.now().toUtc().toIso8601String();
  final buffer = StringBuffer()
    ..writeln('{')
    ..writeln('  "schema": 1,')
    ..writeln('  "frozenAt": "$frozenAt",')
    ..writeln('  "corpusDir": "$corpusDir",')
    ..writeln('  "record": "$corpusDir/PROVENANCE.md",')
    ..writeln(
      '  "note": "Frozen corpus audit — regenerate ONLY as part of a new '
      'full corpus audit (dart run scripts/gen_memory_provenance_snapshot.dart), '
      'together with the record headline totals and the '
      'frozenLiveCount/frozenTombstoneCount tripwires in '
      'test/memory/provenance_record_test.dart.",',
    )
    ..writeln(
      '  "counts": {"live": ${live.length}, '
      '"tombstones": ${tombstones.length}},',
    )
    ..writeln('  "auditedLive": ${_idArrayJson(live, '  ')},')
    ..writeln('  "auditedTombstones": ${_idArrayJson(tombstones, '  ')}')
    ..writeln('}');

  File(outFile)
    ..createSync(recursive: true)
    ..writeAsStringSync('${buffer.toString()}\n');
  stdout.writeln(
    'gen_memory_provenance_snapshot: froze ${live.length} live ids + '
    '${tombstones.length} tombstone ids -> $outFile',
  );
}
