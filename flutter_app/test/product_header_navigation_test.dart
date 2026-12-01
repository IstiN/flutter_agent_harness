// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/chats/chat_list_panel.dart';
import 'package:fa/ui/screens/chat_screen.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

final class _PushObserver extends NavigatorObserver {
  final pushed = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
  }
}

StreamFunction _hungResponse() {
  return (model, context, {cancelToken}) {
    final stream = AssistantMessageEventStream();
    final partial = AssistantMessage(
      content: const [],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );
    stream.push(StartEvent(partial: partial));
    cancelToken?.onCancel.then((_) {
      stream.push(
        ErrorEvent(
          reason: StopReason.aborted,
          error: partial.copyWith(
            stopReason: StopReason.aborted,
            errorMessage: 'Operation aborted',
          ),
        ),
      );
      stream.end();
    });
    return stream;
  };
}

AgentService _service(ExecutionEnv env) => AgentService(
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
    streamFunction: _hungResponse(),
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

void main() {
  setUp(() => debugFaGlassAlwaysFake = true);
  tearDown(() => debugFaGlassAlwaysFake = false);

  Future<
    ({
      FlutterSessionManager manager,
      AgentService service,
      _PushObserver observer,
    })
  >
  pumpShell(WidgetTester tester, {Size size = const Size(1280, 800)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final service = _service(env);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
      ..addSession('product-session', service);
    addTearDown(() async {
      service.abort();
      for (var i = 0; i < 10 && service.isStreaming; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(service.isStreaming, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      manager.dispose();
      service.dispose();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    });
    final observer = _PushObserver();
    final product = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'featureFlags': <Object?>[],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: buildFaTheme(
          direction: FaVisualDirection.glass,
          brightness: Brightness.dark,
        ),
        navigatorObservers: [observer],
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) =>
            ProductConfigScope(productConfig: product, child: child!),
        home: WideLayoutShell(manager: manager),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    return (manager: manager, service: service, observer: observer);
  }

  Future<void> startRunAndDraft(
    WidgetTester tester,
    AgentService service,
  ) async {
    unawaited(service.sendText('keep this run alive'));
    await tester.pump();
    await tester.pump();
    expect(service.isStreaming, isTrue);
    await tester.enterText(
      find.byKey(const ValueKey('faChatComposerTextField')),
      'unsent product draft',
    );
    await tester.pump();
  }

  testWidgets('AC1 + AC2 + E1: desktop logo is a no-op on chat and reveals '
      'the same chat/draft/run from Apps without pushing a route', (
    tester,
  ) async {
    final fixture = await pumpShell(tester);
    expect(find.byType(ChatScreen), findsOneWidget);
    fixture.observer.pushed.clear();

    await tester.tap(find.byKey(const ValueKey('wideShellFaBrand')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(fixture.observer.pushed, isEmpty);
    expect(find.byKey(const ValueKey('narrowShellProfileRoute')), findsNothing);

    await startRunAndDraft(tester, fixture.service);
    await tester.tap(find.byKey(const ValueKey('messengerPrimaryNav-apps')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(ChatScreen), findsNothing);
    expect(fixture.service.isStreaming, isTrue);

    await tester.tap(find.byKey(const ValueKey('wideShellFaBrand')));
    // A streaming chat has a repeating cursor animation. pumpAndSettle would
    // advance fake time to the 90-second idle watchdog and abort this hung
    // provider; two frames settle the shell swap without advancing a run.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.byType(ChatScreen), findsOneWidget);
    expect(find.byKey(const ValueKey('narrowShellProfileRoute')), findsNothing);
    expect(fixture.observer.pushed, isEmpty);
    expect(fixture.manager.activeId, 'product-session');
    expect(fixture.service.isStreaming, isTrue);
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey('faChatComposerTextField')),
          )
          .controller!
          .text,
      'unsent product draft',
    );
  });

  testWidgets('mobile logo reveals chat from Activity, preserves draft/run, '
      'and returns to the Chats home after the route pops', (tester) async {
    final fixture = await pumpShell(tester, size: const Size(390, 844));
    expect(find.byType(ChatListPanel), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('messengerPrimaryNav-activity')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    fixture.observer.pushed.clear();

    await tester.tap(find.byKey(const ValueKey('wideShellFaBrand')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(fixture.observer.pushed, hasLength(1));
    expect(find.byType(ChatScreen), findsOneWidget);
    await startRunAndDraft(tester, fixture.service);

    await tester.tap(find.byType(BackButton).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(fixture.service.isStreaming, isTrue);
    await tester.tap(find.byKey(const ValueKey('wideShellFaBrand')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(ChatScreen), findsOneWidget);
    expect(fixture.manager.activeId, 'product-session');
    expect(fixture.service.isStreaming, isTrue);
    expect(
      tester
          .widget<TextField>(
            find.byKey(const ValueKey('faChatComposerTextField')),
          )
          .controller!
          .text,
      'unsent product draft',
    );
    expect(fixture.observer.pushed, hasLength(2));

    await tester.tap(find.byType(BackButton).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(ChatListPanel), findsOneWidget);
    expect(find.byKey(const ValueKey('wide-sidebar-activity')), findsNothing);
    expect(fixture.service.isStreaming, isTrue);
  });
}
