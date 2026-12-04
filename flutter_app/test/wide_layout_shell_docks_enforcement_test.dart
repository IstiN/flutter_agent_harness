// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 review T5: the profile `flutterApps[].docks` declaration is
/// ENFORCED at the open seams — the rail entry, and the app's own
/// `jsr.fa.panels.open/dock` bridge. A module declaring `docks: ["left"]`
/// can no longer be docked right by any seam (open falls back logged; a
/// dock-move outside the declaration rejects typed).
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart' show faHomeScreen;
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/app_theme.dart';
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

void main() {
  testWidgets('a left-declared module falls back to the left dock on a '
      'right rail/open request and cannot bridge itself right', (tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final env = MemoryExecutionEnv();
    final service = _fakeService(env);
    final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions');
    manager.addSession('a', service);
    FlutterPanelApps.register('clock', (context) => const _FixedClockPanel());
    final product = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'flutterApps': [
        {
          'id': 'clock',
          'entry': 'buildClockPanel',
          'title': 'Clock',
          'docks': ['left'],
        },
      ],
      'rail': [
        {'type': 'app', 'id': 'clock', 'dock': 'right'},
      ],
    });
    addTearDown(() async {
      FlutterPanelApps.unregisterForTest('clock');
      service.abort();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      manager.dispose();
      service.dispose();
    });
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

    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    // The rail entry asks for the RIGHT dock — the declaration says left.
    final railEntry = FaProductRailApp(
      appId: 'clock',
      dock: FaProductPanelDock.right,
    );
    await state.togglePanelApp(railEntry);
    await tester.pump();

    final placement = state.panelRegistry.placementFor('clock');
    expect(placement, isNotNull);
    // The declared docks gate the open: the request fell back to LEFT.
    expect(placement!.dock, PanelDock.left);

    // The app's own bridge cannot relocate itself outside the
    // declaration — a typed rejection, no move.
    final move = await state.panelsBridgeCall(
      'clock',
      method: 'panels.dock',
      args: {'side': 'right'},
    );
    expect(move, {'__error': 'dock-not-declared'});
    expect(state.panelRegistry.placementFor('clock')!.dock, PanelDock.left);

    // The declared dock stays movable.
    final moveLeft = await state.panelsBridgeCall(
      'clock',
      method: 'panels.dock',
      args: {'side': 'left'},
    );
    expect(moveLeft, {'side': 'left'});

    // Unmount INSIDE the test so the shell/clock timers dispose before
    // the teardown invariant check (a fixture periodic timer stays
    // pending otherwise).
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    manager.dispose();
  });
}
