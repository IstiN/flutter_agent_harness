import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/session_archive_command.dart';
import 'package:flutter_agent_harness/src/cli/session_tree.dart';
import 'package:test/test.dart';

/// Collects (write, writeln) output like the real [CliIO] pair.
final class _CapturedIo {
  final StringBuffer _buffer = StringBuffer();
  void write(String text) => _buffer.write(text);
  void writeln(String text) => _buffer.writeln(text);
  String get text => _buffer.toString();
}

void main() {
  late MemoryFileSystem fs;
  late JsonlSessionRepo repo;
  late _CapturedIo io;

  setUp(() {
    fs = MemoryFileSystem();
    repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
    io = _CapturedIo();
  });

  Future<SessionMetadata> newNamedSession(String name) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('hello'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  group('fa session archive/unarchive (gh-2864 AC5)', () {
    test('archive <name> appends the record and reports the session', () async {
      final metadata = await newNamedSession('work');
      final code = await runSessionArchiveCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        target: 'work',
        archived: true,
      );
      expect(code, 0);
      expect(io.text, contains("archived session 'work'"));
      // The flag is on disk and hides the session from the default list.
      final reopened = await repo.open(metadata);
      expect(await reopened.resolveArchived(), isTrue);
      expect(
        (await repo.list()).map((m) => m.id),
        isNot(contains(metadata.id)),
      );
      expect((await repo.listArchived()).single.id, metadata.id);
    });

    test('unarchive <name> restores the session to the default list', () async {
      final metadata = await newNamedSession('work');
      final session = await repo.open(metadata);
      await session.appendArchived(true);

      final code = await runSessionArchiveCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        target: 'work',
        archived: false,
      );
      expect(code, 0);
      expect(io.text, contains("restored session 'work'"));
      expect((await repo.list()).single.id, metadata.id);
      expect(await repo.listArchived(), isEmpty);
    });

    test('archive resolves by exact id too', () async {
      final metadata = await newNamedSession('work');
      final code = await runSessionArchiveCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        target: metadata.id,
        archived: true,
      );
      expect(code, 0);
      expect((await repo.listArchived()).single.id, metadata.id);
    });

    test('an unknown target fails with exit 1 and a hint', () async {
      await newNamedSession('work');
      final code = await runSessionArchiveCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        target: 'nope',
        archived: true,
      );
      expect(code, 1);
      expect(io.text, contains("no session named 'nope'"));
    });

    test(
      'archiving an already-archived session reports it, idempotent',
      () async {
        final metadata = await newNamedSession('work');
        final session = await repo.open(metadata);
        await session.appendArchived(true);
        final code = await runSessionArchiveCliCommand(
          write: io.write,
          writeln: io.writeln,
          env: fs,
          sessionRoot: '/sessions',
          target: 'work',
          archived: true,
        );
        expect(code, 0);
        expect(io.text, contains("already archived 'work'"));
        final reopened = await repo.open(metadata);
        final entries = await reopened.getEntries().then(
          (e) => e.whereType<SessionArchivedRecord>().toList(),
        );
        expect(entries, hasLength(1));
      },
    );

    test('an ambiguous name refuses without archiving anything', () async {
      final a = await newNamedSession('dup');
      final b = await newNamedSession('dup');
      final code = await runSessionArchiveCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        target: 'dup',
        archived: true,
      );
      expect(code, 1);
      expect(io.text, contains("ambiguous name 'dup'"));
      expect((await repo.listArchived()), isEmpty);
      expect((await repo.list()).length, 2);
    });
  });

  group('fa session list --archived (gh-2864 AC5)', () {
    test('text mode lists only archived sessions', () async {
      final active = await newNamedSession('active');
      final archived = await newNamedSession('archived-me');
      final session = await repo.open(archived);
      await session.appendArchived(true);

      final code = await runSessionListCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        cwd: '/work',
        json: false,
        flat: false,
        archived: true,
      );
      expect(code, 0);
      expect(io.text, contains('archived-me'));
      expect(io.text, isNot(contains('active-me')));
      expect(io.text, isNot(contains(active.id)));
    });

    test('default (no --archived) keeps legacy rows byte-compatible', () async {
      final archived = await newNamedSession('gone');
      final session = await repo.open(archived);
      await session.appendArchived(true);

      final code = await runSessionListCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        cwd: '/work',
        json: false,
        flat: false,
      );
      expect(code, 0);
      expect(io.text, isNot(contains('gone')));
    });

    test('--json adds the additive archived field', () async {
      final archived = await newNamedSession('gone');
      final session = await repo.open(archived);
      await session.appendArchived(true);

      final code = await runSessionListCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        cwd: '/work',
        json: true,
        flat: false,
        archived: true,
      );
      expect(code, 0);
      final row =
          jsonDecode(io.text.trim().split('\n').single) as Map<String, Object?>;
      expect(row['archived'], isTrue);
      expect(row['name'], 'gone');
    });

    test('--json default rows carry archived: false (additive)', () async {
      await newNamedSession('active');
      final code = await runSessionListCliCommand(
        write: io.write,
        writeln: io.writeln,
        env: fs,
        sessionRoot: '/sessions',
        cwd: '/work',
        json: true,
        flat: false,
      );
      expect(code, 0);
      final row =
          jsonDecode(io.text.trim().split('\n').single) as Map<String, Object?>;
      expect(row['archived'], isFalse);
    });
  });
}
