import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/ui/chats/local_chat_list_adapter.dart';
import 'package:fa/ui/widgets/wide_layout_shell_session_actions.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'create writes canonical JSONL and local overlay, then cold reopens',
    () async {
      final env = MemoryExecutionEnv();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        const JsonlSessionCreateOptions(id: 'shared', cwd: '/work'),
      );
      final names = SessionNamesStore.inMemory();

      await persistSessionTitle(
        session: session,
        names: names,
        sessionId: 'shared',
        title: '  Charlie fresh  ',
      );

      expect(names.titleFor('shared'), 'Charlie fresh');
      final metadata = (await repo.list()).single;
      final reopened = await JsonlSessionRepo(
        fs: env,
        sessionsRoot: '/sessions',
      ).open(metadata);
      expect(await reopened.resolveSessionName(), 'Charlie fresh');
    },
  );

  test(
    'another client without the local overlay reads the JSONL title',
    () async {
      final env = MemoryExecutionEnv();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        const JsonlSessionCreateOptions(id: 'remote', cwd: '/work'),
      );
      await session.appendMessage(UserMessage.text('hello'));
      await persistSessionTitle(
        session: session,
        names: SessionNamesStore.inMemory({'remote': 'local only'}),
        sessionId: 'remote',
        title: 'Shared title',
      );

      final manager = FlutterSessionManager(
        env: env,
        sessionsRoot: '/sessions',
        includeSharedSessionRoots: false,
      );
      final adapter = LocalChatListAdapter(
        manager: manager,
        namesStore: SessionNamesStore.inMemory(),
        titleBuilder: (id, createdAt, isSubagent) => 'derived fallback',
      );
      await adapter.load();
      await adapter.warmVisible(const ['remote']);
      final entries = await adapter.load();

      expect(entries.single.title, 'Shared title');
    },
  );

  test(
    'rename uses the newest JSONL record and clear removes both titles',
    () async {
      final env = MemoryExecutionEnv();
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        const JsonlSessionCreateOptions(id: 'renamed', cwd: '/work'),
      );
      final names = SessionNamesStore.inMemory();

      await persistSessionTitle(
        session: session,
        names: names,
        sessionId: 'renamed',
        title: 'First',
      );
      await session.appendMessage(UserMessage.text('later activity'));
      await persistSessionTitle(
        session: session,
        names: names,
        sessionId: 'renamed',
        title: 'Second\nname',
      );

      final metadata = (await repo.list()).single;
      final reopened = await repo.open(metadata);
      expect(await reopened.resolveSessionName(), 'Second name');
      expect(names.titleFor('renamed'), 'Second name');

      await persistSessionTitle(
        session: reopened,
        names: names,
        sessionId: 'renamed',
        title: '   ',
      );
      expect(await reopened.resolveSessionName(), isNull);
      expect(names.titleFor('renamed'), isNull);
    },
  );
}
