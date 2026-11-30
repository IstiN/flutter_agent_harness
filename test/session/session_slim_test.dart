import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/src/env/execution_env.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/session/session_chunk_reader.dart';
import 'package:flutter_agent_harness/src/session/session_images.dart';
import 'package:flutter_agent_harness/src/session/session_record.dart';
import 'package:flutter_agent_harness/src/session/session_storage.dart';
import 'package:flutter_agent_harness/src/session_image_slim.dart';
import 'package:flutter_agent_harness/src/context.dart';
import 'package:flutter_agent_harness/src/types.dart';
import 'package:test/test.dart';

Iterable<ImageContent> _imagesOf(Object content) =>
    content is List<ContentBlock>
    ? content.whereType<ImageContent>()
    : const <ImageContent>[];

String? _imageData(Object content) => _imagesOf(content).singleOrNull?.data;

void main() {
  late MemoryFileSystem fs;
  const path = '/sessions/bulk.jsonl';

  setUp(() {
    fs = MemoryFileSystem(cwd: '/');
  });

  String payloadB64(int seed, {int kb = 24}) =>
      base64Encode(List<int>.generate(kb * 1024, (i) => (i + seed) % 251));

  String header() => jsonEncode({
    'type': 'session',
    'version': 3,
    'id': 'bulk',
    'timestamp': '2026-11-01T00:00:00.000Z',
    'cwd': '/work',
  });

  String imageMessage(String id, String b64, {String? parentId}) => jsonEncode({
    'type': 'message',
    'id': id,
    'parentId': ?parentId,
    'timestamp': '2026-11-01T00:00:01.000Z',
    'message': {
      'role': 'user',
      'content': [
        {'type': 'text', 'text': 'shot $id'},
        {'type': 'image', 'data': b64, 'mimeType': 'image/png'},
      ],
      'timestamp': 1700000000000,
    },
  });

  String textMessage(String id, {String? parentId}) => jsonEncode({
    'type': 'message',
    'id': id,
    'parentId': ?parentId,
    'timestamp': '2026-11-01T00:00:02.000Z',
    'message': {
      'role': 'user',
      'content': 'filler ' * 8,
      'timestamp': 1700000000000,
    },
  });

  /// 20 image messages + 5 text messages, each image ~24 KiB of decoded
  /// bytes (~32 KiB of base64 per line) — the shape the issue measured.
  Future<void> writeFixture() async {
    final lines = <String>[header()];
    for (var i = 0; i < 20; i++) {
      lines.add(imageMessage('img$i', payloadB64(i)));
    }
    for (var i = 0; i < 5; i++) {
      lines.add(textMessage('txt$i'));
    }
    await fs.writeFile(path, '${lines.join('\n')}\n');
  }

  group('slimSessionImages (#2509)', () {
    test('externalizes inline images with a verifiable backup', () async {
      await writeFixture();
      final bytesBefore = (await fs.fileInfo(path)).valueOrNull!.size;

      final report = await slimSessionImages(fs, path);

      expect(report.bytesBefore, bytesBefore);
      expect(report.imagesExternalized, 20);
      expect(report.recordsRead, 25); // 20 image + 5 text records
      expect(report.recordIdsChanged, isFalse);
      // ≥80% reduction (issue AC): the base64 payload is ~95% of the file.
      expect(report.bytesAfter, lessThan(bytesBefore * 0.2));
      // The backup holds the original bytes verbatim.
      final backup = await fs.readTextFile(report.backupPath);
      final original = await fs.readTextFile(path);
      expect(
        backup.valueOrNull!.length,
        greaterThan(original.valueOrNull!.length),
      );
      expect((await fs.exists(report.backupPath)).valueOrNull, isTrue);
      // The slimmed lines carry refs, not payloads.
      final slimmed = (await fs.readTextFile(path)).valueOrNull!;
      expect(slimmed, isNot(contains(payloadB64(0).substring(0, 64))));
      expect(slimmed, contains('"type":"imageRef"'));
    });

    test(
      'slimmed ledgers open with byte-identical projected messages',
      () async {
        await writeFixture();
        final inline = await JsonlSessionStorage.open(fs, path);
        final before = await inline.getEntries();

        await slimSessionImages(fs, path);
        final slimmed = await JsonlSessionStorage.open(fs, path);
        final after = await slimmed.getEntries();

        expect(after.map((r) => r.id), before.map((r) => r.id));
        for (var i = 0; i < before.length; i++) {
          final a = (before[i] as MessageRecord).message as UserMessage;
          final b = (after[i] as MessageRecord).message as UserMessage;
          expect(_imageData(b.content), _imageData(a.content));
        }
      },
    );

    test('search-style full scans parse the slimmed file cleanly', () async {
      await writeFixture();
      await slimSessionImages(fs, path);

      final reader = SessionChunkReader(fs: fs, path: path);
      final chunk = await reader.readTail();
      expect(chunk.entries, hasLength(25));
      final hydrated = await JsonlSessionStorage.open(fs, path);
      final message = (await hydrated.getEntries())
          .whereType<MessageRecord>()
          .first;
      final image =
          ((message.message as UserMessage).content as List<ContentBlock>)
              .whereType<ImageContent>()
              .single;
      expect(image.data, payloadB64(0));
    });

    test('dry run writes nothing and projects the reduction', () async {
      await writeFixture();
      final bytesBefore = (await fs.fileInfo(path)).valueOrNull!.size;

      final report = await slimSessionImages(fs, path, dryRun: true);

      expect(report.dryRun, isTrue);
      expect(report.bytesAfter, lessThan(bytesBefore * 0.2));
      expect(report.imagesExternalized, 20);
      expect(
        (await fs.exists(sessionImageRegistryDir(path))).valueOrNull,
        isFalse,
      );
      expect((await fs.exists(report.backupPath)).valueOrNull, isFalse);
      expect((await fs.fileInfo(path)).valueOrNull!.size, bytesBefore);
    });

    test('already-slim ledgers pass through unchanged (idempotent)', () async {
      await writeFixture();
      await slimSessionImages(fs, path);
      final bytesAfterFirst = (await fs.fileInfo(path)).valueOrNull!.size;

      final report = await slimSessionImages(fs, path);

      expect(report.imagesExternalized, 0);
      expect(report.bytesAfter, bytesAfterFirst);
    });

    test('duplicate images across messages write one blob', () async {
      final b64 = payloadB64(99);
      await fs.writeFile(
        path,
        '${[header(), imageMessage('a', b64), imageMessage('b', b64, parentId: 'a')].join('\n')}\n',
      );

      final report = await slimSessionImages(fs, path);

      expect(report.imagesExternalized, 2);
      expect(report.blobsWritten, 1);
      final listing = await fs.listDir(sessionImageRegistryDir(path));
      expect(listing.valueOrNull, hasLength(1));
    });

    test('a second slim rotates the previous backup to .bak1', () async {
      await writeFixture();
      final first = await slimSessionImages(fs, path);
      final backupBytes = (await fs.readTextFile(
        first.backupPath,
      )).valueOrNull!.length;

      final second = await slimSessionImages(fs, path);

      expect(second.backupPath, '$path.bak');
      // The first slim's backup (the original bytes) survived at .bak1.
      expect(
        (await fs.readTextFile('$path.bak1')).valueOrNull!.length,
        backupBytes,
      );
    });

    test('rotated segment siblings are counted, not touched', () async {
      await writeFixture();
      await fs.writeFile('$path.part-0001', '${header()}\n');

      final report = await slimSessionImages(fs, path);

      expect(report.untouchedSegments, 1);
      expect(
        report.summaryLines().any((line) => line.contains('rotated segments')),
        isTrue,
      );
    });

    test('summary lines carry the size math and byte tiers', () {
      expect(formatSlimBytes(512), '512 B');
      expect(formatSlimBytes(4 * 1024), '4.0 KiB');
      expect(formatSlimBytes(3 * 1024 * 1024), '3.0 MiB');
      expect(formatSlimBytes(2 * 1024 * 1024 * 1024), '2.00 GiB');
    });

    test('an undecodable image payload keeps its line inline', () async {
      final broken = imageMessage('bad', payloadB64(7)).replaceFirst(
        '"data":"${payloadB64(7).substring(0, 40)}',
        '"data":"!!!!not-base64!!!!',
      );
      await fs.writeFile(
        path,
        '${[header(), broken, textMessage('txt0')].join('\n')}\n',
      );
      final bytesBefore = (await fs.fileInfo(path)).valueOrNull!.size;

      final report = await slimSessionImages(fs, path);

      expect(report.imagesExternalized, 0);
      expect((await fs.fileInfo(path)).valueOrNull!.size, bytesBefore);
      expect(
        (await fs.readTextFile(path)).valueOrNull,
        contains('!!!!not-base64!!!!'),
      );
    });

    test('a torn line rides verbatim', () async {
      await writeFixture();
      final original = (await fs.readTextFile(path)).valueOrNull!;
      await fs.writeFile(path, '$original{"type":"message","id":"to\n');
      final torn = (await fs.readTextFile(path)).valueOrNull!;

      final report = await slimSessionImages(fs, path);

      expect(report.recordsRead, 26);
      expect((await fs.readTextFile(path)).valueOrNull, contains('"to'));
      expect(torn.length, greaterThan(original.length));
    });

    test("an interrupted run's stale .slimming temp never merges into the "
        'live ledger', () async {
      await writeFixture();
      // Simulate the crash aftermath: a partial rewrite left on disk.
      await fs.writeFile('$path.slimming', 'STALE-PARTIAL-CONTENT\n');

      await slimSessionImages(fs, path);

      final live = (await fs.readTextFile(path)).valueOrNull!;
      expect(live, isNot(contains('STALE-PARTIAL-CONTENT')));
      expect(live, contains('"type":"imageRef"'));
      expect(
        await fs.exists('$path.slimming').then((r) => r.valueOrNull),
        isFalse,
      );
    });

    test('a ledger mutated between the scans aborts with the original '
        'intact', () async {
      await writeFixture();
      final mutating = _MutateBetweenScansFs(fs, path);
      // Replace img0 with imgA (same byte length, different id): pass 2
      // must see the mutation and abort instead of writing pass-1 text.
      mutating.mutate = () async {
        final text = (await fs.readTextFile(path)).valueOrNull!;
        await fs.writeFile(
          path,
          text.replaceFirst('"id":"img0"', '"id":"imgA"'),
        );
      };

      await expectLater(
        slimSessionImages(mutating, path),
        throwsA(
          isA<SessionSlimException>().having(
            (e) => e.code,
            'code',
            SessionSlimErrorCode.integrity,
          ),
        ),
      );

      // The live file is the MUTATED ORIGINAL — slim aborted before the
      // swap, so no slimmed rewrite replaced it and no temp survives.
      final live = (await fs.readTextFile(path)).valueOrNull!;
      expect(live, contains('"id":"imgA"')); // the mutation is the source
      expect(live, contains('"type":"image"')); // not slimmed in place
      expect(live, isNot(contains('"type":"imageRef"')));
      expect(
        await fs.exists('$path.slimming').then((r) => r.valueOrNull),
        isFalse,
      );
    });
  });
}

/// Delegates everything; fires [mutate] right before the second scan's
/// first ranged read — the concurrent-mutation window the id-map check
/// exists to catch.
final class _MutateBetweenScansFs
    implements FileSystem, RangedReadFileSystem, RenamableFileSystem {
  _MutateBetweenScansFs(this._delegate, this.path);

  final FileSystem _delegate;
  final String path;
  int _reads = 0;
  Future<void> Function()? mutate;

  @override
  String get cwd => _delegate.cwd;

  @override
  Future<Result<String, FileError>> absolutePath(String path) =>
      _delegate.absolutePath(path);

  @override
  Future<Result<String, FileError>> joinPath(List<String> parts) =>
      _delegate.joinPath(parts);

  @override
  Future<Result<String, FileError>> readTextFile(String path) =>
      _delegate.readTextFile(path);

  @override
  Future<Result<Uint8List, FileError>> readBinaryFile(String path) =>
      _delegate.readBinaryFile(path);

  @override
  Future<Result<List<String>, FileError>> readTextLines(
    String path, {
    int? maxLines,
  }) => _delegate.readTextLines(path, maxLines: maxLines);

  @override
  Future<Result<void, FileError>> writeBinaryFile(
    String path,
    Uint8List content,
  ) => _delegate.writeBinaryFile(path, content);

  @override
  Future<Result<void, FileError>> writeFile(String path, String content) =>
      _delegate.writeFile(path, content);

  @override
  Future<Result<void, FileError>> appendFile(String path, String content) =>
      _delegate.appendFile(path, content);

  @override
  Future<Result<FileInfo, FileError>> fileInfo(String path) =>
      _delegate.fileInfo(path);

  @override
  Future<Result<List<FileInfo>, FileError>> listDir(String path) =>
      _delegate.listDir(path);

  @override
  Future<Result<bool, FileError>> exists(String path) => _delegate.exists(path);

  @override
  Future<Result<void, FileError>> createDir(
    String path, {
    bool recursive = true,
  }) => _delegate.createDir(path, recursive: recursive);

  @override
  Future<Result<void, FileError>> remove(
    String path, {
    bool recursive = false,
    bool force = false,
  }) => _delegate.remove(path, recursive: recursive, force: force);

  @override
  Future<Result<Uint8List, FileError>> readRange(
    String path,
    int start,
    int end,
  ) async {
    _reads++;
    if (_reads == 2) await mutate?.call();
    return (_delegate as RangedReadFileSystem).readRange(path, start, end);
  }

  @override
  Future<Result<void, FileError>> renamePath(String from, String to) =>
      (_delegate as RenamableFileSystem).renamePath(from, to);
}
