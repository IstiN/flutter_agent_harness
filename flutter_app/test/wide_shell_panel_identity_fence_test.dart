// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 AC9 session fence (review T2): sign-out AND a DIRECT account
/// switch must fence the panel subsystem — every JSR panel closes, the
/// cached panel apps/infos drop (a cached JsrPanelApp captured the OLD
/// AgentService at construction) and the messaging targets unregister.
/// Embedded Flutter panels stay (they re-resolve identity from the
/// product session).
library;

import 'package:fa/apps/apps_store.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/apps/js_app_engine.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_messaging.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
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

/// One docked JSR panel with its caches + a live messaging target — the
/// pre-switch state the fence must clear.
void _dockJsrPanel(
  WideLayoutShellState state,
  String appId,
  ExecutionEnv envA,
) {
  state.panelJsrApps[appId] = JsAppInfo.fromManifest(
    {'id': appId, 'name': 'Demo'},
    bundled: false,
    fallbackId: appId,
  );
  state.panelRegistry.open(
    appId: appId,
    kind: PanelKind.jsr,
    dock: FaProductPanelDock.left,
  );
  // The REAL cached shape: a JsrPanelApp constructed against the OLD
  // service (its env/llmHandler/appService are captured at construction)
  // — the fence must not resurrect it.
  state.panelApps[appId] = JsrPanelApp(
    app: state.panelJsrApps[appId]!,
    env: envA,
    permissionsStore: AppPermissionsStore(envA, const {}),
    onClose: () {},
  );
  state.panelMessages.register(
    PanelMessageTarget(
      appId: appId,
      acceptsFrom: const [],
      deliver: (_) async {},
    ),
  );
}

void _dockEmbeddedPanel(WideLayoutShellState state, String appId) {
  state.panelRegistry.open(
    appId: appId,
    kind: PanelKind.flutter,
    dock: FaProductPanelDock.right,
  );
  state.panelApps[appId] = _RecordingPanelApp(appId);
}

final class _RecordingPanelApp implements PanelApp {
  _RecordingPanelApp(this.appId);

  @override
  final String appId;

  @override
  String get title => appId;

  int unmounts = 0;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();

  @override
  void resize(Size size) {}

  @override
  void unmount() => unmounts++;
}

void main() {
  testWidgets('an account switch fences the JSR panels and their caches', (
    tester,
  ) async {
    final envA = MemoryExecutionEnv(cwd: '/tmp/account-a');
    final envB = MemoryExecutionEnv(cwd: '/tmp/account-b');
    final serviceA = _fakeService(envA);
    final serviceB = _fakeService(envB);
    final manager = FlutterSessionManager(env: envA, sessionsRoot: '/sessions');
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    manager.addSession('a', serviceA);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: WideLayoutShell(manager: manager),
      ),
    );
    await tester.pump();
    // The empty-chat entrance timer (flutter_chat_ui) must fire before
    // the teardown invariant check.
    await tester.pump(const Duration(milliseconds: 100));

    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    final embedded = _RecordingPanelApp('embedded-clock');
    _dockJsrPanel(state, 'demo', envA);
    _dockEmbeddedPanel(state, 'embedded-clock');
    state.panelApps['embedded-clock'] = embedded;
    expect(state.panelRegistry.placements, hasLength(2));
    expect(state.panelMessages.registeredIds, contains('demo'));

    // DIRECT account switch: hasAccount stays true — the fence must fire
    // on the active-service change, not only on full sign-out.
    manager.addSession('b', serviceB);
    await tester.pump();

    // The JSR panel closed with its caches; the embedded panel stayed.
    expect(state.panelRegistry.placements.values.map((p) => p.kind), [
      PanelKind.flutter,
    ]);
    expect(state.panelRegistry.isOpen('demo'), isFalse);
    expect(state.panelApps.containsKey('demo'), isFalse);
    expect(state.panelJsrApps.containsKey('demo'), isFalse);
    expect(state.panelEngines.containsKey('demo'), isFalse);
    expect(state.panelMessages.registeredIds, isNot(contains('demo')));
    expect(state.panelApps.containsKey('embedded-clock'), isTrue);
    expect(embedded.unmounts, 0);
    // Unmount so the shell's timers dispose (teardown invariants).
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('the fence also fires on the sign-out/close path '
      '(identity reverts to another session)', (tester) async {
    final envA = MemoryExecutionEnv(cwd: '/tmp/account-a');
    final envB = MemoryExecutionEnv(cwd: '/tmp/account-b');
    final serviceA = _fakeService(envA);
    final serviceB = _fakeService(envB);
    final manager = FlutterSessionManager(env: envA, sessionsRoot: '/sessions');
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    manager.addSession('a', serviceA);
    manager.addSession('b', serviceB);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: WideLayoutShell(manager: manager),
      ),
    );
    await tester.pump();
    // The empty-chat entrance timer (flutter_chat_ui) must fire before
    // the teardown invariant check.
    await tester.pump(const Duration(milliseconds: 100));
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    _dockJsrPanel(state, 'demo', envB);
    expect(state.panelRegistry.placements, isNotEmpty);

    // Sign-out of the ACTIVE identity: the manager falls back to the
    // other session — the identity changed, the fence must fire on the
    // close path too.
    await manager.closeSession('b');
    await tester.pump();

    expect(state.panelRegistry.isOpen('demo'), isFalse);
    expect(state.panelApps, isEmpty);
    expect(state.panelJsrApps, isEmpty);
    expect(state.panelMessages.registeredIds, isEmpty);
    // Unmount so the shell's timers dispose (teardown invariants).
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
  });
}
