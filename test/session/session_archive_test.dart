import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  final ts = DateTime.utc(2026, 1, 2, 3, 4, 5);

  group('SessionArchivedRecord', () {
    test('JSON round trip keeps the archived flag', () {
      final record = SessionArchivedRecord(
        id: 'a1',
        parentId: null,
        timestamp: ts,
        archived: true,
      );
      final restored =
          SessionRecord.fromJson(record.toJson()) as SessionArchivedRecord;
      expect(restored.type, 'session_archived');
      expect(restored.id, 'a1');
      expect(restored.parentId, isNull);
      expect(restored.timestamp.toIso8601String(), ts.toIso8601String());
      expect(restored.archived, isTrue);
    });

    test('restore round trip serializes archived: false', () {
      final record = SessionArchivedRecord(
        id: 'a2',
        parentId: 'a1',
        timestamp: ts,
        archived: false,
      );
      final restored =
          SessionRecord.fromJson(record.toJson()) as SessionArchivedRecord;
      expect(restored.archived, isFalse);
    });
  });

  group('Session archive flag (gh-2864)', () {
    late MemoryFileSystem fs;
    late JsonlSessionRepo repo;

    setUp(() {
      fs = MemoryFileSystem();
      repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
    });

    Future<Session> newSession({String cwd = '/work'}) =>
        repo.create(JsonlSessionCreateOptions(cwd: cwd));

    test('resolveArchived is false when no record was appended', () async {
      final session = await newSession();
      await session.appendMessage(UserMessage.text('hello'));
      expect(await session.resolveArchived(), isFalse);
    });

    test(
      'appendArchived appends exactly one record and resolves true',
      () async {
        final session = await newSession();
        await session.appendMessage(UserMessage.text('hello'));
        await session.appendArchived(true);
        expect(await session.resolveArchived(), isTrue);
        final archived = await session.getEntries().then(
          (entries) => entries.whereType<SessionArchivedRecord>().toList(),
        );
        expect(archived, hasLength(1));
        expect(archived.single.archived, isTrue);
      },
    );

    test('newest record wins on archive → restore → archive toggles', () async {
      final session = await newSession();
      await session.appendArchived(true);
      expect(await session.resolveArchived(), isTrue);
      await session.appendArchived(false);
      expect(await session.resolveArchived(), isFalse);
      await session.appendArchived(true);
      expect(await session.resolveArchived(), isTrue);
    });

    test(
      'rename (session_info) records do not change the archive flag',
      () async {
        final session = await newSession();
        await session.appendSessionName('work');
        await session.appendArchived(true);
        await session.appendSessionName('work-renamed');
        expect(await session.resolveArchived(), isTrue);
        expect(await session.resolveSessionName(), 'work-renamed');
      },
    );

    test('the flag survives a repo round trip (reopen)', () async {
      final session = await newSession();
      await session.appendMessage(UserMessage.text('hello'));
      await session.appendSessionName('work');
      await session.appendArchived(true);
      final metadata = await session.getMetadata();
      final reopened = await repo.open(metadata);
      expect(await reopened.resolveArchived(), isTrue);
    });
  });

  group('Session archive quick probes and repo filtering (gh-2864)', () {
    late MemoryFileSystem fs;
    late JsonlSessionRepo repo;

    setUp(() {
      fs = MemoryFileSystem();
      repo = JsonlSessionRepo(fs: fs, sessionsRoot: '/sessions');
    });

    Future<Session> newSession({String cwd = '/work'}) =>
        repo.create(JsonlSessionCreateOptions(cwd: cwd));

    test('chunk reader probe finds the newest archive record', () async {
      final session = await newSession();
      await session.appendArchived(true);
      await session.appendArchived(false);
      final metadata = await session.getMetadata();
      final reader = SessionChunkReader(fs: fs, path: metadata.path);
      final record = await reader.readNewestSessionArchived();
      expect(record, isNotNull);
      expect(record!.archived, isFalse);
    });

    test(
      'sessionArchivedQuick resolves across rotated segments newest-first',
      () async {
        // Records (including the archive flag) rotated into `.part-0001`
        // while the primary reseeded header-only: the chain is the session
        // (gh-1077), so the probe must search the segments newest-first.
        final session = await newSession();
        await session.appendMessage(UserMessage.text('hello'));
        await session.appendArchived(true);
        final metadata = await session.getMetadata();
        final content = (await fs.readTextFile(metadata.path)).valueOrNull!;
        final header = content.trim().split('\n').first;
        await fs.writeFile('${metadata.path}.part-0001', content);
        await fs.writeFile(metadata.path, '$header\n');

        expect(await repo.sessionArchivedQuick(metadata), isTrue);
      },
    );

    test(
      'sessionArchivedQuick is false for a session with no record',
      () async {
        final session = await newSession();
        final metadata = await session.getMetadata();
        expect(await repo.sessionArchivedQuick(metadata), isFalse);
      },
    );

    test(
      'list() excludes archived sessions; listArchived() returns only them',
      () async {
        final active = await newSession();
        final activeId = (await active.getMetadata()).id;
        final hidden = await newSession();
        await hidden.appendArchived(true);
        final hiddenId = (await hidden.getMetadata()).id;
        final restored = await newSession();
        await restored.appendArchived(true);
        await restored.appendArchived(false);
        final restoredId = (await restored.getMetadata()).id;

        final listed = await repo.list();
        expect(
          listed.map((m) => m.id),
          unorderedEquals([activeId, restoredId]),
        );
        final archived = await repo.listArchived();
        expect(archived.map((m) => m.id), [hiddenId]);
      },
    );

    test('the archived filter survives the persisted listing index', () async {
      final archived = await newSession();
      final archivedId = (await archived.getMetadata()).id;
      await archived.appendArchived(true);
      // Warm the index (write) then re-list through it (read path).
      await repo.listArchived();
      final again = await repo.list();
      expect(again.where((m) => m.id == archivedId), isEmpty);
      expect((await repo.listArchived()).single.id, archivedId);
    });

    test(
      'cleanupEmptySessions keeps a header-only archived session past the grace',
      () async {
        // An archived session is deliberate state, like a named one —
        // the litter sweep must never trash it (AC7).
        final archived = await newSession();
        await archived.appendArchived(true);
        final metadata = await archived.getMetadata();
        fs.setMtime(
          metadata.path,
          DateTime.now()
              .subtract(const Duration(minutes: 30))
              .millisecondsSinceEpoch,
        );

        final removed = await repo.cleanupEmptySessions(
          olderThan: const Duration(minutes: 10),
        );

        expect(removed, 0);
        expect((await fs.exists(metadata.path)).valueOrNull, isTrue);
      },
    );
  });
}
