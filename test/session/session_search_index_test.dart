// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Issue #2508 — the per-segment sidecar record index behind
/// `session_search`: the indexed walk must produce outcomes identical to
/// the full decode scan (same hits, previews, ordering, continuation
/// tokens, map), the index must build/tail-extend incrementally (a warm
/// search reads only the new tail), and invalidation must be exact on
/// truncate/rewrite (size+mtime keyed, rotation reseed included).
library;

import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

const _needle = 'the WASM ceiling decision';

AssistantMessage _assistant(String text) {
  return AssistantMessage(
    content: [TextContent(text: text)],
    api: 'anthropic-messages',
    provider: 'p',
    model: 'm1',
    usage: Usage.zero,
    stopReason: StopReason.stop,
    timestamp: DateTime.utc(2026),
  );
}

/// Seeds a small archive through the real session API: plain records, a
/// needle record, a checkpoint over the seeds, a hidden range, a fork.
Future<List<String>> _seed(Session session) async {
  final ids = <String>[];
  Future<String> user(String text) async {
    final id = await session.appendMessage(UserMessage.text(text));
    ids.add(id);
    return id;
  }

  ids.add(await session.appendMessage(UserMessage.text('seed one')));
  ids.add(await session.appendMessage(_assistant('seed two')));
  ids.add(await user('plain filler with the $_needle recorded here'));
  ids.add(
    await session.appendCompactCheckpoint(
      firstRecordId: ids[0],
      lastRecordId: ids[1],
      text: 'checkpoint covers the seeds',
      coversRecordIds: [ids[0], ids[1]],
      flattenedRecordIds: const [],
    ),
  );
  ids.add(await user('after checkpoint'));
  ids.add(await session.appendHiddenRange(recordIds: [ids[0]]));
  ids.add(await user('fork-only note abandoned later'));
  ids.add(await session.appendMessage(_assistant('fork reply')));
  return ids;
}

/// Counts segment vs index bytes the wrapped fs reads — the observable
/// behind the incremental-build assertions (issue #2508 AC: a warm
/// search touches only the new tail).
final class _CountingFs implements FileSystem, RangedReadFileSystem {
  _CountingFs(this._inner);

  final FileSystem _inner;

  var segmentBytesRead = 0;
  var idxBytesRead = 0;

  bool _isIdx(String path) => path.endsWith('.idx') || path.endsWith('.tmp');

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) async {
    final ranged = _inner as RangedReadFileSystem;
    final read = await ranged.readRange(path, start, end);
    if (read.isOk) {
      if (_isIdx(path)) {
        idxBytesRead += end - start;
      } else {
        segmentBytesRead += end - start;
      }
    }
    return read;
  }

  @override
  String get cwd => _inner.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _inner.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _inner.joinPath(parts);

  @override
  Future<Result<String, FileError>> readTextFile(String path) async {
    final read = await _inner.readTextFile(path);
    if (read.isOk && _isIdx(path)) {
      idxBytesRead += read.valueOrNull?.length ?? 0;
    }
    return read;
  }

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _inner.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _inner.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(String path, Uint8List b) =>
      _inner.writeBinaryFile(path, b);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _inner.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _inner.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _inner.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _inner.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _inner.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _inner.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _inner.remove(path, recursive: recursive, force: force);
}

/// Fails every ranged read that does not start at byte 0 (a flaky
/// backend shape): full-file block reads succeed, byte-offset
/// verification reads fail — the fail-open probe of review round 1.
final class _ZeroStartOnlyRangeFs implements FileSystem, RangedReadFileSystem {
  _ZeroStartOnlyRangeFs(this._inner);

  final FileSystem _inner;

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) async {
    if (start > 0) {
      return Err(
        FileError(
          FileErrorCode.unknown,
          'injected verification read failure',
          path: path,
        ),
      );
    }
    return (_inner as RangedReadFileSystem).readRange(path, start, end);
  }

  @override
  String get cwd => _inner.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _inner.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _inner.joinPath(parts);

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _inner.readTextFile(path);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _inner.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _inner.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(String path, Uint8List b) =>
      _inner.writeBinaryFile(path, b);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _inner.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _inner.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _inner.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _inner.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _inner.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _inner.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _inner.remove(path, recursive: recursive, force: force);
}

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;
  late Session session;
  late String sessionPath;
  late List<String> seededIds;

  setUp(() async {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
    session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    seededIds = await _seed(session);
    sessionPath = (await session.getMetadata()).path;
  });

  group('sidecar lifecycle', () {
    test('a search builds the index next to the primary', () async {
      expect((await fs.exists('$sessionPath.idx')).valueOrNull, isFalse);
      await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      );
      expect((await fs.exists('$sessionPath.idx')).valueOrNull, isTrue);
    });

    test('a warm search re-reads zero segment bytes', () async {
      final counting = _CountingFs(fs);
      final query = SessionSearchQuery.fromArgs({'query': 'seed'});
      await searchSessionFile(counting, sessionPath, query);
      expect(counting.segmentBytesRead, greaterThan(0)); // the build pass.
      counting.segmentBytesRead = 0;
      final warm = await searchSessionFile(counting, sessionPath, query);
      expect(counting.segmentBytesRead, 0);
      expect(counting.idxBytesRead, greaterThan(0)); // index served it.
      expect(warm.hits, isNotEmpty);
    });

    test('a tail append reads only the new tail, not the file', () async {
      final counting = _CountingFs(fs);
      final query = SessionSearchQuery.fromArgs({'query': _needle});
      final before = await searchSessionFile(counting, sessionPath, query);
      expect(before.hits, hasLength(1)); // cold build; the seeded needle.
      final sizeBefore = (await fs.fileInfo(sessionPath)).valueOrNull!.size;
      await session.appendMessage(
        UserMessage.text('appended tail carries the $_needle too'),
      );
      counting.segmentBytesRead = 0;
      final outcome = await searchSessionFile(counting, sessionPath, query);
      // Only the appended bytes may be scanned, never the whole segment.
      final tailBytes = counting.segmentBytesRead;
      expect(tailBytes, greaterThan(0));
      expect(tailBytes, lessThan(sizeBefore));
      expect(outcome.hits, hasLength(2));
      expect(outcome.hits.last.preview, contains(_needle));
    });

    test('truncate/rewrite rebuilds and serves the NEW content', () async {
      await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      ); // cold build.
      // Rewrite the segment in place with different, fewer records.
      final rewritten =
          '{"type":"message","id":"new1","parentId":null,'
          '"timestamp":"2026-01-01T00:00:00.000Z",'
          '"message":{"role":"user","content":"rewritten seed content"}}\n'
          '{"type":"message","id":"new2","parentId":"new1",'
          '"timestamp":"2026-01-01T00:00:01.000Z",'
          '"message":{"role":"assistant","content":'
          '[{"type":"text","text":"unrelated"}]}}\n';
      await fs.writeFile(sessionPath, rewritten);
      final outcome = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      );
      expect(outcome.hits, hasLength(1));
      expect(outcome.hits.single.id, 'new1');
      expect(outcome.recordsTotal, 2);
    });
  });

  group('hit-semantics equivalence (indexed walk == full decode scan)', () {
    Future<void> expectIdentical(SessionSearchQuery query) async {
      final fromIndex = await searchSessionFile(fs, sessionPath, query);
      final fromMemory = searchRecords(await session.getEntries(), query);
      expect(
        fromIndex.hits.map((h) => h.toJson()).toList(),
        fromMemory.hits.map((h) => h.toJson()).toList(),
        reason: 'hits identical (${query.mode}/${query.scope})',
      );
      expect(fromIndex.recordsTotal, fromMemory.recordsTotal);
      expect(fromIndex.recordsExamined, fromMemory.recordsExamined);
      expect(fromIndex.truncated, fromMemory.truncated);
      expect(fromIndex.nextContinuation, fromMemory.nextContinuation);
      expect(fromIndex.truncationReason, fromMemory.truncationReason);
      expect(fromIndex.map?.recordCount, fromMemory.map?.recordCount);
      expect(fromIndex.map?.kindCounts, fromMemory.map?.kindCounts);
      expect(fromIndex.map?.hiddenRangeCount, fromMemory.map?.hiddenRangeCount);
      expect(
        fromIndex.map?.hiddenRecordIdCount,
        fromMemory.map?.hiddenRecordIdCount,
      );
      expect(
        fromIndex.map?.checkpoints.length,
        fromMemory.map?.checkpoints.length,
      );
      expect(
        fromIndex.map?.maxCheckpointDepth,
        fromMemory.map?.maxCheckpointDepth,
      );
      expect(
        fromIndex.map?.branchRecordCount,
        fromMemory.map?.branchRecordCount,
      );
      expect(fromIndex.map?.leafId, fromMemory.map?.leafId);
    }

    test('default branch search', () async {
      await expectIdentical(SessionSearchQuery.fromArgs({'query': 'seed'}));
      await expectIdentical(SessionSearchQuery.fromArgs({'query': _needle}));
    });

    test('tree scope', () async {
      await expectIdentical(
        SessionSearchQuery.fromArgs({'query': 'seed', 'scope': 'tree'}),
      );
    });

    test('map mode', () async {
      await expectIdentical(SessionSearchQuery.fromArgs(const {'mode': 'map'}));
    });

    test('capped scan + continuation pages', () async {
      await expectIdentical(
        SessionSearchQuery.fromArgs({'query': 'seed', 'maxHits': 2}),
      );
      final first = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed', 'maxHits': 2}),
      );
      await expectIdentical(
        SessionSearchQuery.fromArgs({
          'query': 'seed',
          'maxHits': 2,
          'continuation': first.nextContinuation!,
        }),
      );
    });

    test('regex mode', () async {
      await expectIdentical(
        SessionSearchQuery.fromArgs({'query': 's[ei]ed', 'regex': true}),
      );
    });

    test('kind and time filters', () async {
      await expectIdentical(
        SessionSearchQuery.fromArgs({
          'query': 'seed',
          'kinds': ['message'],
        }),
      );
      await expectIdentical(
        SessionSearchQuery.fromArgs({
          'query': 'seed',
          'after': '2026-01-01T00:00:00Z',
        }),
      );
    });

    test('tiny scan blocks (UTF-8 seam) on build and warm paths', () async {
      await session.appendMessage(UserMessage.text('grün 日本語 🚀 seed needle'));
      final query = SessionSearchQuery.fromArgs({'query': '🚀'});
      final outcome = await searchSessionFile(
        fs,
        sessionPath,
        query,
        blockBytes: 7,
      );
      expect(outcome.hits, hasLength(1));
      final warm = await searchSessionFile(
        fs,
        sessionPath,
        query,
        blockBytes: 7,
      );
      expect(warm.hits.single.toJson(), outcome.hits.single.toJson());
    });
  });

  group('the verification path (matches and previews past the prefix)', () {
    test('a needle past the stored prefix is verified and found', () async {
      final longText =
          'x' * 600 + _needle + 'y' * 600; // needle sits past char 256.
      await session.appendMessage(UserMessage.text(longText));
      final query = SessionSearchQuery.fromArgs({'query': _needle});
      final fromIndex = await searchSessionFile(fs, sessionPath, query);
      final fromMemory = searchRecords(await session.getEntries(), query);
      // The hit is identical to the raw scan — preview = the record's
      // first line (the needle sits past the clip, inside the text).
      expect(fromIndex.hits.last.toJson(), fromMemory.hits.last.toJson());
    });

    test('an ambiguous preview is resolved against the record bytes', () async {
      // The needle matches inside the prefix, but the flattened/trimmed
      // prefix renders a preview shorter than the clip — the indexed
      // walk must verify to render the same preview as the raw scan.
      final padded = '${' ' * 250}$_needle and the rest continues here';
      await session.appendMessage(UserMessage.text(padded));
      final query = SessionSearchQuery.fromArgs({'query': _needle});
      final fromIndex = await searchSessionFile(fs, sessionPath, query);
      final fromMemory = searchRecords(await session.getEntries(), query);
      expect(fromIndex.hits.last.preview, fromMemory.hits.last.preview);
      expect(fromIndex.hits.last.preview, contains(_needle));
    });

    test('a long non-matching record stays invisible', () async {
      final longText = 'z' * 2000; // no needle; longer than the prefix.
      await session.appendMessage(UserMessage.text(longText));
      final query = SessionSearchQuery.fromArgs({'query': _needle});
      final fromIndex = await searchSessionFile(fs, sessionPath, query);
      final fromMemory = searchRecords(await session.getEntries(), query);
      expect(
        fromIndex.hits.map((h) => h.toJson()).toList(),
        fromMemory.hits.map((h) => h.toJson()).toList(),
      );
    });
  });

  group('invalidation and fail-open', () {
    test('foreign index content rebuilds, never corrupts results', () async {
      await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      );
      await fs.writeFile('$sessionPath.idx', 'not json at all');
      final outcome = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': _needle}),
      );
      expect(outcome.hits, isNotEmpty);
    });

    test('a same-size mtime drift forces the rebuild path', () async {
      final counting = _CountingFs(fs);
      final query = SessionSearchQuery.fromArgs({'query': 'seed'});
      await searchSessionFile(counting, sessionPath, query); // cold build.
      counting.segmentBytesRead = 0;
      fs.setMtime(sessionPath, 1); // size equal, mtime stale.
      final outcome = await searchSessionFile(counting, sessionPath, query);
      expect(counting.segmentBytesRead, greaterThan(0)); // rebuilt.
      expect(outcome.hits, isNotEmpty);
    });

    test('a torn fragment stays unindexed and settles once completed', () async {
      final query = SessionSearchQuery.fromArgs({'query': 'seed'});
      await searchSessionFile(fs, sessionPath, query); // cold build.
      // Append an incomplete line (no newline): the index must not claim
      // it; the search still answers via the raw fallback.
      await fs.appendFile(sessionPath, '{"type":"message","id":"tor');
      final before = await searchSessionFile(fs, sessionPath, query);
      expect(before.hits, isNotEmpty);
      // Complete the torn line and close it, chained onto the active
      // branch (a hand-append with parentId null would be a separate
      // root — off the default search scope, by design). The tail
      // extension re-derives the healed record.
      await fs.appendFile(
        sessionPath,
        'n","parentId":"${seededIds.last}","timestamp":"2026-02-02T00:00:00.000Z",'
        '"message":{"role":"user","content":"healed tail with $_needle"}}\n',
      );
      final healedNeedle = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': _needle}),
      );
      expect(healedNeedle.hits.map((h) => h.id), contains('torn'));
    });

    test('non-ranged file systems never write an index', () async {
      final outcome = await searchSessionFile(
        _NonRangedFs(fs),
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      );
      expect(outcome.hits, isNotEmpty);
      expect((await fs.exists('$sessionPath.idx')).valueOrNull, isFalse);
    });

    test('per-segment indexes cover the rotated chain', () async {
      final query = SessionSearchQuery.fromArgs({'query': 'seed'});
      await searchSessionFile(fs, sessionPath, query); // build the primary.
      // Rotate by hand the way the storage does: the current primary
      // becomes a .part-0001 sibling; a fresh (small) primary takes its
      // place holding one new record.
      final partPath = sessionPartPath(sessionPath, 1);
      await (fs as RenamableFileSystem).renamePath(sessionPath, partPath);
      const newRecord =
          '{"type":"message","id":"fresh1","parentId":null,'
          '"timestamp":"2026-03-03T00:00:00.000Z",'
          '"message":{"role":"user","content":"fresh seed after rotation"}}';
      await fs.writeFile(sessionPath, '$newRecord\n');
      final outcome = await searchSessionFile(fs, sessionPath, query);
      // Both segments searched: the rotated part still contributes its
      // hits, the new primary adds its own.
      expect(outcome.hits.map((h) => h.id), contains('fresh1'));
      expect(outcome.recordsTotal, greaterThan(1));
      // The reseeded primary's stale primary-index was rebuilt: the
      // fresh record is found, and both sidecars now exist.
      expect((await fs.exists('$partPath.idx')).valueOrNull, isTrue);
      expect((await fs.exists('$sessionPath.idx')).valueOrNull, isTrue);
    });

    test('a budget-stopped build persists its prefix and resumes', () async {
      // Spend the budget before the scan: the build stops immediately,
      // the call falls back to the raw scan, and the persisted prefix
      // (possibly empty) is resumed — not discarded — on the next call.
      final outcome = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
        timeBudget: Duration.zero,
      );
      expect(outcome.truncated, isTrue);
      expect(outcome.truncationReason, 'time budget');
      expect(outcome.nextContinuation, isNotNull);
      // The resumed call finishes the job with full results.
      final resumed = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'seed'}),
      );
      expect(resumed.truncated, isFalse);
      expect(resumed.hits, isNotEmpty);
    });
  });

  group('regression: preview boundary at the clip cap (review round 2)', () {
    test(
      'flattened prefix at exactly the cap verifies like the raw scan',
      () async {
        // A prefix that flattens (trim) to EXACTLY 160 chars with more text
        // behind it: the raw scan renders `159 chars + '…'`; the old `>=`
        // boundary trusted the index prefix here and served 160 un-clipped
        // chars. Every boundary length (159 / 160 / 161) must produce
        // identical previews on the indexed path and the raw scan.
        for (final leadingRun in const [159, 160, 161]) {
          final text = '${'A' * leadingRun}${' ' * 96}${'B' * 100}';
          await session.appendMessage(UserMessage.text(text));
          final query = SessionSearchQuery.fromArgs({'query': 'A'});
          final indexed = await searchSessionFile(fs, sessionPath, query);
          final raw = await searchSessionFile(
            _NonRangedFs(fs),
            sessionPath,
            query,
          );
          // The hit for THIS boundary record (the last appended one).
          final boundaryId = (await session.getEntries()).last.id;
          expect(
            indexed.hits.where((h) => h.id == boundaryId).length,
            1,
            reason: 'hit present on the indexed path at run $leadingRun',
          );
          final rawHit = raw.hits.firstWhere((h) => h.id == boundaryId);
          final indexedHit = indexed.hits.firstWhere((h) => h.id == boundaryId);
          expect(
            indexedHit.preview.length,
            rawHit.preview.length,
            reason:
                'preview length identical at leading run $leadingRun '
                '(the old >= boundary served 160 un-clipped chars at 160)',
          );
          expect(
            indexedHit.preview,
            rawHit.preview,
            reason: 'preview identical at leading run $leadingRun',
          );
          // The clipped shape when the full text exceeds the cap.
          if (rawHit.preview.endsWith('…')) {
            expect(rawHit.preview.length, sessionSearchPreviewChars);
          }
        }
      },
    );
  });

  group('regression: complete-but-unterminated tail line (review round 1)', () {
    test(
      'no duplicate tail entry; warm searches read zero segment bytes',
      () async {
        // A segment ending with COMPLETE JSON and no trailing newline (a
        // crash between the content flush and the newline flush): the raw
        // scan still finds that record, so the walk must serve it — once,
        // from the header — never re-appended per warm search.
        const tailRecord =
            '{"type":"message","id":"tailrec","parentId":null,'
            '"timestamp":"2026-04-04T00:00:00.000Z",'
            '"message":{"role":"user","content":"unterminated tail with '
            '$_needle"}}';
        await fs.writeFile(
          sessionPath,
          '{"type":"message","id":"kept1","parentId":null,'
          '"timestamp":"2026-01-01T00:00:00.000Z",'
          '"message":{"role":"user","content":"seed one"}}\n',
        );
        await fs.appendFile(sessionPath, tailRecord); // no trailing newline.

        final query = SessionSearchQuery.fromArgs({'query': _needle});
        final counting = _CountingFs(fs);
        final cold = await searchSessionFile(counting, sessionPath, query);
        // Identical to the raw scan (which drains the final partial line).
        final raw = await searchSessionFile(
          _NonRangedFs(fs),
          sessionPath,
          query,
        );
        expect(
          cold.hits.map((h) => h.toJson()).toList(),
          raw.hits.map((h) => h.toJson()).toList(),
        );
        expect(cold.recordsTotal, raw.recordsTotal);

        final idxAfterCold = await fs.readTextFile('$sessionPath.idx');
        final idxLen = idxAfterCold.valueOrNull!.length;
        expect(
          'tailrec'.allMatches(idxAfterCold.valueOrNull!).length,
          1,
          reason: 'the tail record is indexed exactly once',
        );

        // Two identical warm searches: zero segment bytes, no idx growth,
        // no duplicated entries.
        counting.segmentBytesRead = 0;
        for (var i = 0; i < 2; i++) {
          final warm = await searchSessionFile(counting, sessionPath, query);
          expect(
            warm.hits.map((h) => h.toJson()).toList(),
            raw.hits.map((h) => h.toJson()).toList(),
          );
          expect(counting.segmentBytesRead, 0);
          final idx = await fs.readTextFile('$sessionPath.idx');
          expect(
            idx.valueOrNull!.length,
            idxLen,
            reason: 'idx stable across warm searches',
          );
          expect(
            'tailrec'.allMatches(idx.valueOrNull!).length,
            1,
            reason: 'no duplicate tail entry per warm search',
          );
        }
      },
    );

    test(
      'a later append re-derives the tail region, never duplicates',
      () async {
        const tailRecord =
            '{"type":"message","id":"tailrec","parentId":null,'
            '"timestamp":"2026-04-04T00:00:00.000Z",'
            '"message":{"role":"user","content":"unterminated tail with '
            '$_needle"}}';
        await fs.writeFile(
          sessionPath,
          '{"type":"message","id":"kept1","parentId":null,'
          '"timestamp":"2026-01-01T00:00:00.000Z",'
          '"message":{"role":"user","content":"seed one"}}\n',
        );
        await fs.appendFile(sessionPath, tailRecord);
        final query = SessionSearchQuery.fromArgs({'query': _needle});
        await searchSessionFile(fs, sessionPath, query); // cold build.

        // Blind append (the storage's own appendEntry never truncates a
        // torn tail): the unterminated bytes MERGE with the new record
        // into one invalid line — invisible to the raw scan, so the walk
        // must drop the stale tail entry, not keep serving it.
        await fs.appendFile(
          sessionPath,
          '{"type":"message","id":"merged","parentId":"tailrec",'
          '"timestamp":"2026-05-05T00:00:00.000Z",'
          '"message":{"role":"user","content":"merged"}}\n',
        );
        final afterMerge = await searchSessionFile(fs, sessionPath, query);
        final rawMerge = await searchSessionFile(
          _NonRangedFs(fs),
          sessionPath,
          query,
        );
        expect(
          afterMerge.hits.map((h) => h.toJson()).toList(),
          rawMerge.hits.map((h) => h.toJson()).toList(),
          reason: 'the merged line is invisible to both paths alike',
        );
        expect(afterMerge.hits.map((h) => h.id), isNot(contains('tailrec')));

        // Fresh fixture: a newline completion on an INTACT unterminated
        // tail terminates the record — it stays findable, exactly once,
        // and the idx shrinks the unsettled region to zero.
        await fs.writeFile(
          sessionPath,
          '{"type":"message","id":"kept1","parentId":null,'
          '"timestamp":"2026-01-01T00:00:00.000Z",'
          '"message":{"role":"user","content":"seed one"}}\n',
        );
        await fs.appendFile(sessionPath, tailRecord);
        await searchSessionFile(fs, sessionPath, query); // cold build.
        await fs.appendFile(sessionPath, '\n');
        final afterComplete = await searchSessionFile(fs, sessionPath, query);
        expect(
          afterComplete.hits
              .map((h) => h.id)
              .where((id) => id.startsWith('tail')),
          ['tailrec'],
        );
        final idx = await fs.readTextFile('$sessionPath.idx');
        expect(
          'tailrec'.allMatches(idx.valueOrNull!).length,
          1,
          reason: 'the completed record is indexed exactly once',
        );
      },
    );
  });

  group(
    'regression: verification read failure fails open (review round 1)',
    () {
      test('a failed byte-offset read falls back to the raw scan, not the '
          'index view', () async {
        // A record whose needle sits past the stored prefix forces the
        // verification read; the wrapper fails every ranged read that does
        // not start at 0 (the cold build's single full-file block still
        // succeeds), so the walk MUST abort to the raw scan instead of
        // silently dropping the hit.
        final longText = 'x' * 600 + _needle + 'y' * 600;
        await session.appendMessage(UserMessage.text(longText));
        final counting = _CountingFs(fs);
        final failing = _ZeroStartOnlyRangeFs(counting);
        final query = SessionSearchQuery.fromArgs({'query': _needle});

        final outcome = await searchSessionFile(failing, sessionPath, query);
        final raw = await searchSessionFile(
          _NonRangedFs(fs),
          sessionPath,
          query,
        );
        expect(
          outcome.hits.map((h) => h.toJson()).toList(),
          raw.hits.map((h) => h.toJson()).toList(),
          reason: 'fail-open: the raw scan answers, the needle is found',
        );
        // The fallback really re-read the segment (full decode scan ran).
        expect(counting.segmentBytesRead, greaterThan(0));
        // A repeated search degrades the same honest way.
        final again = await searchSessionFile(failing, sessionPath, query);
        expect(
          again.hits.map((h) => h.toJson()).toList(),
          raw.hits.map((h) => h.toJson()).toList(),
        );
      });
    },
  );

  group('degraded timestamps reproduce through the index', () {
    test('a strict-parse failure hits with the epoch placeholder', () async {
      const bad =
          '{"type":"message","id":"degraded1","parentId":null,'
          '"timestamp":"2026-11-13T14:35:18.fZ",'
          '"message":{"role":"user","content":"quarantined seed note"}}';
      await fs.appendFile(sessionPath, '$bad\n');
      final outcome = await searchSessionFile(
        fs,
        sessionPath,
        SessionSearchQuery.fromArgs({'query': 'quarantined'}),
      );
      expect(outcome.hits, hasLength(1));
      // The degraded record carries the deterministic epoch placeholder.
      expect(
        outcome.hits.single.timestamp.isBefore(DateTime.utc(1971)),
        isTrue,
      );
    });
  });
}

/// A [FileSystem] wrapper that deliberately does NOT implement
/// [RangedReadFileSystem] — exercises the no-index fallback path.
final class _NonRangedFs implements FileSystem {
  _NonRangedFs(this._inner);

  final FileSystem _inner;

  @override
  String get cwd => _inner.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _inner.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _inner.joinPath(parts);

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _inner.readTextFile(path);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _inner.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _inner.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(String path, Uint8List b) =>
      _inner.writeBinaryFile(path, b);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _inner.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _inner.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _inner.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _inner.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _inner.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _inner.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _inner.remove(path, recursive: recursive, force: force);
}
