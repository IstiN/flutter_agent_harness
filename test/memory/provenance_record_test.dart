// gh-2880 — provenance record for the project-memory corpus, decoupled
// from the live note count.
//
// The historical corpus provenance (gh-2607 restore + gh-2626 revisit +
// the 2026-12-26 store-maintenance wave + the gh-2794 supersede) is
// frozen into a generated snapshot:
// `test/memory/provenance_corpus_audit.json` (regenerate ONLY as part of
// a new full corpus audit via
// `dart run scripts/gen_memory_provenance_snapshot.dart`). This test
// pins the audited id SETS against disk and the record
// (`.fah/memory/PROVENANCE.md`), while post-audit corpus evolution —
// new notes via the normal `memory_add`/auto-save path, tombstones of
// post-audit notes — needs neither a record edit nor a test edit
// (#2877: the old literal `notes.length == 708` assertion red-flagged
// every such PR).
//
// RED prediction recorded in outputs/rca.md: the first run of this file
// fails with a compile/reference error naming the missing production
// symbols in `provenance_audit_support.dart` (bootstrap rule for a new
// site); once the site exists, every sandbox test below drives the real
// engine against temp-dir corpora.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'provenance_audit_support.dart';

const corpusDir = '.fah/memory';
const recordPath = '$corpusDir/PROVENANCE.md';
const snapshotPath = 'test/memory/provenance_corpus_audit.json';

/// Freeze tripwires: the audited corpus size at the gh-2880 audit. These
/// literals intentionally exist ONLY here (the single test-side copy) and
/// change exclusively in a deliberate, reviewable full-corpus audit —
/// never on a routine `memory_add`, which is the coupling gh-2880 removes.
const frozenLiveCount = 708;
const frozenTombstoneCount = 267;

/// Reads the frozen audit snapshot.
Map<String, dynamic> _loadSnapshot() {
  final file = File(snapshotPath);
  if (!file.existsSync()) {
    fail(
      'the frozen corpus audit snapshot is missing — regenerate it ONLY as '
      'part of a new full corpus audit: '
      'dart run scripts/gen_memory_provenance_snapshot.dart',
    );
  }
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map<String, dynamic>) {
    fail('$snapshotPath must hold a JSON object');
  }
  return decoded;
}

void main() {
  final provenance = File(recordPath);
  final content = provenance.existsSync() ? provenance.readAsStringSync() : '';

  group('audit snapshot integrity', () {
    test('snapshot parses and is self-consistent', () {
      final snapshot = _loadSnapshot();
      final live = (snapshot['auditedLive'] as List).cast<String>().toSet();
      final tombstones = (snapshot['auditedTombstones'] as List)
          .cast<String>()
          .toSet();
      expect(live, isNotEmpty, reason: 'the audited live set cannot be empty');
      expect(
        tombstones,
        isNotEmpty,
        reason: 'the audited tombstone set cannot be empty',
      );
      expect(
        live.intersection(tombstones),
        isEmpty,
        reason: 'an id cannot be both audited-live and audited-tombstoned',
      );
      expect(
        (snapshot['counts'] as Map)['live'],
        live.length,
        reason: 'snapshot counts.live must match the auditedLive list',
      );
      expect(
        (snapshot['counts'] as Map)['tombstones'],
        tombstones.length,
        reason:
            'snapshot counts.tombstones must match the auditedTombstones list',
      );
    });

    test('snapshot freezes the gh-2880 audited corpus size', () {
      final snapshot = _loadSnapshot();
      expect(
        (snapshot['auditedLive'] as List).length,
        frozenLiveCount,
        reason:
            'a different count means the snapshot was regenerated — that is '
            'only valid as part of a new full corpus audit (regenerate via '
            'dart run scripts/gen_memory_provenance_snapshot.dart and update '
            'frozenLiveCount/frozenTombstoneCount plus the record headline '
            'in the SAME review)',
      );
      expect(
        (snapshot['auditedTombstones'] as List).length,
        frozenTombstoneCount,
      );
    });
  });

  group('provenance record exists', () {
    test('$recordPath is present', () {
      expect(
        provenance.existsSync(),
        isTrue,
        reason: 'the durable provenance record must exist at HEAD',
      );
    });
  });

  group('provenance record matches the audited corpus', () {
    test('record + disk satisfy the frozen audit (no violations)', () {
      final snapshot = _loadSnapshot();
      final violations = provenanceAuditViolations(
        corpusDir: Directory(corpusDir),
        record: content,
        auditedLive: (snapshot['auditedLive'] as List).cast<String>().toSet(),
        auditedTombstones: (snapshot['auditedTombstones'] as List)
            .cast<String>()
            .toSet(),
      );
      expect(
        violations,
        isEmpty,
        reason:
            'every violation is a real audit drift; '
            'messages name the exact id and the fixing action:\n'
            '${violations.map((v) => v.toString()).join('\n')}',
      );
    });

    test('no note file in the corpus is empty (gh-2660 review round 3)', () {
      // A rework lap once wiped n_0677_94f0 into a 0-byte husk
      // (fingerprint of the empty text) — the corpus must never again
      // certify a live id whose file carries no content or no frontmatter.
      final violations = provenanceAuditViolations(
        corpusDir: Directory(corpusDir),
        record: content,
        auditedLive: {for (var i = 0; i < frozenLiveCount; i++) 'x$i'},
        auditedTombstones: {},
      );
      expect(
        violations.where((v) => v.code == emptyNoteFileCode),
        isEmpty,
        reason: 'zero empty note files — a live id must carry content',
      );
      expect(
        violations.where((v) => v.code == noteMissingFrontmatterCode),
        isEmpty,
        reason: 'every note file carries the frontmatter header',
      );
    });
  });

  group('audit engine behavior (sandbox corpora, gh-2880 AC1-AC3)', () {
    late Directory sandbox;

    setUp(() async {
      sandbox = await Directory.systemTemp.createTemp('fa_prov_audit_');
    });

    tearDown(() async {
      if (await sandbox.exists()) await sandbox.delete(recursive: true);
    });

    /// Builds a minimal audited corpus: two audited-live notes
    /// (n_090_aaa1, n_091_bbb2), one audited tombstone (n_092_ccc3),
    /// one post-audit tombstone (n_099_zzz9), and a record carrying the
    /// required historical markers at the sandbox's own totals.
    ({Directory corpus, Set<String> live, Set<String> tombstones})
    buildSandbox() {
      final corpus = Directory('${sandbox.path}/memory')
        ..createSync(recursive: true);
      void note(String name, String body) =>
          File('${corpus.path}/notes/$name').writeAsStringSync(body);
      void tomb(String name) => File(
        '${corpus.path}/deleted/$name',
      ).writeAsStringSync('---\ntombstone\n---\n');
      Directory('${corpus.path}/notes').createSync(recursive: true);
      Directory('${corpus.path}/deleted').createSync(recursive: true);
      note('n_090_aaa1_deadbeef.md', '---\ntitle: one\n---\nbody one\n');
      note('n_091_bbb2_feedface.md', '---\ntitle: two\n---\nbody two\n');
      tomb('n_092_ccc3_c0ffe000.md');
      tomb('n_099_zzz9_baadf00d.md');
      const live = {'n_090_aaa1', 'n_091_bbb2'};
      const tombstones = {'n_092_ccc3', 'n_099_zzz9'};
      File('${corpus.path}/PROVENANCE.md').writeAsStringSync('''
The corpus holds 2 live notes and 2 tombstones (gh-2880 sandbox freeze).

164 permanent deletions; re-adds n_0451_138e and n_0452_49a4 recorded;
upstream defects filed as flutter_agent_memory#5; unreadable-path
accounting stays recorded. Split of kept keepers: 1 id traced to pushed
refs and 1 id from local-only operator history.

### Local-only notes kept (1)

n_090_aaa1

### Tombstones (6 restored ids)

n_092_ccc3.

### gh-2626 revisit — deleted ids with reasons (1)

- n_099_zzz9 — sandbox placeholder deletion reason

### Store-maintenance deletions (0)

none

### gh-2794 supersede (0)

none
''');
      return (corpus: corpus, live: live, tombstones: tombstones);
    }

    test('a corpus matching its audit has no violations', () {
      final s = buildSandbox();
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(violations, isEmpty, reason: _dump(violations));
    });

    test('AC1: adding a legitimate new note keeps the audit green '
        'without any record edit', () {
      final s = buildSandbox();
      // The normal memory_add / offline auto-save write path: a new
      // content-addressed note file lands in notes/ — nothing else.
      File(
        '${s.corpus.path}/notes/n_105_new1_ce1eddac.md',
      ).writeAsStringSync('---\ntitle: fresh\n---\nnew note body\n');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(violations, isEmpty, reason: _dump(violations));
    });

    test('AC2: removing an audited tombstone file fails', () {
      final s = buildSandbox();
      File('${s.corpus.path}/deleted/n_092_ccc3_c0ffe000.md').deleteSync();
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(auditedTombstoneMissingCode));
    });

    test(
      'AC2: tombstoning an audited-live note without a record entry fails',
      () {
        final s = buildSandbox();
        // memory delete of a pre-audit note: the tombstone file appears,
        // the live file disappears — but the record was not updated.
        File('${s.corpus.path}/notes/n_091_bbb2_feedface.md').deleteSync();
        File(
          '${s.corpus.path}/deleted/n_091_bbb2_deadbeef.md',
        ).writeAsStringSync('---\ntombstone\n---\n');
        final violations = provenanceAuditViolations(
          corpusDir: s.corpus,
          record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
          auditedLive: s.live,
          auditedTombstones: s.tombstones,
        );
        expect(
          _codes(violations),
          contains(auditedLiveTombstonedUnrecordedCode),
        );
        expect(_codes(violations), isNot(contains(idCollisionCode)));
      },
    );

    test('AC2: the same tombstone WITH a record reason entry stays green', () {
      final s = buildSandbox();
      File('${s.corpus.path}/notes/n_091_bbb2_feedface.md').deleteSync();
      File(
        '${s.corpus.path}/deleted/n_091_bbb2_deadbeef.md',
      ).writeAsStringSync('---\ntombstone\n---\n');
      final record = File('${s.corpus.path}/PROVENANCE.md')
          .readAsStringSync()
          .replaceFirst(
            '### gh-2626 revisit — deleted ids with reasons (1)',
            '### gh-2626 revisit — deleted ids with reasons (2)',
          )
          .replaceFirst(
            '- n_099_zzz9 — sandbox placeholder deletion reason',
            '- n_099_zzz9 — sandbox placeholder deletion reason\n'
                '- n_091_bbb2 — deliberate post-audit delete, reason recorded',
          );
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: record,
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(violations, isEmpty, reason: _dump(violations));
    });

    test('AC2: silently removing an audited-live note fails', () {
      final s = buildSandbox();
      File('${s.corpus.path}/notes/n_090_aaa1_deadbeef.md').deleteSync();
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(auditedLiveMissingCode));
    });

    test('AC2: an id present in both notes/ and deleted/ fails', () {
      final s = buildSandbox();
      // Tombstone file for an id that still has a live file: collision.
      File(
        '${s.corpus.path}/deleted/n_090_aaa1_deadbeef.md',
      ).writeAsStringSync('---\ntombstone\n---\n');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(idCollisionCode));
    });

    test('AC2: an empty note file fails', () {
      final s = buildSandbox();
      File(
        '${s.corpus.path}/notes/n_105_husk_aaaaaaaa.md',
      ).writeAsStringSync('');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(emptyNoteFileCode));
    });

    test('AC2: a note file without frontmatter fails', () {
      final s = buildSandbox();
      File(
        '${s.corpus.path}/notes/n_105_raw_bbbbbbbb.md',
      ).writeAsStringSync('no frontmatter here\n');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: File('${s.corpus.path}/PROVENANCE.md').readAsStringSync(),
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(noteMissingFrontmatterCode));
    });

    test('AC3: a missing provenance record fails', () {
      final s = buildSandbox();
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: '',
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(recordMissingCode));
    });

    test('AC3: corrupting the record totals vs the audit fails', () {
      final s = buildSandbox();
      final corrupted = File(
        '${s.corpus.path}/PROVENANCE.md',
      ).readAsStringSync().replaceFirst('2 live notes', '3 live notes');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: corrupted,
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(recordTotalLiveMismatchCode));
    });

    test('AC3: removing a required historical section fails', () {
      final s = buildSandbox();
      final corrupted = File('${s.corpus.path}/PROVENANCE.md')
          .readAsStringSync()
          .replaceAll('### Store-maintenance deletions', '### retitled');
      final violations = provenanceAuditViolations(
        corpusDir: s.corpus,
        record: corrupted,
        auditedLive: s.live,
        auditedTombstones: s.tombstones,
      );
      expect(_codes(violations), contains(markerMissingCode));
    });
  });
}

String _codes(List<ProvenanceViolation> violations) =>
    violations.map((v) => v.code).toSet().toString();

String _dump(List<ProvenanceViolation> violations) => violations.isEmpty
    ? 'no violations'
    : violations.map((v) => v.toString()).join('\n');
