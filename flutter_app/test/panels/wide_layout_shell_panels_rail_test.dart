// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2620 T7 shell integration: a product rail `app` entry renders a rail
/// row (Material or build-staged SVG icon), its tap toggles the docked
/// panel on the left/right dock slot, and a STOCK shell renders neither
/// rows nor slots (REG-STOCK-1). Dock-slot behavior details (clamps,
/// single-panel mode, persistence) live in the PanelRegistry unit tests;
/// the bridge/open_app seams have their own suites.
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart' show faHomeScreen;
import 'package:fa/panels/flutter_panel_app.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

const _clockSvg =
    '<svg viewBox="0 0 24 24">'
    '<circle cx="12" cy="12" r="10" fill="#f00"/></svg>';

const _singleModeProduct = FaProductConfig(
  productId: 'panels-single',
  displayName: 'Panels Single',
  featureFlags: <String>{},
  panelMode: FaProductPanelMode.single,
  rail: [
    FaProductRailApp(appId: 'clock', icon: FaProductSvgIconRef(_clockSvg)),
  ],
  flutterApps: [
    FaProductFlutterApp(id: 'clock', entry: 'clock', title: 'Clock'),
  ],
);

const _panelProduct = FaProductConfig(
  productId: 'panels',
  displayName: 'Panels',
  featureFlags: <String>{},
  rail: [
    FaProductRailSessionFilters(),
    FaProductRailApp(appId: 'clock', icon: FaProductSvgIconRef(_clockSvg)),
    FaProductRailApp(appId: 'crm', icon: FaProductMaterialIcon('extension')),
  ],
  flutterApps: [
    FaProductFlutterApp(id: 'clock', entry: 'clock', title: 'Clock'),
  ],
);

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

/// A deterministic stand-in for the product's build-registered clock
/// module: the registry wires builders at compile time, tests register the
/// same way ([FlutterPanelApps.register]).
final class _FixedClockPanel extends StatelessWidget {
  const _FixedClockPanel();

  @override
  Widget build(BuildContext context) => const Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [Icon(Icons.schedule), SizedBox(height: 8), Text('12:34')],
    ),
  );
}

Future<void> _pumpShell(
  WidgetTester tester, {
  required FaProductConfig productConfig,
  Future<void> Function(ExecutionEnv env)? arrange,
  Size size = const Size(1280, 800),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final env = MemoryExecutionEnv();
  await arrange?.call(env);
  final registry = ProviderRegistry.inMemory();
  final service = _fakeService(env);
  final manager = FlutterSessionManager(env: env, sessionsRoot: '/sessions')
    ..addSession('fake-session', service);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildFahTheme(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: ProductConfigScope(
        productConfig: productConfig,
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
}

void main() {
  setUpAll(() {
    FlutterPanelApps.register('clock', (context) => const _FixedClockPanel());
  });
  tearDownAll(() {
    FlutterPanelApps.unregisterForTest('clock');
  });

  testWidgets('rail app rows render with SVG and material icons; tap docks the '
      'embedded module on the LEFT slot; second tap undocks (gh-2620 AC1)', (
    tester,
  ) async {
    await _pumpShell(tester, productConfig: _panelProduct);
    // The rows exist; the clock row carries the staged SVG icon (the
    // shell's brand logo is its own SvgPicture — scope to the row).
    final clockRow = find.byKey(const ValueKey('productRailApp-clock'));
    expect(clockRow, findsOneWidget);
    expect(find.byKey(const ValueKey('productRailApp-crm')), findsOneWidget);
    expect(
      find.descendant(of: clockRow, matching: find.byType(SvgPicture)),
      findsOneWidget,
    );
    // No dock slots before any toggle.
    expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
    expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('productRailApp-clock')));
    await tester.pumpAndSettle();
    final leftSlot = find.byKey(const ValueKey('panelDock-left'));
    expect(leftSlot, findsOneWidget);
    expect(
      find.descendant(of: leftSlot, matching: find.text('Clock')),
      findsWidgets,
    );
    expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);

    // The toggle undocks again (AC1 second tap).
    await tester.tap(find.byKey(const ValueKey('productRailApp-clock')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
  });

  testWidgets('profile panels: "single" pins one dock on a wide viewport '
      '(AC5 config path)', (tester) async {
    await _pumpShell(tester, productConfig: _singleModeProduct);
    await tester.tap(find.byKey(const ValueKey('productRailApp-clock')));
    await tester.pumpAndSettle();
    // The single profile mode forces the registry into single-panel mode
    // — one dock even at 1280px (above the 1080 auto breakpoint).
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    expect(state.panelRegistry.singlePanel, isTrue);
    expect(find.byKey(const ValueKey('panelDock-left')), findsOneWidget);
    expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);
  });

  testWidgets('present: true opens the standard JSR app presentation', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      productConfig: const FaProductConfig(
        productId: 'present',
        displayName: 'Present',
        rail: [FaProductRailApp(appId: 'pricing', present: true)],
      ),
      arrange: (env) async {
        await env.createDir('apps/pricing');
        await env.writeFile(
          'apps/pricing/manifest.json',
          '{"id":"pricing","name":"Pricing","version":"1.0.0","icon":"📦"}',
        );
        await env.writeFile(
          'apps/pricing/widget.js',
          "jsr.render({type:'text',data:'ok'});",
        );
      },
    );
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    await tester.tap(find.byKey(const ValueKey('productRailApp-pricing')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(state.appPresentation?.app.id, 'pricing');
    expect(state.panelRegistry.placements, isEmpty);
    expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
    expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);
    final closing = state.dismissPresentedSurface();
    await tester.pumpAndSettle();
    await closing;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('product apps ride the narrow bottom navigation', (tester) async {
    await _pumpShell(
      tester,
      size: const Size(390, 844),
      productConfig: const FaProductConfig(
        productId: 'present-narrow',
        displayName: 'Present',
        rail: [FaProductRailApp(appId: 'pricing', present: true)],
      ),
      arrange: (env) async {
        await env.createDir('apps/pricing');
        await env.writeFile(
          'apps/pricing/manifest.json',
          '{"id":"pricing","name":"Pricing","version":"1.0.0","icon":"📦"}',
        );
        await env.writeFile(
          'apps/pricing/widget.js',
          "jsr.render({type:'text',data:'ok'});",
        );
      },
    );
    final state = tester.state<WideLayoutShellState>(
      find.byType(WideLayoutShell),
    );
    expect(find.byKey(const ValueKey('narrowShellNavigation')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('productRailApp-pricing')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('productRailApp-pricing')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(state.appPresentation?.app.id, 'pricing');
    expect(state.panelRegistry.placements, isEmpty);
    final closing = state.dismissPresentedSurface();
    await tester.pumpAndSettle();
    await closing;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('stock shell renders no rail app rows and no dock slots '
      '(REG-STOCK-1)', (tester) async {
    await _pumpShell(tester, productConfig: FaProductConfig.stock);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget.key is ValueKey &&
            (widget.key as ValueKey).value.toString().startsWith(
              'productRailApp-',
            ),
      ),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
    expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);
  });

  testWidgets(
    'an app id with neither a flutterApps entry nor an installed JSR app '
    'taps inertly — no slot, no crash (gh-2620)',
    (tester) async {
      await _pumpShell(
        tester,
        productConfig: const FaProductConfig(
          productId: 'panels',
          displayName: 'Panels',
          featureFlags: <String>{},
          rail: [
            FaProductRailSessionFilters(),
            FaProductRailApp(appId: 'missing'),
          ],
        ),
      );
      await tester.tap(find.byKey(const ValueKey('productRailApp-missing')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('panelDock-left')), findsNothing);
      expect(find.byKey(const ValueKey('panelDock-right')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
