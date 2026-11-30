import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/src/agent/image_registry.dart';
import 'package:flutter_agent_harness/src/env/execution_env.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/session/session_images.dart';
import 'package:flutter_agent_harness/src/session/session_record.dart';
import 'package:flutter_agent_harness/src/session/session_storage.dart';
import 'package:flutter_agent_harness/src/session/windowed_session_storage.dart';
import 'package:flutter_agent_harness/src/context.dart';
import 'package:flutter_agent_harness/src/types.dart';
import 'package:test/test.dart';

void main() {
  late MemoryFileSystem fs;
  const path = '/sessions/img.jsonl';

  setUp(() {
    fs = MemoryFileSystem(cwd: '/');
  });

  // Deterministic ~24 KiB payload: big enough that the size math is
  // unambiguous, small enough to keep the test fast.
  String payloadB64(int seed) {
    final bytes = List<int>.generate(24 * 1024, (i) => (i + seed) % 251);
    return base64Encode(bytes);
  }

  MessageRecord userImageRecord(
    String id, {
    required String b64,
    String? parentId,
    String mimeType = 'image/png',
  }) => MessageRecord(
    id: id,
    parentId: parentId,
    timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    message: UserMessage(
      content: [
        TextContent(text: 'look'),
        ImageContent(data: b64, mimeType: mimeType),
      ],
      timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
    ),
  );

  Future<JsonlSessionStorage> create() =>
      JsonlSessionStorage.create(fs, path, cwd: '/work', sessionId: 'img');

  Future<Map<String, dynamic>> readRecordLine(int lineNumber) async {
    final lines = (await fs.readTextFile(path)).valueOrNull!.split('\n');
    return jsonDecode(lines[lineNumber]) as Map<String, dynamic>;
  }

  group('append externalization (#2509)', () {
    test(
      'a message with an inline image lands as imageRef + registry blob',
      () async {
        final storage = await create();
        final b64 = payloadB64(1);
        await storage.appendEntry(userImageRecord('m1', b64: b64));

        final line = await readRecordLine(1);
        final content = (line['message'] as Map)['content'] as List;
        expect(content[0]['type'], 'text');
        final ref = content[1];
        expect(ref['type'], 'imageRef');
        expect(ref['sha'], hasLength(64));
        expect(ref['mimeType'], 'image/png');
        expect(ref['bytes'], 24 * 1024);
        expect(jsonEncode(line), isNot(contains(b64)));

        final blob = await fs.readBinaryFile(
          sessionImageBlobPath(
            sessionImageRegistryDir(path),
            ref['sha'] as String,
          ),
        );
        expect(blob.valueOrNull, base64Decode(b64));
      },
    );

    test(
      'the same image bytes write one blob (content-address dedup)',
      () async {
        final storage = await create();
        final b64 = payloadB64(2);
        await storage.appendEntry(userImageRecord('m1', b64: b64));
        await storage.appendEntry(
          userImageRecord('m2', b64: b64, parentId: 'm1'),
        );

        final listing = await fs.listDir(sessionImageRegistryDir(path));
        expect(listing.valueOrNull, hasLength(1));
      },
    );

    test('reopening hydrates refs back to the exact inline bytes', () async {
      final storage = await create();
      final b64 = payloadB64(3);
      await storage.appendEntry(userImageRecord('m1', b64: b64));

      final reopened = await JsonlSessionStorage.open(fs, path);
      final entries = await reopened.getEntries();
      final message = (entries.single as MessageRecord).message as UserMessage;
      final image = (message.content as List<ContentBlock>)
          .whereType<ImageContent>()
          .single;
      expect(image.data, b64);
      expect(image.mimeType, 'image/png');
    });

    test('an old ledger with inline base64 loads unchanged', () async {
      final b64 = payloadB64(4);
      final header = jsonEncode({
        'type': 'session',
        'version': 3,
        'id': 'legacy',
        'timestamp': '2026-11-01T00:00:00.000Z',
        'cwd': '/work',
      });
      final record = jsonEncode({
        'type': 'message',
        'id': 'm1',
        'parentId': null,
        'timestamp': '2026-11-01T00:00:01.000Z',
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'legacy shot'},
            {'type': 'image', 'data': b64, 'mimeType': 'image/png'},
          ],
          'timestamp': 1700000000000,
        },
      });
      await fs.writeFile(path, '$header\n$record\n');

      final reopened = await JsonlSessionStorage.open(fs, path);
      final message = (await reopened.getEntries()).single as MessageRecord;
      final image =
          ((message.message as UserMessage).content as List<ContentBlock>)
              .whereType<ImageContent>()
              .single;
      expect(image.data, b64);
      // A pure read never creates the registry dir.
      expect(
        (await fs.exists(sessionImageRegistryDir(path))).valueOrNull,
        isFalse,
      );
    });

    test('tool-result images externalize too', () async {
      final storage = await create();
      final b64 = payloadB64(5);
      await storage.appendEntry(
        MessageRecord(
          id: 't1',
          parentId: null,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          message: ToolResultMessage(
            toolCallId: 'call1',
            toolName: 'shot',
            content: [
              TextContent(text: 'out'),
              ImageContent(data: b64, mimeType: 'image/jpeg'),
            ],
            isError: false,
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          ),
        ),
      );
      final line = await readRecordLine(1);
      final content = (line['message'] as Map)['content'] as List;
      expect(content[1]['type'], 'imageRef');
    });
  });

  group('missing-blob degradation (#2509)', () {
    test('a lost blob stays a session-image ref and the request build '
        'degrades it to an unavailable note', () async {
      final storage = await create();
      final b64 = payloadB64(6);
      await storage.appendEntry(userImageRecord('m1', b64: b64));

      final dir = sessionImageRegistryDir(path);
      for (final file in (await fs.listDir(dir)).valueOrNull ?? const []) {
        await fs.remove(file.path);
      }

      final reopened = await JsonlSessionStorage.open(fs, path);
      final message = (await reopened.getEntries()).single as MessageRecord;
      final image =
          ((message.message as UserMessage).content as List<ContentBlock>)
              .whereType<ImageContent>()
              .single;
      expect(image.data, startsWith('session-image://'));

      final rewritten = rewriteHistoryImages([message.message]);
      final degraded =
          ((rewritten.single as UserMessage).content as List<ContentBlock>)
              .whereType<TextContent>()
              .last;
      expect(degraded.text, startsWith('[image unavailable:'));
    });

    test('a tool-result ref degrades in the request build too', () {
      final toolResult = ToolResultMessage(
        toolCallId: 'call1',
        toolName: 'shot',
        content: [
          TextContent(text: 'out'),
          ImageContent(data: imageRefDataUri('a' * 64), mimeType: 'image/png'),
        ],
        isError: false,
        timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      );
      final rewritten = rewriteHistoryImages([toolResult]);
      final message = rewritten.single as ToolResultMessage;
      expect(message.content.whereType<ImageContent>(), isEmpty);
      expect(
        message.content.whereType<TextContent>().last.text,
        imageRefUnavailableNote('a' * 64),
      );
    });

    test('image-free messages ride the degrade pass untouched', () {
      final text = UserMessage.text('no images here');
      final rewritten = rewriteHistoryImages([text]);
      expect(rewritten.single, isA<UserMessage>());
      expect(rewritten.single, same(text));
    });
  });

  group('hydration shapes (#2509)', () {
    test('a custom_message record with an image block hydrates', () async {
      final b64 = payloadB64(9);
      final storage = await create();
      await storage.appendEntry(
        CustomMessageRecord(
          id: 'cm1',
          parentId: null,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          customType: 'note',
          content: [
            TextContent(text: 'pinned'),
            ImageContent(data: b64, mimeType: 'image/png'),
          ],
          display: true,
        ),
      );

      final reopened = await JsonlSessionStorage.open(fs, path);
      final record = (await reopened.getEntries())
          .whereType<CustomMessageRecord>()
          .single;
      expect(
        ((record.content as List<ContentBlock>)
                .whereType<ImageContent>()
                .single)
            .data,
        b64,
      );
    });

    test('a tool-result ref hydrates back to the exact bytes', () async {
      final b64 = payloadB64(13);
      final storage = await create();
      // Round-trip: append inline (externalizes), reopen (hydrates).
      await storage.appendEntry(
        MessageRecord(
          id: 't1',
          parentId: null,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          message: ToolResultMessage(
            toolCallId: 'call1',
            toolName: 'shot',
            content: [
              TextContent(text: 'out'),
              ImageContent(data: b64, mimeType: 'image/jpeg'),
            ],
            isError: true,
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          ),
        ),
      );

      final reopened = await JsonlSessionStorage.open(fs, path);
      final message =
          ((await reopened.getEntries()).single as MessageRecord).message
              as ToolResultMessage;
      final image = message.content.whereType<ImageContent>().single;
      expect(image.data, b64);
      expect(message.toolCallId, 'call1');
      expect(message.toolName, 'shot');
      expect(message.isError, isTrue);
    });

    test('an assistant message never plans a ref — the URI stays', () async {
      final header = jsonEncode({
        'type': 'session',
        'version': 3,
        'id': 'asst',
        'timestamp': '2026-11-01T00:00:00.000Z',
        'cwd': '/work',
      });
      final record = jsonEncode({
        'type': 'message',
        'id': 'a1',
        'parentId': null,
        'timestamp': '2026-11-01T00:00:01.000Z',
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': 'hi'},
            {'type': 'imageRef', 'sha': 'c' * 64, 'mimeType': 'image/png'},
          ],
          'timestamp': 1700000000000,
        },
      });
      await fs.writeFile(path, '$header\n$record\n');
      await fs.createDir(sessionImageRegistryDir(path), recursive: true);

      final reopened = await JsonlSessionStorage.open(fs, path);
      final content =
          (((await reopened.getEntries()).single as MessageRecord).message
                  as AssistantMessage)
              .content;
      // No plan was made: the ref block stays an unresolved URI (the
      // request build degrades it), no rebuild happened.
      expect(
        content.whereType<ImageContent>().single.data,
        startsWith('session-image://'),
      );
    });

    test(
      'encodeRecordLine normalizes an already-ref record without IO',
      () async {
        final record = userImageRecord('m1', b64: payloadB64(10));
        final dir = sessionImageRegistryDir(path);
        expect(await fs.exists(dir).then((r) => r.valueOrNull), isFalse);

        // A hydrated-elsewhere record re-appended: data is the URI form.
        final refRecord = MessageRecord(
          id: record.id,
          parentId: record.parentId,
          timestamp: record.timestamp,
          message: UserMessage(
            content: [
              const TextContent(text: 'look'),
              ImageContent(
                data: imageRefDataUri('b' * 64),
                mimeType: 'image/png',
              ),
            ],
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          ),
        );
        final line = await encodeRecordLine(refRecord, fs: fs, filePath: path);
        expect(line, contains('"type":"imageRef"'));
        expect(line, contains('"sha":"${'b' * 64}"'));
        expect((await fs.exists(dir)).valueOrNull, isFalse);
      },
    );
  });

  group('torn registry blob (#2509 review round 1)', () {
    test('a size-mismatched blob is rewritten, never deduped', () async {
      final storage = await create();
      final b64 = payloadB64(11);
      await storage.appendEntry(userImageRecord('m1', b64: b64));
      final dir = sessionImageRegistryDir(path);
      final blobPath = (await fs.listDir(dir)).valueOrNull!.single.path;

      // Simulate a crash mid-blob-write: half the decoded bytes on disk.
      final full = (await fs.readBinaryFile(blobPath)).valueOrNull!;
      await fs.writeBinaryFile(blobPath, full.sublist(0, full.length ~/ 2));

      // The next append of the same image must NOT trust the torn blob.
      final reopened = await JsonlSessionStorage.open(fs, path);
      await reopened.appendEntry(
        userImageRecord('m2', b64: b64, parentId: 'm1'),
      );
      expect((await fs.readBinaryFile(blobPath)).valueOrNull, full);
    });

    test('a torn blob never hydrates as wrong bytes — it degrades', () async {
      final storage = await create();
      final b64 = payloadB64(12);
      await storage.appendEntry(userImageRecord('m1', b64: b64));
      final dir = sessionImageRegistryDir(path);
      final blobPath = (await fs.listDir(dir)).valueOrNull!.single.path;
      final full = (await fs.readBinaryFile(blobPath)).valueOrNull!;
      await fs.writeBinaryFile(blobPath, full.sublist(0, full.length ~/ 2));

      final reopened = await JsonlSessionStorage.open(fs, path);
      final message = (await reopened.getEntries()).single as MessageRecord;
      final content =
          (message.message as UserMessage).content as List<ContentBlock>;
      final image = content.whereType<ImageContent>().singleOrNull;
      // Either the ref stayed a URI or degraded — NEVER partial bytes.
      if (image != null) {
        expect(image.data, startsWith('session-image://'));
      } else {
        expect(content.last, isA<TextContent>());
      }
      final rewritten = rewriteHistoryImages([message.message]);
      final textBlocks =
          ((rewritten.single as UserMessage).content as List<ContentBlock>)
              .whereType<TextContent>();
      expect(
        textBlocks.any((block) => block.text.startsWith('[image unavailable:')),
        isTrue,
      );
    });
  });

  group('crafted refs (#2509 review round 1)', () {
    String header() => jsonEncode({
      'type': 'session',
      'version': 3,
      'id': 'crafted',
      'timestamp': '2026-11-01T00:00:00.000Z',
      'cwd': '/work',
    });

    String refLine(String id, String sha) => jsonEncode({
      'type': 'message',
      'id': id,
      'parentId': null,
      'timestamp': '2026-11-01T00:00:01.000Z',
      'message': {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': 'crafted'},
          {'type': 'imageRef', 'sha': sha, 'mimeType': 'image/png'},
        ],
        'timestamp': 1700000000000,
      },
    });

    Future<MessageRecord> openSingleRecord() async {
      final reopened = await JsonlSessionStorage.open(fs, path);
      return (await reopened.getEntries()).single as MessageRecord;
    }

    test('a path-escape sha never hydrates outside the registry', () async {
      await fs.writeFile(
        path,
        '${[header(), refLine('m1', '../../evil')].join('\n')}\n',
      );
      await fs.writeFile('/sessions/evil.bin', 'STOLEN-BYTES');

      final record = await openSingleRecord();
      final content =
          (record.message as UserMessage).content as List<ContentBlock>;
      // Degraded at decode to a note — never an ImageContent, never a
      // read outside the registry dir.
      expect(content.whereType<ImageContent>(), isEmpty);
      expect(
        content.whereType<TextContent>().last.text,
        '[image unavailable: ../../ev]',
      );
    });

    test('a short sha cannot crash the request build', () async {
      await fs.writeFile(
        path,
        '${[header(), refLine('m1', 'ab')].join('\n')}\n',
      );

      final record = await openSingleRecord();
      final content =
          (record.message as UserMessage).content as List<ContentBlock>;
      expect(content.whereType<ImageContent>(), isEmpty);
      // The request build over the degraded record never throws.
      final rewritten = rewriteHistoryImages([record.message]);
      expect(rewritten.single, isA<UserMessage>());
    });

    test(
      'append normalizes an invalid ref to the note, not a new ref',
      () async {
        final storage = await create();
        await storage.appendEntry(
          MessageRecord(
            id: 'm1',
            parentId: null,
            timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            message: UserMessage(
              content: [
                const TextContent(text: 'look'),
                ImageContent(
                  data: imageRefDataUri('../../evil'),
                  mimeType: 'image/png',
                ),
              ],
              timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            ),
          ),
        );

        final line = await readRecordLine(1);
        final content = (line['message'] as Map)['content'] as List;
        expect(content.last['type'], 'text');
        expect(content.last['text'], '[image unavailable: ../../ev]');
        expect(jsonEncode(line), isNot(contains('imageRef')));
      },
    );
  });

  group('inline fallback (#2509)', () {
    test('a failing registry write persists the record inline', () async {
      final storage = await JsonlSessionStorage.create(
        _NoBinaryWriteFs(fs),
        path,
        cwd: '/work',
        sessionId: 'img',
      );
      final b64 = payloadB64(7);
      await storage.appendEntry(userImageRecord('m1', b64: b64));

      final line = await readRecordLine(1);
      final content = (line['message'] as Map)['content'] as List;
      expect(content[1]['type'], 'image');
      expect(content[1]['data'], b64);
    });
  });

  group('windowed hydration (#2509)', () {
    test('windowed open hydrates resident records', () async {
      final storage = await create();
      final b64 = payloadB64(8);
      await storage.appendEntry(userImageRecord('m1', b64: b64));

      final windowed = await WindowedSessionStorage.open(fs, path);
      final entries = await windowed.getEntries();
      final record = entries.whereType<MessageRecord>().single;
      final image =
          ((record.message as UserMessage).content as List<ContentBlock>)
              .whereType<ImageContent>()
              .single;
      expect(image.data, b64);
    });
  });
}

/// Delegates everything except binary writes, which always fail — the
/// registry-write fallback keeps persistence alive with an inline record.
final class _NoBinaryWriteFs implements FileSystem {
  _NoBinaryWriteFs(this._delegate);

  final FileSystem _delegate;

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
  ) async => Err(
    FileError(
      FileErrorCode.unknown,
      'binary writes disabled for the fallback test',
      path: path,
    ),
  );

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
}
