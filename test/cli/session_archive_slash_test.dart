import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// Interactive gh-2864 archive surface: `/archive-session`,
/// `/unarchive-session`, `/archived-sessions`, the `/session <archived>`
/// refusal with the restore hint, and the boot `--session <archived>`
/// refusal (AC2/AC5/E8: an archived session is never silently re-created
/// or re-opened).
void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
  });

  tearDown(() => io.close());

  AgentCli cliFor(StreamFunction streamFunction, {String? sessionName}) {
    return AgentCli(
      config: AgentCliConfig(
        model: testModel,
        apiKey: '[REDACTED:Sensitive-Value]',
        env: env,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        sessionName: sessionName,
      ),
      io: io,
      streamFunction: streamFunction,
    );
  }

  JsonlSessionRepo repoFor() =>
      JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');

  test(
    '/archive-session archives the active session and switches away',
    () async {
      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = cliFor(fake.call);
      final run = cli.run();
      io.sendLine('/session-new work');
      await io.out.waitUntilContains("created session 'work'");

      io.sendLine('/archive-session');
      await io.out.waitUntilContains("archived session 'work'");
      // E1/E2: the shell is not stranded — a fresh active session exists.
      await io.out.waitUntilContains('new session started');

      final before = io.out.toString().length;
      io.sendLine('/sessions');
      await io.out.waitUntilContains('sessions:');
      // Scope to the listing itself: the banner and folder tags legitimately
      // contain the cwd 'work'; a listed session would render `) work `.
      final listing = io.out.toString().substring(before);
      expect(RegExp(r'\) work ').hasMatch(listing), isFalse);
      io.sendLine('/exit');
      await run;

      final sessions = await repoFor().listArchived();
      expect(sessions, hasLength(1));
      final archived = await repoFor().open(sessions.single, windowed: true);
      expect(await archived.resolveArchived(), isTrue);
      expect(await archived.resolveSessionName(), 'work');
    },
  );

  test(
    'UT-ARCHIVE-RETENTION: /archive-session on an EMPTY active session '
    'keeps the file — the switch-away litter cleanup never trashes it',
    () async {
      // A persisted anchor so the post-archive switch has a target — the
      // repro shape the review pinned: switch → deleteSessionIfEmpty on
      // the just-archived empty session.
      final repo = repoFor();
      final seed = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
      );
      await seed.appendSessionName('anchor');
      await seed.appendMessage(UserMessage.text('anchor turn'));

      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = cliFor(fake.call);
      final run = cli.run();
      // A fresh EMPTY homegrown session: no name, nothing persisted.
      io.sendLine('/reset');
      await io.out.waitUntilContains('new session started');

      io.sendLine('/archive-session');
      await io.out.waitUntilContains('archived session');
      await io.out.waitUntilContains('new session started');
      io.sendLine('/exit');
      await run;

      // The archived row survives with its file: the reversible hide
      // must not become an accidental delete (AC7/E10).
      final archived = await repo.listArchived();
      expect(archived, hasLength(1));
      final reopened = await repo.open(archived.single, windowed: true);
      expect(await reopened.resolveArchived(), isTrue);
      expect((await env.listDir('/sessions')).valueOrNull, isNotEmpty);
    },
  );

  test('/archived-sessions lists it; /unarchive-session restores it', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final cli = cliFor(fake.call);
    final run = cli.run();
    io.sendLine('/session-new work');
    await io.out.waitUntilContains("created session 'work'");
    io.sendLine('/archive-session');
    await io.out.waitUntilContains("archived session 'work'");
    await io.out.waitUntilContains('new session started');

    io.sendLine('/archived-sessions');
    await io.out.waitUntilContains('archived sessions:');
    expect(io.out.toString(), contains('work'));
    expect(io.out.toString(), contains('/unarchive-session'));

    io.sendLine('/unarchive-session work');
    await io.out.waitUntilContains("restored session 'work'");

    io.sendLine('/archived-sessions');
    await io.out.waitUntilContains('no archived sessions');
    io.sendLine('/exit');
    await run;

    final listed = await repoFor().list();
    expect(listed, hasLength(1));
    final restored = await repoFor().open(listed.single, windowed: true);
    expect(await restored.resolveArchived(), isFalse);
    expect(await restored.resolveSessionName(), 'work');
  });

  test(
    '/archive-session <name> archives a non-active session by name',
    () async {
      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = cliFor(fake.call);
      final run = cli.run();
      io.sendLine('/session-new other');
      await io.out.waitUntilContains("created session 'other'");
      // Seed a named sibling directly in the store.
      final repo = repoFor();
      final target = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
      await target.appendMessage(UserMessage.text('hello'));
      await target.appendSessionName('sibling');

      io.sendLine('/archive-session sibling');
      await io.out.waitUntilContains("archived session 'sibling'");
      // The active session was NOT the target — it stays active.
      io.sendLine('/session');
      await io.out.waitUntilContains('session: other');
      io.sendLine('/exit');
      await run;
      expect(
        (await repo.listArchived()).single.id,
        (await target.getMetadata()).id,
      );
    },
  );

  test(
    '/session <archived> refuses with the restore hint, creates nothing',
    () async {
      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = cliFor(fake.call);
      final run = cli.run();
      io.sendLine('/session-new work');
      await io.out.waitUntilContains("created session 'work'");
      io.sendLine('/archive-session');
      await io.out.waitUntilContains("archived session 'work'");
      await io.out.waitUntilContains('new session started');

      final before = io.out.toString().length;
      io.sendLine('/session work');
      await io.out.waitUntilContains('is archived');
      final response = io.out.toString().substring(before);
      expect(response, contains('/unarchive-session work'));
      expect(response, isNot(contains("created session 'work'")));
      io.sendLine('/exit');
      await run;
    },
  );

  test(
    'boot --session <archived> refuses with the hint and boots unnamed',
    () async {
      // Seed an archived session named 'gone' directly in the store.
      final repo = repoFor();
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work'),
      );
      await session.appendMessage(UserMessage.text('hello'));
      await session.appendSessionName('gone');
      await session.appendArchived(true);

      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = cliFor(fake.call, sessionName: 'gone');
      final run = cli.run();
      await io.out.waitUntilContains('is archived');
      expect(io.out.toString(), contains('/unarchive-session gone'));
      io.sendLine('/exit');
      await run;
      // No duplicate named session was minted: the store still holds only
      // the archived one (E8 — never silently duplicate the name).
      final active = await repo.list();
      expect(active.where((m) => m.cwd == '/work'), isEmpty);
    },
  );

  test('/unarchive-session without a name prints usage', () async {
    final fake = FakeStreamFunction([textTurn('ok')]);
    final cli = cliFor(fake.call);
    final run = cli.run();
    io.sendLine('/unarchive-session');
    await io.out.waitUntilContains('usage: /unarchive-session <name>');
    io.sendLine('/exit');
    await run;
  });
}
