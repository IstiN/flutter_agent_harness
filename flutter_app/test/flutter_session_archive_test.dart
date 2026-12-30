// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2864: the manager-level archive surface — `archiveSession` appends
/// the `session_archived` record and hides the row from every normal
/// listing, `restoreSession` flips it back, `listArchivedSessions` is the
/// exact complement, and an unresolvable id never passes silently (the
/// issue #863 delete contract, mirrored).
library;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// A lightweight live service: enough [AgentService] for the manager to
/// treat the slot as live (a non-empty [AgentService.sessionFile] is the
/// live-first archive resolver's trigger). No request ever streams.
AgentService _liveService(ExecutionEnv env) => AgentService(
  agent: Agent(
    model: Model(
      id: 'test-model',
      api: 'test-api',
      provider: 'test',
      baseUrl: 'https://example.com',
      contextWindow: 100000,
      maxTokens: 4096,
    ),
    systemPrompt: 'You are Fa.',
    streamFunction: (model, context, {cancelToken}) =>
        throw UnimplementedError('no request is ever sent'),
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
);

void main() {
  late MemoryExecutionEnv env;
  late FlutterSessionManager manager;
  late JsonlSessionRepo repo;

  setUp(() {
    env = MemoryExecutionEnv();
    manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      includeSharedSessionRoots: false,
    );
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  });

  Future<SessionMetadata> persistNamedSession(String id, String name) async {
    final session = await repo.create(
      JsonlSessionCreateOptions(id: id, cwd: '/work'),
    );
    await session.appendMessage(UserMessage.text('hello'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  test('archiveSession appends the record and hides the row from the '
      'normal listing', () async {
    final metadata = await persistNamedSession(
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaa0001',
      'work',
    );
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      contains(metadata.id),
    );

    await manager.archiveSession(metadata.id);

    final reopened = await repo.open(metadata, windowed: true);
    expect(await reopened.resolveArchived(), isTrue);
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      isNot(contains(metadata.id)),
    );
    expect(
      (await manager.listArchivedSessions()).map((m) => m.id),
      contains(metadata.id),
    );
  });

  test('restoreSession returns the row to the normal listing', () async {
    final metadata = await persistNamedSession(
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaa0002',
      'work',
    );
    await manager.archiveSession(metadata.id);
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      isNot(contains(metadata.id)),
    );

    await manager.restoreSession(metadata.id);

    final reopened = await repo.open(metadata, windowed: true);
    expect(await reopened.resolveArchived(), isFalse);
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      contains(metadata.id),
    );
    expect(await manager.listArchivedSessions(), isEmpty);
  });

  test(
    'archive is idempotent — no second record for an archived session',
    () async {
      final metadata = await persistNamedSession(
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaa0003',
        'work',
      );
      await manager.archiveSession(metadata.id);
      final path = metadata.path;
      final lengthBefore = (await env.readTextFile(path)).valueOrNull!.length;

      await manager.archiveSession(metadata.id);

      expect(
        (await env.readTextFile(path)).valueOrNull!.length,
        lengthBefore,
        reason: 're-archiving an archived session must append nothing',
      );
    },
  );

  test('an unresolvable id throws the named failure (never silent)', () async {
    await expectLater(
      manager.archiveSession('ghost0001-dead'),
      throwsA(isA<SessionArchiveException>()),
    );
    await expectLater(
      manager.restoreSession('ghost0002-dead'),
      throwsA(isA<SessionArchiveException>()),
    );
  });

  test('a live slot resolves through the fresh listing row (gh-2864 '
      'live-first rule)', () async {
    final metadata = await persistNamedSession(
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaa0005',
      'work',
    );
    final service = _liveService(env)..sessionFile = metadata.path;
    manager.addSession(metadata.id, service);

    await manager.archiveSession(metadata.id);

    final reopened = await repo.open(metadata, windowed: true);
    expect(await reopened.resolveArchived(), isTrue);
  });

  test('a live slot with a missing file and no caller row is '
      'unresolvable — the named failure, never silent', () async {
    final service = _liveService(env)..sessionFile = '/sessions/ghost.jsonl';
    manager.addSession('aaaaaaaaaaaaaaaaaaaaaaaaaaaa0006', service);

    await expectLater(
      manager.archiveSession('aaaaaaaaaaaaaaaaaaaaaaaaaaaa0006'),
      throwsA(isA<SessionArchiveException>()),
    );
  });

  test('archive and restore are cross-host visible: the CLI repo sees the '
      'same flag', () async {
    // The app manager and a bare CLI repo share the store — the flag
    // rides the session JSONL (AC6's shape).
    final metadata = await persistNamedSession(
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaa0004',
      'work',
    );
    await manager.archiveSession(metadata.id);
    final cliRepo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    expect(
      (await cliRepo.list()).map((m) => m.id),
      isNot(contains(metadata.id)),
    );
    expect(
      (await cliRepo.listArchived()).map((m) => m.id),
      contains(metadata.id),
    );
    await cliRepo
        .open(await (await cliRepo.listArchived()).single)
        .then((s) => s.appendArchived(false));
    expect(
      (await manager.listPersistedSessions()).map((m) => m.id),
      contains(metadata.id),
    );
  });
}
