// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Perf gate for issue #2508: `session_search` over a generated ≥1 GiB
/// ledger with the fleet's realistic record mix (39% of records carry an
/// image block; image payloads ≈90% of the bytes) must complete the
/// default branch search AND map mode within the 10 s scan budget — the
/// owner's 7.4 GiB ledger made every default search capped/partial (two
/// full IO+JSON passes). The sidecar record index turns the warm path
/// into an index walk: a search after an append touches only the new
/// tail bytes, never the file.
///
/// The fixture is generated dynamically into a temp directory (streamed
/// to disk like the #369 gate) and searched in-process through the real
/// [LocalExecutionEnv] — no VM/kernel compile noise.
@TestOn('vm')
@Tags(['integration', 'perf'])
@Timeout(Duration(minutes: 15))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/env/io_execution_env.dart';
import 'package:test/test.dart';

/// The ledger size: just over the AC's ≥1 GiB bound.
const _ledgerBytes = (1 << 30) + (64 << 20);

/// Share of records carrying an image block (the fleet's measured mix).
const _imageRecordShare = 0.39;

/// Share of the file's bytes the image payloads take.
const _imageByteShare = 0.9;

const _needleText = 'the WASM ceiling decision stays under 2 MB per bundle';

/// Counts segment bytes read through [readRange] (index bytes excluded).
final class _SegmentReadCounter implements FileSystem, RangedReadFileSystem {
  _SegmentReadCounter(this._inner);

  final FileSystem _inner;

  var segmentBytesRead = 0;

  bool _isIdx(String path) => path.endsWith('.idx') || path.endsWith('.tmp');

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) async {
    final ranged = _inner as RangedReadFileSystem;
    final read = await ranged.readRange(path, start, end);
    if (read.isOk && !_isIdx(path)) segmentBytesRead += end - start;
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

const _base64Chars =
    'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';

String _imagePayload(int byteLength) {
  final buf = StringBuffer();
  var seed = 0x12345678;
  for (var i = 0; i < byteLength; i++) {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    buf.writeCharCode(_base64Chars.codeUnitAt(seed >> 16 & 63));
  }
  return buf.toString();
}

/// Generates the ledger: a linear record chain of small text messages
/// (61%) and image-block messages (39%), sized so the image payloads
/// carry ~90% of the bytes. Every ~9th text record carries the needle.
Future<int> _generateLedger(String path, int targetBytes) async {
  final sink = File(path).openWrite();
  const recordBudget =
      10000; // ~103 KiB/record, like the 74k/7.4 GiB fleet ledger.
  final avgBytes = targetBytes / recordBudget;
  final imageSize = (avgBytes * _imageByteShare / _imageRecordShare).round();
  final textBudget =
      (avgBytes * (1 - _imageByteShare) / (1 - _imageRecordShare)).round();
  // gh-2780: generate the image payload ONCE — its content is never
  // asserted (only its byte size feeds the ~90%-of-bytes mix), and
  // regenerating ~390 × ~238 KiB char-by-char dominated setUpAll
  // (21.3 s of the CI shard wall). Records still differ in id, text
  // prefix, timestamp and parent chain, so the ledger shape is
  // unchanged.
  final imagePayload = _imagePayload(imageSize);
  const filler =
      'ordinary engineering progress note about the build, tests and '
      'review notes for this turn of the session ';
  var prevId = '';
  var id = 0;
  var bytes = 0;
  while (bytes < targetBytes) {
    id++;
    final rid = 'r$id';
    final isImage = id % 100 < (_imageRecordShare * 100).round();
    final text = id % 9 == 0 ? _needleText : filler;
    final Map<String, dynamic> message;
    if (isImage) {
      message = {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'screenshot $id: $text'},
          {'type': 'image', 'data': imagePayload, 'mimeType': 'image/png'},
        ],
      };
    } else {
      final body = (text * (textBudget ~/ text.length + 1)).substring(
        0,
        textBudget,
      );
      message = {
        'role': id.isEven ? 'user' : 'assistant',
        'content': id.isEven
            ? body
            : [
                {'type': 'text', 'text': body},
              ],
      };
    }
    final line = jsonEncode({
      'type': 'message',
      'id': rid,
      'parentId': prevId.isEmpty ? null : prevId,
      'timestamp': DateTime.utc(
        2026,
        1,
        1,
      ).add(Duration(milliseconds: id * 500)).toIso8601String(),
      'message': message,
    });
    prevId = rid;
    final encoded = utf8.encode('$line\n');
    bytes += encoded.length;
    sink.add(encoded);
    if (id % 500 == 0) await sink.flush();
  }
  await sink.flush();
  await sink.close();
  return id;
}

void main() {
  late Directory tempDir;
  late LocalExecutionEnv env;
  late String ledgerPath;
  late int recordCount;

  setUpAll(() async {
    tempDir = Directory.systemTemp.createTempSync('fa_perf_2508_ledger_');
    ledgerPath = '${tempDir.path}/giant.jsonl';
    recordCount = await _generateLedger(ledgerPath, _ledgerBytes);
    env = LocalExecutionEnv(cwd: tempDir.path);
  });

  tearDownAll(() async {
    await tempDir.delete(recursive: true);
  });

  test('default branch search + map mode complete within the 10 s budget '
      '(cold: the pass also builds the sidecar index)', () async {
    final branchSw = Stopwatch()..start();
    final branch = await searchSessionFile(
      env,
      ledgerPath,
      SessionSearchQuery.fromArgs({'query': 'WASM ceiling'}),
    );
    branchSw.stop();
    expect(branch.hits.length, greaterThanOrEqualTo(40));
    // The scan must finish, not time out mid-way.
    expect(branch.truncationReason, isNot('time budget'));
    expect(branchSw.elapsed, lessThan(sessionSearchTimeBudget));

    final mapSw = Stopwatch()..start();
    final map = await searchSessionFile(
      env,
      ledgerPath,
      SessionSearchQuery.fromArgs(const {'mode': 'map'}),
    );
    mapSw.stop();
    expect(map.map!.recordCount, recordCount);
    expect(map.truncationReason, isNot('time budget'));
    expect(mapSw.elapsed, lessThan(sessionSearchTimeBudget));
    // ignore: avoid_print
    print(
      'branch search (cold): ${branchSw.elapsedMilliseconds} ms; '
      'map (cold): ${mapSw.elapsedMilliseconds} ms; '
      'records: $recordCount',
    );
  });

  test('a warm search over an appended tail touches only the tail', () async {
    // Warm the index first (the cold test above ran on the same env;
    // rebuild defensively in case of shard reordering).
    await searchSessionFile(
      env,
      ledgerPath,
      SessionSearchQuery.fromArgs({'query': 'WASM ceiling'}),
    );
    // Append a ~5 MB tail: 40 needle records (~128 KiB each with an
    // image block).
    final tailSw = Stopwatch()..start();
    const tailRecords = 40;
    // gh-2780: one payload for the whole tail — content is never
    // asserted, only the ~128 KiB/record byte shape matters.
    final tailPayload = _imagePayload(96 * 1024);
    final tailSink = File(ledgerPath).openWrite(mode: FileMode.append);
    for (var i = 0; i < tailRecords; i++) {
      tailSink.add(
        utf8.encode(
          '${jsonEncode({
            'type': 'message',
            'id': 'tail$i',
            'parentId': i == 0 ? 'r$recordCount' : 'tail${i - 1}',
            'timestamp': DateTime.utc(2026, 6, 1).add(Duration(milliseconds: i * 500)).toIso8601String(),
            'message': {
              'role': 'user',
              'content': [
                {'type': 'text', 'text': 'tail shot $i: $_needleText'},
                {'type': 'image', 'data': tailPayload, 'mimeType': 'image/png'},
              ],
            },
          })}\n',
        ),
      );
    }
    await tailSink.flush();
    await tailSink.close();

    // 1. The warm COMMON-WORD search: the prefix settles every match
    // in place, so the build extension scans only the new tail —
    // never the whole GiB.
    final counter = _SegmentReadCounter(env);
    final commonQuery = SessionSearchQuery.fromArgs({
      'query': 'engineering progress',
    });
    final sw = Stopwatch()..start();
    final common = await searchSessionFile(counter, ledgerPath, commonQuery);
    sw.stop();
    final sizeAfter = await File(ledgerPath).length();
    expect(common.hits, hasLength(40)); // capped page of filler hits.
    expect(counter.segmentBytesRead, greaterThan(0));
    expect(counter.segmentBytesRead, lessThan(sizeAfter ~/ 10));
    expect(sw.elapsed, lessThan(sessionSearchTimeBudget));

    // 2. The rare-needle search over the same warm index: matches
    // only the appended records; every truncated non-matching record
    // is verified at its byte offset (≈ the file's non-image byte
    // share — the same bytes ONE raw scan would read, never the two
    // full passes of the pre-#2508 default), still within budget.
    final rareSw = Stopwatch()..start();
    final rare = await searchSessionFile(
      env,
      ledgerPath,
      SessionSearchQuery.fromArgs({'query': 'tail shot'}),
    );
    rareSw.stop();
    expect(rare.hits, hasLength(tailRecords));
    expect(rareSw.elapsed, lessThan(sessionSearchTimeBudget));
    // ignore: avoid_print
    print(
      'warm common-word search: ${sw.elapsedMilliseconds} ms, '
      'tail scan ${counter.segmentBytesRead ~/ (1 << 20)} MiB of '
      '${sizeAfter ~/ (1 << 20)} MiB; rare needle: '
      '${rareSw.elapsedMilliseconds} ms; append '
      '${tailSw.elapsedMilliseconds} ms',
    );
  });
}
