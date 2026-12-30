@TestOn('vm')
/// gh-2863: on narrow layouts the presented Voice Chat app must cover the
/// active chat route. `pushNarrowChat` pushes a `MaterialPageRoute` ABOVE
/// the shell route, while the presented surface was composed inside the
/// shell's own Stack — below that route — so the call started but the
/// panel stayed hidden behind the chat. The fix surfaces the SAME
/// presentation (one `MessengerAppPresentation`, one live mount) on a
/// dedicated full-screen route layer above the covering route.
///
/// Fakes mirror `wide_layout_shell_sidebar_resize_test.dart`.
library;

import 'dart:async';

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/session_names_store.dart';
import 'package:fa/ui/screens/app_launcher_screen.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/wide_layout_shell_voice_route.dart';
import 'package:fa_ui/fa_ui.dart'
    show
        FaDesignTokens,
        FaVisualDirection,
        buildFaTheme,
        debugFaGlassAlwaysFake;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';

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
  config: AgentConfig(
    providerKind: 'test',
    modelId: 'test-model',
    baseUrl: 'https://example.com',
    apiKey: '',
  ),
);

/// A live fixture with real conversation content, so the projection lists
/// it as an openable conversation row.
AgentService _listedService(ExecutionEnv env) => _fakeService(env)
  ..messages.add(FahChatMessage(role: 'user', content: 'Listed conversation'));

/// The narrow Voice Chat presentation layer's surface key.
const narrowVoiceLayerKey = ValueKey('narrowVoicePresentationSurface');

void main() {
  setUpAll(() async {
    await initializeDateFormatting('en');
  });
  setUp(() => debugFaGlassAlwaysFake = true);
  tearDown(() => debugFaGlassAlwaysFake = false);

  Future<void> pumpShell(
    WidgetTester tester, {
    required FlutterSessionManager manager,
    Size size = const Size(390, 844),
  }) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.dark,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => faHomeScreen(
            context: context,
            manager: manager,
            sessionNamesStore: SessionNamesStore.inMemory({
              'design-session': 'Fa 2.0 redesign',
            }),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  /// Boots the narrow shell and pushes the active session's chat route
  /// (the exact owner repro: open a session chat on a phone).
  Future<WideLayoutShellState> pumpNarrowChat(
    WidgetTester tester, {
    String sessionId = 'design-session',
  }) async {
    final env = MemoryExecutionEnv();
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession(sessionId, _listedService(env));
    await pumpShell(tester, manager: manager);
    await tester.tap(find.text('Fa 2.0 redesign'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatScreen), findsOneWidget);
    // The shell sits below the covering chat route (offstaged by the
    // Navigator) — the state lookup must see offstage widgets.
    return tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell, skipOffstage: false),
    );
  }

  testWidgets(
    'narrow chat: Voice Chat covers the chat route and close returns to it',
    (tester) async {
      final state = await pumpNarrowChat(tester);
      // RED prediction (recorded before any production change): the call
      // funnel below runs, but the presented surface is composed in the
      // shell's Stack BELOW the covering chat route — the Navigator
      // offstages lower opaque entries, so `voice-chat-start` is not found
      // on stage and the chat composer keeps the taps. The composer Voice
      // button funnels here (onVoicePanelRequest → openVoiceChatPanelFor).
      state.openVoiceChatPanelFor('design-session');
      await tester.pumpAndSettle();

      // The voice surface is on the route layer above the chat.
      expect(find.byKey(narrowVoiceLayerKey), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-chat-start')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('voice-chat-start')).hitTestable(),
        findsOneWidget,
      );
      // The existing header chrome (minimize/close) rides the layer. On
      // the phone band minimize is the appMinimize header action.
      expect(find.byKey(const ValueKey('appMinimize')), findsOneWidget);
      expect(find.byKey(const ValueKey('appClose')), findsOneWidget);
      // The chat route stays mounted underneath.
      expect(find.byType(ChatScreen), findsOneWidget);

      // Header close returns to the same chat; no stale layer.
      await tester.tap(find.byKey(const ValueKey('appClose')));
      await tester.pumpAndSettle();
      expect(find.byKey(narrowVoiceLayerKey), findsNothing);
      expect(find.byKey(const ValueKey('voice-chat-start')), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
    },
  );

  testWidgets(
    'narrow chat: minimize returns to the chat with the call kept alive',
    (tester) async {
      final state = await pumpNarrowChat(tester);
      state.openVoiceChatPanelFor('design-session');
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('appMinimize')));
      await tester.pumpAndSettle();
      // Back on the same chat; the layer is gone, no blank shell.
      expect(find.byKey(narrowVoiceLayerKey), findsNothing);
      expect(find.byType(ChatScreen), findsOneWidget);
      // The live view keeps running offstage (one instance, not disposed).
      expect(
        find.byKey(const ValueKey('voice-chat-start'), skipOffstage: false),
        findsOneWidget,
      );

      // E1: tapping Voice again restores the SAME instance on top, never
      // a duplicate (a GlobalKey clash would throw in pumpAndSettle).
      state.openVoiceChatPanelFor('design-session');
      await tester.pumpAndSettle();
      expect(find.byKey(narrowVoiceLayerKey), findsOneWidget);
      expect(find.byKey(const ValueKey('voice-chat-start')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('voice-chat-start'), skipOffstage: false),
        findsOneWidget,
      );
    },
  );

  testWidgets('narrow chat resize folds the voice layer into the wide shell', (
    tester,
  ) async {
    final state = await pumpNarrowChat(tester);
    state.openVoiceChatPanelFor('design-session');
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsOneWidget);

    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    // The layer route is folded away; the wide shell shows the presented
    // surface itself (docked/full wide behavior, no route above the shell).
    expect(find.byKey(narrowVoiceLayerKey), findsNothing);
    expect(find.byKey(const ValueKey('voice-chat-start')), findsOneWidget);
    expect(find.byType(ChatScreen), findsOneWidget);
    // AC5/E5: the folded surface must be VISIBLE and interactive in the
    // wide dock — presentationReveal is forwarded after the fold, so the
    // slot is not left at reveal=0 (zero-width, Opacity(0), pointer-
    // transparent) with the live call still running inside it.
    expect(
      find.byKey(const ValueKey('voice-chat-start')).hitTestable(),
      findsOneWidget,
      reason:
          'after the narrow→wide fold the presented Voice Chat must be '
          'hit-testable (visible), not parked at presentationReveal=0',
    );
  });

  testWidgets('system back routes to the voice layer and closes it (AC3)', (
    tester,
  ) async {
    final state = await pumpNarrowChat(tester);
    state.openVoiceChatPanelFor('design-session');
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsOneWidget);

    // AC3 (IT-VOICE-NARROW-BACK-*): with the layer up, the system back
    // gesture routes to the top Voice surface first. The layer hosts the
    // panel chrome, so the chrome pop veto (JsAppView canPop:false) turns
    // the back into chrome.onClose → the close lifecycle. Ticket open
    // question 1: back = close is the shipped contract until the owner
    // picks minimize.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsNothing);
    expect(find.byType(ChatScreen), findsOneWidget);
    // Closed, not minimized: the surface is gone entirely (a minimized
    // call stays mounted offstage — see the minimize test above).
    expect(
      find.byKey(const ValueKey('voice-chat-start'), skipOffstage: false),
      findsNothing,
    );
  });

  testWidgets('narrow launcher open keeps the shell surface, close returns', (
    tester,
  ) async {
    final env = MemoryExecutionEnv();
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('design-session', _fakeService(env));
    await manager.switchTo('design-session');
    await pumpShell(tester, manager: manager);
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    // No covering route: the shell's own Stack owns the surface (UC-2),
    // exactly as today — no route layer is pushed.
    state.openVoiceChatForActiveSession();
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsNothing);
    expect(find.byKey(const ValueKey('voice-chat-start')), findsOneWidget);
    expect(find.byType(AppLauncherScreen), findsNothing);

    // E4: an unknown session id never crashes and never opens a layer.
    state.openVoiceChatPanelFor('missing-session');
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('wide shell never pushes the narrow voice layer', (tester) async {
    final env = MemoryExecutionEnv();
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('voice-a', _fakeService(env));
    await manager.switchTo('voice-a');
    await pumpShell(tester, manager: manager, size: const Size(1280, 800));
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    state.openVoiceChatPanelFor('voice-a');
    await tester.pumpAndSettle();
    expect(find.byKey(narrowVoiceLayerKey), findsNothing);
    expect(find.byKey(const ValueKey('voice-chat-start')), findsOneWidget);
  });
}
