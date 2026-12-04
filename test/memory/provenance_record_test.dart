// gh-2607 — provenance record for the restored project-memory corpus.
//
// PR #2619 restored the pre-gh-2185 project memory into the git file layer
// (955 live notes + 6 tombstones). The automated review's IMPORTANT finding:
// the recovery's evidence claims were not auditable from pushed refs — 26 of
// the 955 notes exist in no origin branch (operator-local store/WIP history)
// and the 1 unreadable path was unnamed, so "zero silent losses" could not be
// reconciled from origin alone.
//
// The durable reconciliation lives in `.fah/memory/PROVENANCE.md` (store dir,
// whitelisted by the root .gitignore's gh-2607 block, inert for the mirror's
// convergence sweep — it only walks notes/questions/answers/deleted). This
// test pins the record to the actual corpus so it cannot silently drift:
// counts must match the restored files, the local-only id list must be a
// subset of the corpus, and the tombstone list must match `deleted/`.
import 'dart:io';

import 'package:test/test.dart';

const corpusDir = '.fah/memory';
const provenancePath = '$corpusDir/PROVENANCE.md';

/// `<id>_<fp8>.md` → id (strip the trailing 8-hex fingerprint suffix),
/// mirroring MemoryFileMirror.idFromEntityFileName (legacy bare names keep
/// the whole base).
String _idOf(String baseName) {
  final m = RegExp(r'^(.*)_[0-9a-fA-F]{8}\.md$').firstMatch(baseName);
  return m?.group(1) ?? baseName.replaceAll('.md', '');
}

Set<String> _idsIn(String subDir) {
  final dir = Directory('$corpusDir/$subDir');
  if (!dir.existsSync()) return {};
  return dir
      .listSync()
      .whereType<File>()
      .map((f) => f.uri.pathSegments.last)
      .map(_idOf)
      .toSet();
}

/// The claimed total counts, e.g. `955 live notes` / `6 tombstones`.
int? _count(String content, RegExp pattern) {
  final m = pattern.firstMatch(content);
  return m == null ? null : int.parse(m.group(1)!);
}

void main() {
  final provenance = File(provenancePath);
  final content = provenance.existsSync() ? provenance.readAsStringSync() : '';

  group('provenance record exists', () {
    test('$provenancePath is present', () {
      expect(
        provenance.existsSync(),
        isTrue,
        reason: 'the durable provenance record must exist at HEAD',
      );
    });

    test('record names the restored totals', () {
      expect(_count(content, RegExp(r'(\d+) live notes')), 955);
      expect(_count(content, RegExp(r'(\d+) tombstones?')), 6);
    });

    test('record states the pushed-history vs local-only split', () {
      final pushed = _count(content, RegExp(r'(\d+) ids? traced to pushed'));
      final localOnly = _count(
        content,
        RegExp(r'(\d+) ids? from (the )?local[- ]only'),
      );
      expect(pushed, isNotNull, reason: 'must state the pushed-history count');
      expect(localOnly, isNotNull, reason: 'must state the local-only count');
      expect(pushed! + localOnly!, 955, reason: 'split must sum to the corpus');
    });

    test('record documents the unreadable path accounting', () {
      expect(
        content.contains('unreadable'),
        isTrue,
        reason:
            'the 1 unreadable path must be accounted for — zero silent losses',
      );
      expect(_count(content, RegExp(r'(\d+) unreadable')), 1);
    });
  });

  group('provenance record matches the corpus', () {
    test('local-only id list matches the recorded count and the corpus', () {
      final section = RegExp(
        r'### Local-only notes.*?(?=\n### |\z)',
        dotAll: true,
      ).firstMatch(content);
      expect(section, isNotNull, reason: 'local-only section must exist');
      final ids = RegExp(
        r'n_[0-9]{3,4}(?:_[0-9a-f]{4})?',
      ).allMatches(section!.group(0)!).map((m) => m.group(0)!).toSet();

      final recordedLocal = _count(
        content,
        RegExp(r'(\d+) ids? from (the )?local[- ]only'),
      )!;
      expect(
        ids.length,
        recordedLocal,
        reason: 'every local-only id must be listed, no extras',
      );

      final corpus = _idsIn('notes');
      expect(
        ids.every(corpus.contains),
        isTrue,
        reason: 'every listed local-only id must exist in notes/',
      );
    });

    test('tombstone id list matches deleted/', () {
      final section = RegExp(
        r'### Tombstones.*?(?=\n### |\z)',
        dotAll: true,
      ).firstMatch(content);
      expect(section, isNotNull, reason: 'tombstone section must exist');
      final ids = RegExp(
        r'n_[0-9]{3,4}(?:_[0-9a-f]{4})?',
      ).allMatches(section!.group(0)!).map((m) => m.group(0)!).toSet();

      final deleted = _idsIn('deleted');
      expect(deleted, isNotEmpty);
      expect(ids, deleted, reason: 'tombstone ids must match deleted/ exactly');
    });

    test('corpus size equals the recorded totals', () {
      final notes = _idsIn('notes');
      final deleted = _idsIn('deleted');
      expect(notes.length, 955, reason: '955 unique live ids');
      expect(deleted.length, 6, reason: '6 tombstones');
      expect(notes.intersection(deleted), isEmpty, reason: 'no collisions');
    });
  });
}
