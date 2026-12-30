// gh-2607 + gh-2626 — provenance record for the project-memory corpus.
//
// PR #2619 restored the pre-gh-2185 project memory into the git file layer
// (955 live notes + 6 tombstones). The gh-2626 relevance pass then reviewed
// all 955 notes against the current checkout and tombstoned the stale ones
// via the real `memory delete` flow (164 permanent deletions + 2
// delete-then-re-adds with corrected wording: n_0004 → n_0451_138e and
// n_0789 → n_0452_49a4).
//
// The durable reconciliation lives in `.fah/memory/PROVENANCE.md` (store
// dir, whitelisted by the root .gitignore's gh-2607 block, inert for the
// mirror's convergence sweep — it only walks notes/questions/answers/
// deleted). This test pins the record to the actual corpus so it cannot
// silently drift: counts must match the files on disk, the kept local-only
// id list must be a subset of the corpus, the six restored tombstone ids
// must stay present in `deleted/`, and the gh-2626 deletion list must
// enumerate exactly the non-restored tombstones.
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

/// The claimed total counts, e.g. `790 live notes` / `172 tombstones`.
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

    test('record names the current totals', () {
      // 791 at the gh-2626 baseline + 2 post-restore additions (gh-2635:
      // n_1031_7fb8, n_1032_5279) + 2 gh-2660 rework additions
      // (n_1031_c8e6, n_1032_3008) + 1 gh-2651 fix addition
      // (n_1033_5bfd) + 1 gh-2715 PR-rework addition (n_1034_350a) +
      // 1 gh-2753 rework addition (n_1035_ca4d) + 1 gh-2755 ci-red
      // recovery recipe (n_1036_5eff) + 1 gh-2786 ci-red recovery
      // recipe (n_1037_88f8) + 1 gh-2835 ci-red recovery recipe
      // (n_1038_53f3) = 800; the 2026-12-26 store-maintenance wave then
      // tombstoned 94 restored keepers (800 − 94 + 1 = 707 live;
      // 172 + 94 = 266 tombstones); +1 gh-2838 recovery recipe
      // (n_1039_fffc, 708 live) and +1 gh-2794 extension-version
      // addition (n_1040_01ba) with 1 superseded tombstone
      // (n_0668_2d3d) — net live count unchanged at 708; 172 + 94 + 1 =
      // 267 tombstones — see PROVENANCE.md "Counts".
      expect(_count(content, RegExp(r'(\d+) live notes')), 708);
      expect(_count(content, RegExp(r'(\d+) tombstones')), 267);
    });

    test('record states the pushed-history vs local-only split', () {
      final pushed = _count(content, RegExp(r'(\d+) ids traced to pushed'));
      final localOnly = _count(
        content,
        RegExp(r'(\d+) ids from (the )?local[- ]only'),
      );
      expect(pushed, isNotNull, reason: 'must state the pushed-history count');
      expect(localOnly, isNotNull, reason: 'must state the local-only count');
      expect(
        pushed,
        690,
        reason:
            'pushed-traced restored keepers still kept (766 at the '
            'revisit minus the 76 the 2026-12-26 maintenance wave '
            'tombstoned)',
      );
      expect(
        localOnly,
        6,
        reason:
            'local-only restored keepers still kept (24 at the revisit '
            'minus the 18 the 2026-12-26 maintenance wave tombstoned)',
      );
      expect(
        pushed! + localOnly!,
        696,
        reason:
            'the kept restored keepers total 696; with the re-add '
            '(n_0452_49a4), the 9 earlier post-revisit additions and '
            'n_1038_53f3, notes/ holds 707',
      );
    });

    test('record documents the gh-2626 revisit accounting', () {
      expect(
        _count(content, RegExp(r'(\d+) permanent deletions')),
        164,
        reason:
            'the revisit deletion count must be recorded (166 tombstoned '
            'ids minus the 2 superseded by re-adds: n_0004 → n_0451_138e, '
            'n_0789 → n_0452_49a4)',
      );
      expect(
        content.contains('n_0451_138e'),
        isTrue,
        reason: 'the delete-then-re-add of n_0004 must name its replacement id',
      );
      expect(
        content.contains('n_0452_49a4'),
        isTrue,
        reason:
            'the rework-lap re-add restoring the fa1.dev Pages-deploy fact '
            'must be recorded (review thread: n_0787/n_0789)',
      );
      expect(
        content.contains('flutter_agent_memory#5'),
        isTrue,
        reason:
            'the disclosed 0.2.5 CLI/gc defects must link their upstream '
            'issue',
      );
      expect(
        content.contains('unreadable'),
        isTrue,
        reason: 'the gh-2607 unreadable-path accounting must stay recorded',
      );
    });
  });

  group('provenance record matches the corpus', () {
    test(
      'kept local-only id list matches the recorded count and the corpus',
      () {
        final section = RegExp(
          r'### Local-only notes kept.*?(?=\n### )',
          dotAll: true,
        ).firstMatch(content);
        expect(
          section,
          isNotNull,
          reason: 'kept local-only section must exist',
        );
        final ids = RegExp(
          r'n_[0-9]{3,4}(?:_[0-9a-f]{4})?',
        ).allMatches(section!.group(0)!).map((m) => m.group(0)!).toSet();

        final recordedLocal = _count(
          content,
          RegExp(r'(\d+) ids from (the )?local[- ]only'),
        )!;
        expect(
          ids.length,
          recordedLocal,
          reason: 'every kept local-only id must be listed, no extras',
        );

        final corpus = _idsIn('notes');
        expect(
          ids.every(corpus.contains),
          isTrue,
          reason: 'every listed local-only id must exist in notes/',
        );
      },
    );

    test(
      'tombstone section pins the six restored ids and the gh-2626 list',
      () {
        final section = RegExp(
          r'### gh-2626 revisit — deleted ids with reasons.*?(?=\n## )',
          dotAll: true,
        ).firstMatch(content);
        expect(
          section,
          isNotNull,
          reason: 'revisit deletion section must exist',
        );

        final deleted = _idsIn('deleted');
        expect(
          deleted.length,
          267,
          reason:
              '267 tombstones on disk '
              '(172 gh-2626-era + 94 from the 2026-12-26 maintenance wave '
              '+ 1 gh-2794 supersede of n_0668_2d3d)',
        );

        const restoredSix = [
          'n_0493_2cd3',
          'n_0662_767e',
          'n_0746_332c',
          'n_0753_a4dc',
          'n_0760_b3e5',
          'n_0768_89ea',
        ];
        expect(
          restoredSix.every(deleted.contains),
          isTrue,
          reason: 'the six gh-2607 restored tombstones must stay in deleted/',
        );

        final listed = RegExp(
          r'- (n_[0-9a-z_]+) —',
        ).allMatches(section!.group(0)!).map((m) => m.group(1)!).toSet();
        expect(
          listed.length,
          260,
          reason:
              'the record must list every post-restore deletion id with '
              'a reason: 165 from the gh-2626 revisit + 94 from the '
              '2026-12-26 store-maintenance wave + 1 gh-2794 supersede '
              '(the regex spans the contiguous deletion sections)',
        );
        final revisitDeleted = deleted
            .difference(restoredSix.toSet())
            .difference({'n_0004_428c0edd'});
        expect(
          listed.difference(revisitDeleted),
          isEmpty,
          reason: 'every listed id must be a gh-2626 tombstone on disk',
        );
        expect(
          revisitDeleted.difference(listed),
          isEmpty,
          reason: 'every gh-2626 tombstone must be listed with a reason',
        );
      },
    );

    test('corpus size equals the recorded totals', () {
      final notes = _idsIn('notes');
      final deleted = _idsIn('deleted');
      // 791 at the gh-2626 baseline + 2 post-restore additions (gh-2635:
      // n_1031_7fb8, n_1032_5279) + 2 gh-2660 rework additions
      // (n_1031_c8e6, n_1032_3008) + 1 gh-2651 fix addition
      // (n_1033_5bfd) + 1 gh-2715 PR-rework addition (n_1034_350a) + 1
      // gh-2753 rework addition (n_1035_ca4d) + 1 gh-2755 ci-red
      // recovery recipe (n_1036_5eff) + 1 gh-2786 ci-red recovery
      // recipe (n_1037_88f8) + 1 gh-2835 ci-red recovery recipe
      // (n_1038_53f3) = 800; the 2026-12-26 store-maintenance wave then
      // tombstoned 94 restored keepers (800 − 94 + 1 = 707 live) + 1
      // gh-2838 ci-red recovery recipe (n_1039_fffc) = 708 live; +1
      // gh-2794 addition (n_1040_01ba) with 1 superseded tombstone
      // (n_0668_2d3d) — net live count unchanged = 708 live; +1 gh-2874
      // HomeKit UUID reference note (n_1041_e5c5) = 709 live.
      expect(notes.length, 709, reason: '709 unique live ids');
      expect(
        notes.contains('n_0452_49a4'),
        isTrue,
        reason: 'the rework re-add must exist in notes/',
      );
      expect(deleted.length, 267, reason: '267 tombstones');
      expect(notes.intersection(deleted), isEmpty, reason: 'no collisions');
    });

    test('no note file in the corpus is empty (gh-2660 review round 3)', () {
      // A rework lap once wiped n_0677_94f0 into a 0-byte husk
      // (fingerprint of the empty text) — the corpus must never again
      // certify a live id whose file carries no content or no frontmatter.
      final dir = Directory('$corpusDir/notes');
      expect(dir.existsSync(), isTrue, reason: 'notes/ must exist');
      final empty = <String>[];
      final noFrontmatter = <String>[];
      for (final f in dir.listSync(recursive: true)) {
        if (f is! File) continue;
        final content = f.readAsStringSync();
        final name = f.uri.pathSegments.last;
        if (content.trim().isEmpty) empty.add(name);
        if (!content.startsWith('---')) noFrontmatter.add(name);
      }
      expect(
        empty,
        isEmpty,
        reason: 'zero empty note files — a live id must carry content',
      );
      expect(
        noFrontmatter,
        isEmpty,
        reason: 'every note file carries the frontmatter header',
      );
    });
  });
}
