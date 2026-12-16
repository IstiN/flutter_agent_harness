// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa/ui/screens/settings.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

StreamFunction _response(String text) => (model, context, {cancelToken}) {
  final stream = AssistantMessageEventStream();
  stream.push(
    DoneEvent(
      reason: StopReason.stop,
      message: AssistantMessage(
        content: [TextContent(text: text)],
        api: model.api,
        provider: model.provider,
        model: model.id,
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.now(),
      ),
    ),
  );
  stream.end();
  return stream;
};

AgentService _service(ExecutionEnv env, [TrajectorySettingsStore? store]) =>
    AgentService(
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
        streamFunction: _response('ok'),
        toolRegistry: ToolRegistry(const []),
        emptyHiccupBaseDelay: Duration.zero,
      ),
      env: env,
      sessionsRoot: '/sessions',
      trajectorySettingsStore: store,
      watchExternalSessions: false,
    );

Future<List<SessionRecord>> _entries(
  MemoryExecutionEnv env,
  String sessionId,
) async {
  final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
  final session = await repo.open(
    (await repo.list()).singleWhere((entry) => entry.id == sessionId),
  );
  return session.getEntries();
}

Iterable<CustomRecord> _captureRecords(List<SessionRecord> entries) =>
    entries.whereType<CustomRecord>().where(
      (record) => const {
        'model_request_summary',
        'trajectory_prompt_blob',
        'trajectory_manifest_blob',
        'trajectory_wire_dump',
      }.contains(record.customType),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'persistent override wins over either product default and keeps data',
    () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/.fah/trajectories/existing/requests/old.json',
        'keep-me',
      );
      final store = TrajectorySettingsStore(env, defaultEnabled: false);
      expect(store.enabled, isFalse);
      expect(store.userOverride, isNull);

      await store.setEnabled(true);
      final optedIn = TrajectorySettingsStore(env, defaultEnabled: false);
      await optedIn.load();
      expect(optedIn.enabled, isTrue);
      expect(optedIn.userOverride, isTrue);

      await optedIn.setEnabled(false);
      final optedOut = TrajectorySettingsStore(env, defaultEnabled: true);
      await optedOut.load();
      expect(optedOut.enabled, isFalse);
      expect(optedOut.userOverride, isFalse);
      expect(
        (await env.readTextFile(
          '${env.cwd}/.fah/trajectories/existing/requests/old.json',
        )).valueOrNull,
        'keep-me',
      );
    },
  );

  test('product-default OFF captures nothing until the user opts in', () async {
    final env = MemoryExecutionEnv();
    final store = TrajectorySettingsStore(env, defaultEnabled: false);
    final service = _service(env, store);
    addTearDown(service.dispose);
    await service.initialize();

    await service.sendText('first');
    await service.waitForIdle();
    final sessionId = service.currentSessionId!;
    var entries = await _entries(env, sessionId);
    expect(_captureRecords(entries), isEmpty);
    expect(service.trajectoryFeed.latest.records, isEmpty);
    expect(service.requestBlobStoreFor(), isNull);
    expect((await env.listDir('.fah/trajectories')).isErr, isTrue);
    // Ordinary transcript persistence is NOT trajectory capture.
    expect(
      entries.whereType<MessageRecord>().map((record) => record.message.role),
      ['user', 'assistant'],
    );

    await store.setEnabled(true);
    await pumpEventQueue();
    await service.sendText('second');
    await service.waitForIdle();
    entries = await _entries(env, sessionId);
    expect(
      _captureRecords(
        entries,
      ).where((record) => record.customType == 'model_request_summary'),
      hasLength(1),
    );
    expect(service.trajectoryFeed.latest.records, isNotEmpty);
  });

  test(
    'stock ON, then OFF stops new capture without deleting old capture',
    () async {
      final env = MemoryExecutionEnv();
      final store = TrajectorySettingsStore(env);
      final service = _service(env, store);
      addTearDown(service.dispose);
      expect(service.trajectoryEnabled, isTrue);
      await service.initialize();

      await service.sendText('first');
      await service.waitForIdle();
      final sessionId = service.currentSessionId!;
      var entries = await _entries(env, sessionId);
      final firstSummary = _captureRecords(
        entries,
      ).singleWhere((record) => record.customType == 'model_request_summary');
      final spillFile = (firstSummary.data! as Map)['spillFile'] as String;
      final blobs = TrajectoryRequestBlobStore(
        env: env,
        sessionId: () => sessionId,
      );
      expect(await blobs.readDetail(spillFile), isNotNull);
      expect(service.trajectoryFeed.latest.records, isNotEmpty);

      await store.setEnabled(false);
      expect(service.trajectoryEnabled, isFalse);
      expect(service.trajectoryFeed.latest.records, isEmpty);
      await service.sendText('second');
      await service.waitForIdle();
      entries = await _entries(env, sessionId);
      expect(
        _captureRecords(
          entries,
        ).where((record) => record.customType == 'model_request_summary'),
        hasLength(1),
      );
      expect(
        entries.whereType<MessageRecord>().map((record) => record.message.role),
        ['user', 'assistant', 'user', 'assistant'],
      );
      // Existing request blobs remain readable after opt-out.
      expect(await blobs.readDetail(spillFile), isNotNull);

      await store.setEnabled(true);
      await pumpEventQueue();
      expect(service.trajectoryFeed.latest.records, isNotEmpty);
      await service.sendText('third');
      await service.waitForIdle();
      entries = await _entries(env, sessionId);
      expect(
        _captureRecords(
          entries,
        ).where((record) => record.customType == 'model_request_summary'),
        hasLength(2),
      );
    },
  );

  testWidgets('Settings toggle updates service capture and trajectory icon', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final store = TrajectorySettingsStore(env, defaultEnabled: false);
    final service = _service(env);
    addTearDown(service.dispose);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('fake-session', service);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFahTheme(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: TrajectorySettingsScope(
          store: store,
          child: Scaffold(
            body: Column(
              children: [
                const TrajectorySettingsSection(),
                Expanded(child: ChatScreen(manager: manager)),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<SettingsSwitchRow>(find.byType(SettingsSwitchRow)).value,
      isFalse,
    );
    expect(service.trajectoryEnabled, isFalse);
    expect(find.byTooltip('Trajectory'), findsNothing);

    await tester.tap(find.byType(SettingsSwitchRow));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(store.enabled, isTrue);
    expect(service.trajectoryEnabled, isTrue);
    expect(find.byTooltip('Trajectory'), findsOneWidget);

    await tester.tap(find.byType(SettingsSwitchRow));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pumpAndSettle();
    expect(store.enabled, isFalse);
    expect(service.trajectoryEnabled, isFalse);
    expect(find.byTooltip('Trajectory'), findsNothing);
  });

  testWidgets('stock ChatScreen keeps the trajectory icon by default', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final service = _service(env);
    addTearDown(service.dispose);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('fake-session', service);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFahTheme(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatScreen(manager: manager),
      ),
    );
    await tester.pumpAndSettle();

    expect(service.trajectoryEnabled, isTrue);
    expect(find.byTooltip('Trajectory'), findsOneWidget);
  });
}
