// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 app-crap-gate follow-up: the REAL shell `panelsBridgeCall`
/// paths (`panels.open` both kinds + declared-dock fallback + unknown JSR
/// app, `panels.post` typed rejections, `panels.isOpen/close`, unknown
/// method) — the engine bridge suites inject a fake host, so the shell
/// side needs its own driver to stay covered.
library;

import 'package:fa/apps/apps_store.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa/ui/widgets/wide_layout_shell_app_panels.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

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

class _FixedClockPanel extends StatelessWidget {
  const _FixedClockPanel();

  @override
  Widget build(BuildContext context) =>
      const Center(child: Text('12:34', textDirection: TextDirection.ltr));
}

Future<WideLayoutShellState> _pumpShell(
  WidgetTester tester,
  FlutterSessionManager manager,
  FaProductConfig product,
) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) =>
          ProductConfigScope(productConfig: product, child: child!),
      home: WideLayoutShell(manager: manager),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return tester.state<WideLayoutShellState>(find.byType(WideLayoutShell));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('panels.open docks an embedded module on the requested '
      'side and panels.isOpen/close stay truthful', (tester) async {
    final env = MemoryExecutionEnv();
    final service = _fakeService(env);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    manager.addSession('a', service);
    // The tearDown owns disposal: it runs after the body's unmount pump
    // (timers cancelled) and survives a failing expectation leaking a
    // live manager into later tests (the F10 flake class).
    addTearDown(manager.dispose);
    FlutterPanelApps.register('clock', (context) => const _FixedClockPanel());
    final product = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'flutterApps': [
        {'id': 'clock', 'entry': 'buildClockPanel', 'title': 'Clock'},
      ],
    });
    addTearDown(() async {
      FlutterPanelApps.unregisterForTest('clock');
      service.abort();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      service.dispose();
    });
    final state = await _pumpShell(tester, manager, product);

    expect(
      await state.panelsBridgeCall('clock', method: 'panels.isOpen', args: {}),
      {'open': isFalse},
    );
    final opened = await state.panelsBridgeCall(
      'clock',
      method: 'panels.open',
      args: {'side': 'right'},
    );
    expect(opened, {'open': true});
    expect(state.panelRegistry.placementFor('clock')!.dock, PanelDock.right);
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.isOpen', args: {}),
      {'open': isTrue},
    );

    final closed = await state.panelsBridgeCall(
      'clock',
      method: 'panels.close',
      args: {},
    );
    expect(closed, {'open': isFalse});
    expect(state.panelRegistry.placementFor('clock'), isNull);
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.isOpen', args: {}),
      {'open': isFalse},
    );
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.dance', args: {}),
      {'__error': contains('unknown panels method')},
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('panels.open on a JSR app resolves it from the store and '
      'rejects an unknown id', (tester) async {
    final env = MemoryExecutionEnv();
    await env.writeFile(
      'apps/noter/manifest.json',
      '{"id":"noter","name":"Noter"}',
    );
    await env.writeFile(
      'apps/noter/widget.js',
      '(function(){jsr.render({type:"text",data:"n"});})();',
    );
    final service = _fakeService(env);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    manager.addSession('a', service);
    addTearDown(manager.dispose);
    final product = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
    });
    addTearDown(() async {
      service.abort();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      service.dispose();
    });
    final state = await _pumpShell(tester, manager, product);

    final missing = await state.panelsBridgeCall(
      'ghost',
      method: 'panels.open',
      args: {'side': 'left'},
    );
    expect(missing, {'__error': 'unknown app "ghost"'});

    final opened = await state.panelsBridgeCall(
      'noter',
      method: 'panels.open',
      args: {'side': 'left'},
    );
    expect(opened, {'open': true});
    expect(state.panelRegistry.placementFor('noter'), isNotNull);
    // The resolved info is cached — the panel app for the slot can build.
    expect(state.panelJsrApps['noter']?.id, 'noter');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('panels.post maps the typed hub outcomes', (tester) async {
    final env = MemoryExecutionEnv();
    await env.writeFile(
      'apps/noter/manifest.json',
      '{"id":"noter","name":"Noter"}',
    );
    await env.writeFile(
      'apps/noter/widget.js',
      '(function(){jsr.render({type:"text",data:"n"});})();',
    );
    final service = _fakeService(env);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    manager.addSession('a', service);
    addTearDown(manager.dispose);
    FlutterPanelApps.register('clock', (context) => const _FixedClockPanel());
    final product = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'flutterApps': [
        {'id': 'clock', 'entry': 'buildClockPanel', 'title': 'Clock'},
      ],
    });
    addTearDown(() async {
      FlutterPanelApps.unregisterForTest('clock');
      service.abort();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      service.dispose();
    });
    final state = await _pumpShell(tester, manager, product);
    await state.panelsBridgeCall('clock', method: 'panels.open', args: {});
    // A second open panel — the oversized-payload probe needs a target
    // OTHER than the caller (the hub checks the self no-op before the
    // payload budget, E8, so a self-post would never reach the size
    // check).
    await state.panelsBridgeCall('noter', method: 'panels.open', args: {});

    // E8: posting to self is a typed no-op.
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.post', args: {
        'to': 'clock',
        'type': 'ping',
        'payload': <String, Object?>{},
      }),
      {'delivered': isFalse, 'reason': 'self-no-op'},
    );

    // A closed/unknown target rejects typed.
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.post', args: {
        'to': 'nowhere',
        'type': 'ping',
        'payload': <String, Object?>{},
      }),
      {'__error': 'target-not-open'},
    );

    // An oversized payload rejects typed before any routing (a
    // non-self target so the size check is the gate that fires).
    expect(
      await state.panelsBridgeCall('clock', method: 'panels.post', args: {
        'to': 'noter',
        'type': 'ping',
        'payload': <String, Object?>{'blob': 'x' * (65 * 1024)},
      }),
      {'__error': 'payload-too-large'},
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
