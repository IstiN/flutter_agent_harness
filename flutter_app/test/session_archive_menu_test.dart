// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2864 AC3: the shared 3-dot session menu gains Archive — present on
/// normal rows, disabled with the explained reason on hosted-listing rows
/// (E6, the issue #863 capability rule) — and choosing it appends the
/// `session_archived` record, removes the row from the normal list and
/// does not strand the shell (E1/E2: the manager's close fallback or the
/// mint belt activates another session).
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/sidebar_sessions_list.dart';
import 'package:flutter/material.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

StreamFunction _singleTextResponse(String text) {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final message = AssistantMessage(
      content: [TextContent(text: text)],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.now(),
    );
    stream.push(DoneEvent(reason: StopReason.stop, message: message));
    stream.end();
    return stream;
  };
}

AgentService _fakeService(ExecutionEnv env) => AgentService(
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
    streamFunction: _singleTextResponse('ok'),
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
);

/// A hosted relay service (extension panel / relay shell): [liveSessionId]
/// non-null flips the manager onto hosted semantics — the menu's archive
/// entry gates on it exactly like delete (issue #863 review round 2).
final class _HostedFakeService extends AgentService {
  _HostedFakeService({required super.env})
    : super(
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
          streamFunction: _singleTextResponse('ok'),
          toolRegistry: ToolRegistry(const []),
        ),
        sessionsRoot: '/sessions',
        config: AgentConfig(
          providerKind: 'test',
          modelId: 'test-model',
          baseUrl: 'https://example.com',
          apiKey: '',
        ),
      );

  @override
  String? get liveSessionId => 'sw-live-1';

  @override
  Future<List<SessionMetadata>> listSessions() async => const [];
}

/// The sidebar harness: the same reloading host the delete/menu tests use.
class _ReloadingHost extends StatefulWidget {
  const _ReloadingHost({
    required this.manager,
    required this.initial,
    this.names = const {},
  });

  final FlutterSessionManager manager;
  final List<SessionMetadata> initial;
  final Map<String, String> names;

  @override
  State<_ReloadingHost> createState() => _ReloadingHostState();
}

class _ReloadingHostState extends State<_ReloadingHost> {
  late List<SessionMetadata> _persisted = widget.initial;

  @override
  void initState() {
    super.initState();
    widget.manager.addListener(_reload);
  }

  Future<void> _reload() async {
    final all = await widget.manager.listPersistedSessions();
    if (mounted) setState(() => _persisted = all);
  }

  @override
  void dispose() {
    widget.manager.removeListener(_reload);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: buildFahTheme(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SidebarSessionsList(
          manager: widget.manager,
          sessionNamesStore: SessionNamesStore.inMemory(widget.names),
          persistedSessions: _persisted,
          sessionInfoNames: widget.names,
        ),
      ),
    );
  }
}

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });

  late MemoryExecutionEnv env;
  late FlutterSessionManager manager;
  late JsonlSessionRepo repo;

  setUp(() {
    env = MemoryExecutionEnv();
    // parseExecutor: null keeps record parsing inline: background-isolate
    // spawns never complete under testWidgets' fake async.
    repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    manager = FlutterSessionManager(
      env: env,
      sessionsRoot: '/sessions',
      repo: repo,
    );
  });

  Future<SessionMetadata> persistNamedSession(String name) async {
    final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
    await session.appendMessage(UserMessage.text('hello'));
    await session.appendSessionName(name);
    return session.getMetadata();
  }

  Future<void> openMenuFor(WidgetTester tester, String title) async {
    // The 3-dot anchor INSIDE the tile carrying [title] (global indices
    // do not align across tree rows and other icons).
    final tile = find.byWidgetPredicate(
      (w) => w is SessionTile && w.title == title,
    );
    if (tile.evaluate().isEmpty) {
      fail('no session tile titled $title');
    }
    await tester.tap(
      find.descendant(of: tile, matching: find.byIcon(Icons.more_horiz)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('the menu shows Archive; choosing it archives and reloads',
      (tester) async {
    final metadata = await persistNamedSession('work');
    await tester.pumpWidget(_ReloadingHost(
      manager: manager,
      initial: await repo.list(),
      names: {metadata.id: 'work'},
    ));
    await tester.pumpAndSettle();

    await openMenuFor(tester, 'work');
    expect(find.text('Archive'), findsOneWidget);
    expect(find.text('Delete'), findsOneWidget);

    await tester.tap(find.text('Archive'));
    await tester.pumpAndSettle();

    // The archive chain runs real async IO under the fake-async frames:
    // poll it to completion before asserting the disk state.
    var archived = false;
    await tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        final reopened = await repo.open(metadata, windowed: true);
        if (await reopened.resolveArchived()) {
          archived = true;
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    expect(archived, isTrue);
    await tester.pumpAndSettle();
    // The reloading host re-listed: the row is gone from the normal list.
    expect(find.text('work'), findsNothing);
    expect(
      (await manager.listArchivedSessions()).map((m) => m.id),
      contains(metadata.id),
    );
  });

  testWidgets('hosted-listing rows gate Archive with the reason (E6)',
      (tester) async {
    final hosted = _HostedFakeService(env: env);
    manager.addSession('sw-live-1', hosted); // flips the manager hosted
    await tester.pumpWidget(_ReloadingHost(
      manager: manager,
      initial: const [],
      names: const {'sw-live-1': 'Hosted session'},
    ));
    await tester.pumpAndSettle();

    await openMenuFor(tester, 'Hosted session');
    // Hosted rows gate the entry: the value is null (a pick is a no-op)
    // and the label explains why — the delete rule (issue #863).
    expect(find.textContaining('Archive unavailable'), findsOneWidget);
    final item = tester.widget<PopupMenuItem<String>>(
      find.ancestor(
        of: find.textContaining('Archive unavailable'),
        matching: find.byType(PopupMenuItem<String>),
      ).first,
    );
    expect(item.enabled, isFalse);
  });
}
