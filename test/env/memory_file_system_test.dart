import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('Result', () {
    test('ok exposes value', () {
      const result = Ok<String, FileError>('hi');
      expect(result.isOk, isTrue);
      expect(result.isErr, isFalse);
      expect(result.valueOrNull, 'hi');
      expect(result.errorOrNull, isNull);
      expect(result.getOrThrow(), 'hi');
    });

    test('err exposes error and getOrThrow throws it', () {
      final result = Err<String, FileError>(
        FileError(FileErrorCode.notFound, 'missing'),
      );
      expect(result.isOk, isFalse);
      expect(result.isErr, isTrue);
      expect(result.valueOrNull, isNull);
      expect(result.errorOrNull?.code, FileErrorCode.notFound);
      expect(result.getOrThrow, throwsA(isA<FileError>()));
    });
  });

  group('MemoryFileSystem', () {
    late MemoryFileSystem fs;

    setUp(() {
      fs = MemoryFileSystem(cwd: '/work');
    });

    test('write then read round-trips, creating parent dirs', () async {
      final write = await fs.writeFile('a/b/c.txt', 'hello');
      expect(write.isOk, isTrue);
      final read = await fs.readTextFile('/work/a/b/c.txt');
      expect(read.valueOrNull, 'hello');
    });

    test('binary write/read round-trips', () async {
      final bytes = Uint8List.fromList([0, 1, 2, 255]);
      expect((await fs.writeBinaryFile('/work/bin.dat', bytes)).isOk, isTrue);
      final read = await fs.readBinaryFile('/work/bin.dat');
      expect(read.valueOrNull, bytes);
    });

    test('read of missing file returns not_found', () async {
      final result = await fs.readTextFile('nope.txt');
      expect(result.errorOrNull?.code, FileErrorCode.notFound);
    });

    test('read of a directory returns is_directory', () async {
      await fs.createDir('/work/dir');
      final result = await fs.readTextFile('/work/dir');
      expect(result.errorOrNull?.code, FileErrorCode.isDirectory);
    });

    test('appendFile appends and creates the file when missing', () async {
      await fs.appendFile('/work/log.txt', 'one\n');
      await fs.appendFile('/work/log.txt', 'two\n');
      expect(
        (await fs.readTextFile('/work/log.txt')).valueOrNull,
        'one\ntwo\n',
      );
    });

    test('writeFile overwrites existing content', () async {
      await fs.writeFile('/work/f.txt', 'first');
      await fs.writeFile('/work/f.txt', 'second');
      expect((await fs.readTextFile('/work/f.txt')).valueOrNull, 'second');
    });

    test(
      'exists is false for missing paths, true for files and dirs',
      () async {
        expect((await fs.exists('/work/x')).valueOrNull, isFalse);
        await fs.writeFile('/work/x/y.txt', 'y');
        expect((await fs.exists('/work/x')).valueOrNull, isTrue);
        expect((await fs.exists('/work/x/y.txt')).valueOrNull, isTrue);
      },
    );

    test('listDir returns direct children with kinds', () async {
      await fs.writeFile('/work/d/file.txt', 'data');
      await fs.createDir('/work/d/sub');
      final result = await fs.listDir('/work/d');
      final infos = result.getOrThrow();
      expect(infos, hasLength(2));
      final byName = {for (final info in infos) info.name: info};
      expect(byName['file.txt']?.kind, FileKind.file);
      expect(byName['file.txt']?.path, '/work/d/file.txt');
      expect(byName['file.txt']?.size, 4);
      expect(byName['sub']?.kind, FileKind.directory);
    });

    test('listDir on missing dir returns not_found', () async {
      final result = await fs.listDir('/work/ghost');
      expect(result.errorOrNull?.code, FileErrorCode.notFound);
    });

    test('listDir on a file returns not_directory', () async {
      await fs.writeFile('/work/f.txt', 'x');
      final result = await fs.listDir('/work/f.txt');
      expect(result.errorOrNull?.code, FileErrorCode.notDirectory);
    });

    test('createDir non-recursive fails when parent is missing', () async {
      final result = await fs.createDir('/work/no/parent', recursive: false);
      expect(result.errorOrNull?.code, FileErrorCode.notFound);
    });

    test('remove deletes files and, recursively, directories', () async {
      await fs.writeFile('/work/d/f.txt', 'x');
      final notRecursive = await fs.remove('/work/d');
      expect(notRecursive.errorOrNull?.code, FileErrorCode.invalid);
      await fs.remove('/work/d', recursive: true);
      expect((await fs.exists('/work/d')).valueOrNull, isFalse);
    });

    test('remove of a missing path fails unless force', () async {
      final result = await fs.remove('/work/ghost');
      expect(result.errorOrNull?.code, FileErrorCode.notFound);
      expect((await fs.remove('/work/ghost', force: true)).isOk, isTrue);
    });

    test('readTextLines splits lines and honors maxLines', () async {
      await fs.writeFile('/work/l.txt', 'a\nb\nc\n');
      expect((await fs.readTextLines('/work/l.txt')).getOrThrow(), [
        'a',
        'b',
        'c',
      ]);
      expect(
        (await fs.readTextLines('/work/l.txt', maxLines: 2)).getOrThrow(),
        ['a', 'b'],
      );
      expect(
        (await fs.readTextLines('/work/l.txt', maxLines: 0)).getOrThrow(),
        isEmpty,
      );
    });

    test(
      'readTextLines bounded read ignores a huge malformed UTF-8 tail',
      () async {
        final header = utf8.encode('first\nsecond\n');
        final bytes = Uint8List(header.length + 4 * 1024 * 1024);
        bytes.setRange(0, header.length, header);
        bytes.fillRange(header.length, bytes.length, 0xff);
        await fs.writeBinaryFile('/work/huge.jsonl', bytes);

        expect(
          (await fs.readTextLines(
            '/work/huge.jsonl',
            maxLines: 2,
          )).getOrThrow(),
          ['first', 'second'],
        );
        // Asking for the tail (or the whole file) retains strict UTF-8 behavior.
        await expectLater(
          fs.readTextLines('/work/huge.jsonl', maxLines: 3),
          throwsA(isA<FormatException>()),
        );
        await expectLater(
          fs.readTextLines('/work/huge.jsonl'),
          throwsA(isA<FormatException>()),
        );
      },
    );

    test('readTextLines bounded reads preserve empty-line semantics', () async {
      await fs.writeFile('/work/empty-lines.txt', '\nnext');
      expect(
        (await fs.readTextLines(
          '/work/empty-lines.txt',
          maxLines: 1,
        )).getOrThrow(),
        [''],
      );
      expect(
        (await fs.readTextLines(
          '/work/empty-lines.txt',
          maxLines: 2,
        )).getOrThrow(),
        ['', 'next'],
      );
      await fs.writeFile('/work/only-newline.txt', '\n');
      expect(
        (await fs.readTextLines(
          '/work/only-newline.txt',
          maxLines: 1,
        )).getOrThrow(),
        isEmpty,
      );
    });

    test(
      'absolutePath resolves relatives against cwd and normalizes',
      () async {
        expect(
          (await fs.absolutePath('x/../y.txt')).getOrThrow(),
          '/work/y.txt',
        );
        expect(
          (await fs.absolutePath('/abs/p.txt')).getOrThrow(),
          '/abs/p.txt',
        );
      },
    );

    test('joinPath joins segments in the fs namespace', () async {
      expect(
        (await fs.joinPath(['/root', 'a', 'b.txt'])).getOrThrow(),
        '/root/a/b.txt',
      );
    });

    test('fileInfo reports size and mtime', () async {
      await fs.writeFile('/work/f.txt', 'hello');
      final info = (await fs.fileInfo('/work/f.txt')).getOrThrow();
      expect(info.kind, FileKind.file);
      expect(info.size, 5);
      expect(info.mtimeMs, greaterThan(0));
    });
  });

  group('MemoryFileSystem.exportSnapshot', () {
    test('exports an empty tree', () {
      final fs = MemoryFileSystem(cwd: '/');
      final snapshot = fs.exportSnapshot();
      expect(snapshot.dirs, isEmpty);
      expect(snapshot.files, isEmpty);
    });

    test('exports the subtree below cwd, deep-first and name-sorted', () async {
      final fs = MemoryFileSystem(cwd: '/work');
      await fs.writeFile('/work/b/2.txt', 'two');
      await fs.writeFile('/work/a.txt', 'a');
      await fs.writeFile('/work/b/1.txt', 'one');
      await fs.createDir('/work/c/empty');
      await fs.writeFile('/elsewhere/outside.txt', 'out');

      final snapshot = fs.exportSnapshot();
      expect(snapshot.dirs, ['/work/b', '/work/c', '/work/c/empty']);
      expect(snapshot.files.keys, [
        '/work/a.txt',
        '/work/b/1.txt',
        '/work/b/2.txt',
      ]);
      expect(snapshot.files.entries.map((e) => utf8.decode(e.value)), [
        'a',
        'one',
        'two',
      ]);
    });

    test(
      'deep-copies file bytes (later writes cannot mutate the export)',
      () async {
        final fs = MemoryFileSystem(cwd: '/');
        // writeBinaryFile stores the caller's buffer BY REFERENCE, so a
        // shallow export would observe this later mutation.
        final bytes = Uint8List.fromList(utf8.encode('before'));
        await fs.writeBinaryFile('/f.bin', bytes);
        final snapshot = fs.exportSnapshot();
        bytes[0] = 'X'.codeUnitAt(0);
        await fs.appendFile('/f.bin', '!');
        expect(utf8.decode(snapshot.files['/f.bin']!), 'before');
      },
    );

    test('export order matches an async listDir walk', () async {
      final fs = MemoryFileSystem(cwd: '/');
      await fs.writeFile('/x/y/z.txt', 'z');
      await fs.writeFile('/x/a.txt', 'a');
      await fs.createDir('/x/empty');

      final walkedDirs = <String>[];
      final walkedFiles = <String>[];
      Future<void> walk(String dir) async {
        for (final entry in (await fs.listDir(dir)).getOrThrow()) {
          if (entry.kind == FileKind.directory) {
            walkedDirs.add(entry.path);
            await walk(entry.path);
          } else {
            walkedFiles.add(entry.path);
          }
        }
      }

      await walk('/');
      final snapshot = fs.exportSnapshot();
      expect(snapshot.dirs, walkedDirs);
      expect(snapshot.files.keys.toList(), walkedFiles);
    });
  });

  group('MemoryExecutionEnv', () {
    test('is an ExecutionEnv with an unavailable shell by default', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile('/tmp/x.txt', 'x');
      expect((await env.readTextFile('/tmp/x.txt')).valueOrNull, 'x');
      final result = await env.exec('echo hi');
      expect(result.errorOrNull?.code, ExecutionErrorCode.shellUnavailable);
    });

    test('accepts a custom shell', () async {
      final env = MemoryExecutionEnv(shell: _FakeShell());
      final result = await env.exec('anything');
      expect(result.getOrThrow().stdout, 'fake');
    });
  });

  group('restoreSnapshotEnvelope', () {
    Future<MemoryExecutionEnv> restoredFrom(
      Map<String, Object?> envelope,
    ) async {
      final env = MemoryExecutionEnv(cwd: '/');
      final isV1 = await restoreSnapshotEnvelope(env, jsonEncode(envelope), 2);
      expect(isV1, envelope['version'] == 1, reason: 'v1-ness of $envelope');
      return env;
    }

    test('replays a current-version envelope into the delegate', () async {
      final env = await restoredFrom({
        'version': 2,
        'dirs': ['/a', '/a/b'],
        'files': [
          {'path': '/a/one.txt', 'data': base64Encode(utf8.encode('one'))},
          {'path': '/a/b/two.txt', 'data': base64Encode(utf8.encode('two'))},
        ],
      });
      expect((await env.readTextFile('/a/one.txt')).valueOrNull, 'one');
      expect((await env.readTextFile('/a/b/two.txt')).valueOrNull, 'two');
      expect(
        (await env.listDir('/a')).valueOrNull!.map((entry) => entry.path),
        containsAll(['/a/b', '/a/one.txt']),
      );
    });

    test('a v1 (sessions-inline) envelope restores and reports isV1', () async {
      final env = await restoredFrom({
        'version': 1,
        'dirs': [],
        'files': [
          {'path': '/session.jsonl', 'data': base64Encode(utf8.encode('chat'))},
        ],
      });
      expect((await env.readTextFile('/session.jsonl')).valueOrNull, 'chat');
    });

    test(
      'unreadable JSON answers null and leaves the tree untouched',
      () async {
        final env = MemoryExecutionEnv(cwd: '/');
        expect(await restoreSnapshotEnvelope(env, '{not json', 2), isNull);
        expect((await env.listDir('/')).valueOrNull, isEmpty);
      },
    );

    test('a non-object JSON document answers null', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      expect(await restoreSnapshotEnvelope(env, jsonEncode(['x']), 2), isNull);
      expect(await restoreSnapshotEnvelope(env, '"envelope"', 2), isNull);
    });

    test('an unhandled newer version answers null (never wipes)', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      final raw = jsonEncode({
        'version': 99,
        'dirs': ['/newer'],
        'files': <Object>[],
      });
      expect(await restoreSnapshotEnvelope(env, raw, 2), isNull);
      expect((await env.exists('/newer')).valueOrNull, isFalse);
    });

    test(
      'a files entry with the wrong shape answers null WITHOUT half-restoring',
      () async {
        // Parse-then-touch ordering: the whole envelope validates before the
        // first createDir, so a corrupt snapshot cannot leave a partial tree.
        final env = MemoryExecutionEnv(cwd: '/');
        final raw = jsonEncode({
          'version': 2,
          'dirs': ['/should-never-exist'],
          'files': [
            {'path': 42, 'data': 'AAA='},
          ],
        });
        expect(await restoreSnapshotEnvelope(env, raw, 2), isNull);
        expect((await env.exists('/should-never-exist')).valueOrNull, isFalse);
      },
    );

    test('missing dirs/files keys answer null (corrupt envelope)', () async {
      final env = MemoryExecutionEnv(cwd: '/');
      expect(
        await restoreSnapshotEnvelope(env, jsonEncode({'version': 2}), 2),
        isNull,
      );
    });
  });

  group('restoreSessionRecords', () {
    // The class-specific key shape stays with each twin (issue #1996); the
    // tests stand in for it with an `s:<path>` prefix.
    String? sessionPathOf(String key) =>
        key.startsWith('s:') ? key.substring(2) : null;

    test(
      'overlays records onto the tree and seeds the eviction key set',
      () async {
        final env = MemoryExecutionEnv(cwd: '/');
        final keys = await restoreSessionRecords(env, {
          's:/sessions/a.jsonl': base64Encode(utf8.encode('alpha')),
          's:/sessions/b.jsonl': base64Encode(utf8.encode('beta')),
        }, sessionPathOf);
        expect(keys, {'s:/sessions/a.jsonl', 's:/sessions/b.jsonl'});
        expect(
          (await env.readTextFile('/sessions/a.jsonl')).valueOrNull,
          'alpha',
        );
        expect(
          (await env.readTextFile('/sessions/b.jsonl')).valueOrNull,
          'beta',
        );
      },
    );

    test(
      'non-session keys are skipped and never enter the eviction set',
      () async {
        final env = MemoryExecutionEnv(cwd: '/');
        final keys = await restoreSessionRecords(env, {
          's:/sessions/a.jsonl': base64Encode(utf8.encode('alpha')),
          'junk-record': base64Encode(utf8.encode('junk')),
        }, sessionPathOf);
        expect(keys, {'s:/sessions/a.jsonl'});
        expect((await env.exists('/junk-record')).valueOrNull, isFalse);
      },
    );

    test(
      'a non-String record value counts the key but writes nothing',
      () async {
        final env = MemoryExecutionEnv(cwd: '/');
        final keys = await restoreSessionRecords(env, {
          's:/sessions/torn.jsonl': 42,
        }, sessionPathOf);
        expect(keys, {'s:/sessions/torn.jsonl'});
        expect((await env.exists('/sessions/torn.jsonl')).valueOrNull, isFalse);
      },
    );

    test(
      'a torn (undecodable) record is skipped without crashing boot',
      () async {
        final env = MemoryExecutionEnv(cwd: '/');
        final keys = await restoreSessionRecords(env, {
          's:/sessions/corrupt.jsonl': '!!not-base64!!',
        }, sessionPathOf);
        expect(keys, {'s:/sessions/corrupt.jsonl'});
        expect(
          (await env.exists('/sessions/corrupt.jsonl')).valueOrNull,
          isFalse,
        );
      },
    );
  });
}

final class _FakeShell implements Shell {
  @override
  Future<Result<ShellExecResult, ExecutionError>> exec(
    String command, {
    ShellExecOptions? options,
  }) async {
    return const Ok(ShellExecResult(stdout: 'fake', stderr: '', exitCode: 0));
  }
}
