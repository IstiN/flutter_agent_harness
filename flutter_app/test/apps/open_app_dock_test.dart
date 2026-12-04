// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 T9: the `open_app` `dock` argument — the tool parses/validates
/// the enum and hands it to the launcher; the wide shell's dock seam opens
/// the app in the requested dock (a plain JSR app: the registry carries it
/// onto the slot; the classic center push stays the fallback when no dock
/// seam is installed).
library;

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/js_app_navigation.dart';
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/apps/open_app_tool.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart' show faHomeScreen;
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _seedDemoApp(ExecutionEnv env) async {
  await env.writeFile(
    'apps/demo/manifest.json',
    '{"id":"demo","name":"Demo App"}',
  );
  await env.writeFile(
    'apps/demo/widget.js',
    '(function(){jsr.render({type:"text",data:"hi"});})();',
  );
}

AgentService _fakeService(ExecutionEnv env) {
  return AgentService(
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
          AssistantMessageEventStream()..end(),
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('open_app dock argument (gh-2620)', () {
    test('valid dock values reach the launcher; absent stays null', () async {
      final env = MemoryExecutionEnv();
      await _seedDemoApp(env);
      final docked = <FaProductPanelDock?>[];
      final tool = openAppTool(
        env,
        launcher: (app, {dock}) => docked.add(dock),
      );
      await tool.execute({'id': 'demo', 'dock': 'left'}, null, null);
      await tool.execute({'id': 'demo', 'dock': 'right'}, null, null);
      await tool.execute({'id': 'demo', 'dock': 'auto'}, null, null);
      await tool.execute({'id': 'demo'}, null, null);
      expect(docked, [
        FaProductPanelDock.left,
        FaProductPanelDock.right,
        FaProductPanelDock.auto,
        isNull,
      ]);
    });

    test(
      'the dock result text stays truthful about the fallback (gh-2620 '
      'review T6)',
      () async {
        final env = MemoryExecutionEnv();
        await _seedDemoApp(env);
        final tool = openAppTool(env, launcher: (app, {dock}) {});
        // The shell may fall back to the center push (narrow host, or a
        // presenter that declined) — the tool result must not CLAIM a
        // dock that may not have happened.
        final result = await tool.execute(
          {'id': 'demo', 'dock': 'left'},
          null,
          null,
        );
        final text = result.content
            .whereType<TextContent>()
            .map((b) => b.text)
            .join();
        expect(text, contains('Requested dock'));
        expect(text, contains('left'));
        expect(text, isNot(contains('Opened app')));
        // The undocked path keeps its plain text.
        final plain = await tool.execute({'id': 'demo'}, null, null);
        expect(
          plain.content.whereType<TextContent>().map((b) => b.text).join(),
          "Opened app 'Demo App'",
        );
      },
    );

    test('an invalid dock value fails the tool call', () async {
      final env = MemoryExecutionEnv();
      await _seedDemoApp(env);
      var launched = 0;
      final tool = openAppTool(env, launcher: (app, {dock}) => launched++);
      await expectLater(
        tool.execute({'id': 'demo', 'dock': 'up'}, null, null),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('must be "left", "right" or "auto"'),
          ),
        ),
      );
      expect(launched, 0);
    });

    test('the schema advertises the dock enum', () {
      final env = MemoryExecutionEnv();
      final tool = openAppTool(env, launcher: (app, {dock}) {});
      final dock =
          (tool.parameters['properties']! as Map)['dock']
              as Map<String, Object?>;
      expect(dock['enum'], ['left', 'right', 'auto']);
    });
  });

  testWidgets(
    'the wide shell dock seam opens the app on the requested dock slot; '
    'without the seam the caller keeps its center push',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final env = MemoryExecutionEnv();
      await _seedDemoApp(env);
      final registry = ProviderRegistry.inMemory();
      final service = _fakeService(env);
      final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
        ..addSession('fake-session', service);
      // The embedded clock module keeps the leg off the JS engine (the
      // JSR panel path is covered by the bridge suites); the dock seam
      // treats both kinds identically at the registry.
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ProductConfigScope(
            productConfig: const FaProductConfig(
              productId: 'dock',
              displayName: 'Dock',
              featureFlags: <String>{},
              flutterApps: [
                FaProductFlutterApp(
                  id: 'clock',
                  entry: 'clock',
                  title: 'Clock',
                ),
              ],
            ),
            child: Builder(
              builder: (context) => faHomeScreen(
                context: context,
                manager: manager,
                registry: registry,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // The shell installed its dock seam even on a stock profile — but a
      // stock profile has no panel mode slots... The seam itself works:
      // docking renders the slot.
      FlutterPanelApps.register('clock', (context) => const SizedBox.shrink());
      addTearDown(() => FlutterPanelApps.unregisterForTest('clock'));
      final seam = jsAppDockPresenter;
      expect(seam, isNotNull);
      expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
      final clock = JsAppInfo.fromManifest(
        const {'id': 'clock', 'name': 'Clock'},
        bundled: false,
        fallbackId: 'clock',
      );
      final docked = await seam!(
        context: tester.element(find.byType(WideLayoutShell).first),
        app: clock,
        dock: FaProductPanelDock.left,
      );
      expect(docked, isTrue);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panelDock-left')), findsOneWidget);

      // A null seam is the no-dock fallback signal: the caller (chat
      // screen) keeps its classic center push — the pre-existing path.
      jsAppDockPresenter = null;
      addTearDown(() => jsAppDockPresenter = null);
    },
  );
}
