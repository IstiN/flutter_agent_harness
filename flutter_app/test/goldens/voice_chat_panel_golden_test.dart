// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
/// Goldens for the native Voice Chat panel: its Teams/Zoom-style call
/// surface with roster, and the SAME presented-app chrome as every other app
/// (minimize / full / pin / close / overflow header band).
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fa/apps/apps_store.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/apps/messenger_app_panel.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/local_chat_list_adapter.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa/voice/voice_chat_panel.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/wide_layout_shell_voice_route.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:fa_ui/fa_ui.dart'
    show FaVisualDirection, buildFaTheme, debugFaGlassAlwaysFake;
import 'package:flutter/material.dart' show Brightness, Icons, Locale, SizedBox;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'golden_test_helper.dart';

final class _FakeAsr implements AsrApi {
  @override
  Future<bool> get isAvailable async => true;
  @override
  Future<bool> requestAccess() async => true;
  @override
  Future<void> startRecording() async {}
  @override
  Future<AsrRecording> stopRecording() async =>
      (path: '/tmp/u.wav', durationMs: 1000, sampleRate: 16000);
  @override
  Future<Uint8List> readRecording(String path) async =>
      Uint8List.fromList([1, 2, 3]);
}

final class _FakeSink implements VoiceAudioSink {
  @override
  Future<void> play(Uint8List pcm16) async {}
  @override
  Future<void> clear() async {}
}

final class _FakeStt implements VoiceSttClient {
  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) async => 'привет как дела';
}

final class _FakeTts implements VoiceTtsClient {
  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) async* {}
}

final class _FakeChat implements VoiceChatBridge {
  final deltas = StreamController<String>.broadcast();
  @override
  Stream<String> get assistantTextDeltas => deltas.stream;
  @override
  Stream<void> get assistantTurnCompletes => const Stream<void>.empty();
  @override
  void steerUserText(String text) {}
}

AgentService _service(
  ExecutionEnv env,
  fa_ui.MediaModelsStore store,
  String id,
) => AgentService(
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
    streamFunction: (model, context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      final message = AssistantMessage(
        content: [TextContent(text: 'ok')],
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
    },
    toolRegistry: ToolRegistry(const []),
  ),
  env: env,
  sessionsRoot: '/sessions',
  mediaModelsStore: store,
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
)..sessionId = id;

typedef _VoiceTeam = ({
  VoiceAgentsHub hub,
  FlutterSessionManager manager,
  AgentService agentA,
  VoiceLiveService liveA,
});

Future<_VoiceTeam> _pumpPanel(WidgetTester tester) async {
  final env = MemoryExecutionEnv();
  final storeA = fa_ui.MediaModelsStore.inMemory();
  await storeA.setOverride(
    fa_ui.MediaSlot.audioTts,
    const fa_ui.MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://example.com/v1',
      modelId: 'kokoro-82m',
      voice: 'af_heart',
      voiceSpeed: 1.0,
    ),
  );
  final storeB = fa_ui.MediaModelsStore.inMemory();
  await storeB.setOverride(
    fa_ui.MediaSlot.audioTts,
    const fa_ui.MediaSlotOverride(
      providerKind: 'openai-completions',
      baseUrl: 'https://example.com/v1',
      modelId: 'kokoro-82m',
      voice: 'am_adam',
      voiceSpeed: 1.2,
    ),
  );
  final agentA = _service(env, storeA, 'sess-a');
  final agentB = _service(env, storeB, 'sess-b');
  final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
    ..addSession('sess-a', agentA)
    ..addSession('sess-b', agentB);
  final hub = VoiceAgentsHub();
  final asr = _FakeAsr();
  final liveA = VoiceLiveService(
    service: agentA,
    asr: asr,
    stt: _FakeStt(),
    tts: _FakeTts(),
    sink: _FakeSink(),
    chat: _FakeChat(),
  );
  final liveB = VoiceLiveService(
    service: agentB,
    asr: asr,
    stt: _FakeStt(),
    tts: _FakeTts(),
    sink: _FakeSink(),
    chat: _FakeChat(),
  );
  addTearDown(hub.detach);
  addTearDown(agentA.dispose);
  addTearDown(agentB.dispose);
  addTearDown(liveA.dispose);
  addTearDown(liveB.dispose);
  hub.register(
    sessionId: 'sess-a',
    title: 'Product planning',
    service: liveA,
    agentService: agentA,
  );
  hub.register(
    sessionId: 'sess-b',
    title: 'VoiceBox demo',
    service: liveB,
    agentService: agentB,
  );
  return (hub: hub, manager: manager, agentA: agentA, liveA: liveA);
}

void main() {
  setUpAll(ensureGoldenFonts);
  setUp(() => debugFaGlassAlwaysFake = true);
  tearDown(() => debugFaGlassAlwaysFake = false);

  testWidgets('voice chat panel — teams-style call surface with roster', (
    tester,
  ) async {
    final team = await _pumpPanel(tester);
    await tester.runAsync(() => team.liveA.start());
    await pumpGolden(
      tester,
      SizedBox(
        width: 640,
        height: 560,
        child: VoiceChatPanelView(hub: team.hub),
      ),
      size: goldenSizeWide,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await tester.runAsync(() => team.liveA.stop());
    await expectGolden(tester, 'voice_chat_panel');
  });

  testWidgets('voice chat app chrome — shared presented-app header 1:1', (
    tester,
  ) async {
    final team = await _pumpPanel(tester);
    await tester.runAsync(() => team.liveA.start());
    final app = JsAppInfo(
      id: voiceChatPanelAppId,
      name: 'Voice Chat',
      description: 'Voice agents for every main session',
      icon: '🎙️',
      declaredPermissions: AppPermissions.fromJson(const {}),
    );
    final presentation = MessengerAppPresentation(
      app: app,
      service: team.agentA,
      appService: team.agentA,
      permissionsStore: AppPermissionsStore(team.agentA.env, const {}),
      nativeBody: (_) => VoiceChatPanelView(hub: team.hub),
      panelSecondaryMenuLabel: 'Voice models',
      panelSecondaryMenuIcon: Icons.tune_rounded,
      onPanelSecondaryMenu: () {},
    );
    await pumpGolden(
      tester,
      SizedBox(
        width: 900,
        height: 600,
        child: MessengerAppPanel(
          presentation: presentation,
          manager: team.manager,
          onFullScreen: () {},
          onPin: () {},
          onClose: () {},
          onMinimize: () {},
          onBack: () {},
          onQuickApps: () {},
        ),
      ),
      size: goldenSizeWide,
      theme: buildFahTheme(),
      wrap: (child) => child,
    );
    await tester.runAsync(() => team.liveA.stop());
    await expectGolden(tester, 'voice_chat_app_chrome');
  });

  testWidgets('voice chat narrow overlay covers the chat route (gh-2863)', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final service = _service(env, fa_ui.MediaModelsStore.inMemory(), 'sess-a')
      ..messages.add(
        FahChatMessage(role: 'user', content: 'Open the chat on the phone.'),
      );
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('design-session', service);
    manager.switchTo('design-session');
    await pumpGolden(
      tester,
      WideLayoutShell(
        manager: manager,
        sessionNamesStore: SessionNamesStore.inMemory({
          'design-session': 'Fa 2.0 redesign',
        }),
        localChatAdapterFactory: () => StaticChatListAdapter([
          ChatListEntry(
            id: ChatEntryId.local('design-session'),
            kind: ChatListEntryKind.localAgent,
            title: 'Fa 2.0 redesign',
            preview: 'The voice app covers the pushed chat route.',
            folderName: 'fa',
            folderPath: '/work/fa',
            createdAt: DateTime.utc(2020, 1, 2, 15, 4),
            lastActivity: DateTime.utc(2020, 1, 2, 15, 4),
            localMessageCount: 1,
          ),
        ]),
      ),
      size: goldenSizePhone,
      theme: buildFaTheme(
        direction: FaVisualDirection.glass,
        brightness: Brightness.dark,
      ),
      wrap: (child) => child,
    );
    // The owner repro: open the session chat (a route ABOVE the shell),
    // then tap the composer Voice entry — the panel must cover the chat.
    await tester.tap(find.text('Fa 2.0 redesign'));
    await tester.pumpAndSettle();
    tester
        .state<WideLayoutShellState>(
          find.byType(WideLayoutShell, skipOffstage: false),
        )
        .openVoiceChatPanelFor('design-session');
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoicePresentationSurfaceKey), findsOneWidget);
    await expectGolden(tester, 'voice_chat_narrow_overlay');
    addTearDown(service.dispose);
  });

  testWidgets('ru locale — русский ростер и общий транскрипт (gh-2865)', (
    tester,
  ) async {
    final team = await _pumpPanel(tester);
    await tester.runAsync(() => team.liveA.start());
    await pumpGolden(
      tester,
      SizedBox(
        width: 1280,
        height: 800,
        child: VoiceChatPanelView(hub: team.hub),
      ),
      size: goldenSizeDesktop,
      theme: buildFahTheme(),
      locale: const Locale('ru'),
      wrap: (child) => child,
    );
    await tester.runAsync(() => team.liveA.stop());
    await expectGolden(tester, 'voice_chat_panel_ru');
  });

  testWidgets('ru locale — пустое состояние на телефоне (gh-2865)', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final storeA = fa_ui.MediaModelsStore.inMemory();
    await storeA.setOverride(
      fa_ui.MediaSlot.audioTts,
      const fa_ui.MediaSlotOverride(
        providerKind: 'openai-completions',
        baseUrl: 'https://example.com/v1',
        modelId: 'kokoro-82m',
        voice: 'af_heart',
        voiceSpeed: 1.0,
      ),
    );
    final agentA = _service(env, storeA, 'sess-empty');
    final hub = VoiceAgentsHub();
    addTearDown(hub.detach);
    addTearDown(agentA.dispose);
    await pumpGolden(
      tester,
      SizedBox(
        width: 390,
        height: 844,
        child: VoiceChatPanelView(hub: hub, onStartActiveVoice: () {}),
      ),
      size: goldenSizePhone,
      theme: buildFahTheme(),
      locale: const Locale('ru'),
      wrap: (child) => child,
    );
    await expectGolden(tester, 'voice_chat_panel_ru_empty');
  });
}
