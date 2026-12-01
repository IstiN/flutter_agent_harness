// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The on-device model product flag (gh-2556): a branded profile without
/// the `onDeviceModels` feature flag hides the on-device entries from every
/// model-selection surface — the provider preset rows and the injected
/// on-device provider routes the pickers render. Stock Fa (no profile
/// scope) and flag-on profiles render as before (REG).
library;

import 'package:fa/services/ondevice_config_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/providers_section.dart'
    show buildOnDeviceProviderRoutes;
import 'package:fa/ui/screens/settings.dart' show SettingsScreen;
import 'package:fa/ui/screens/settings_navigation.dart' show SettingsCategory;
import 'package:fa/ui/widgets/product_brand.dart' show ProductConfigScope;
import 'package:fa/ui/widgets/provider_selection_list.dart'
    show ProviderSelectionList;
import 'package:fa_ui/src/providers/provider_preset.dart' show ProviderPreset;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// A minimal branded profile: [featureFlags] decides the on-device gate.
FaProductConfig _branded({List<String> featureFlags = const []}) =>
    FaProductConfig.fromJson({
      'productId': 'ain',
      'displayName': 'AIN',
      'featureFlags': featureFlags,
    });

Future<void> _pumpSelectionList(
  WidgetTester tester, {
  FaProductConfig? productConfig,
}) async {
  Widget child = ProviderSelectionList(
    selected: ProviderPreset.openrouter,
    onSelect: (_) {},
    onAdd: () {},
    registry: ProviderRegistry.inMemory(),
    isWeb: true,
  );
  if (productConfig != null) {
    child = ProductConfigScope(productConfig: productConfig, child: child);
  }
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
  await tester.pumpAndSettle();
}

/// Builds the on-device provider routes exactly like the settings surfaces
/// do (`isWeb: true` forces the platform filter open) and renders their
/// labels for finders.
Future<void> _pumpRoutes(
  WidgetTester tester, {
  FaProductConfig? productConfig,
  OnDeviceConfigStore? configStore,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: ProductConfigScope(
        productConfig: productConfig ?? FaProductConfig.stock,
        child: Scaffold(
          body: Builder(
            builder: (context) {
              final routes = buildOnDeviceProviderRoutes(
                context,
                registry: ProviderRegistry.inMemory(),
                onApply: (_) async {},
                isWeb: true,
                configStore: configStore,
              );
              return Column(
                children: [
                  for (final route in routes) Text(route.label),
                  if (routes.isEmpty) const Text('no-on-device-routes'),
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  group('ProviderSelectionList product flag (gh-2556)', () {
    testWidgets('a branded profile without the flag hides the on-device '
        'preset rows', (tester) async {
      await _pumpSelectionList(tester, productConfig: _branded());

      expect(find.text('On-device (WebLLM)'), findsNothing);
      expect(find.text('On-device (transformers.js)'), findsNothing);
      // Hosted presets stay.
      expect(find.text('OpenRouter'), findsOneWidget);
    });

    testWidgets('a branded profile with the flag keeps the rows '
        '(regression)', (tester) async {
      await _pumpSelectionList(
        tester,
        productConfig: _branded(featureFlags: const ['onDeviceModels']),
      );

      expect(find.text('On-device (WebLLM)'), findsOneWidget);
      expect(find.text('On-device (transformers.js)'), findsOneWidget);
    });

    testWidgets('stock Fa (no profile scope) keeps the rows '
        '(regression)', (tester) async {
      await _pumpSelectionList(tester);

      expect(find.text('On-device (WebLLM)'), findsOneWidget);
      expect(find.text('On-device (transformers.js)'), findsOneWidget);
    });
  });

  group('on-device provider routes product flag (gh-2556)', () {
    testWidgets('a branded profile without the flag builds no routes', (
      tester,
    ) async {
      await _pumpRoutes(tester, productConfig: _branded());

      expect(find.text('On-device (WebLLM)'), findsNothing);
      expect(find.text('On-device (transformers.js)'), findsNothing);
      expect(find.text('no-on-device-routes'), findsOneWidget);
    });

    testWidgets('a branded profile with the flag builds both routes '
        '(regression)', (tester) async {
      await _pumpRoutes(
        tester,
        productConfig: _branded(featureFlags: const ['onDeviceModels']),
      );

      expect(find.text('On-device (WebLLM)'), findsOneWidget);
      expect(find.text('On-device (transformers.js)'), findsOneWidget);
    });

    testWidgets('a configured-only route set disappears with the flag too', (
      tester,
    ) async {
      // The Providers-list path (only configured engines render): the flag
      // gate must win over the configured row state.
      final store = OnDeviceConfigStore.inMemory()..markConfigured('webllm');
      await _pumpRoutes(tester, productConfig: _branded(), configStore: store);

      expect(find.text('On-device (WebLLM)'), findsNothing);
      expect(find.text('no-on-device-routes'), findsOneWidget);
    });

    testWidgets('stock Fa (no profile scope) builds both routes '
        '(regression)', (tester) async {
      await _pumpRoutes(tester);

      expect(find.text('On-device (WebLLM)'), findsOneWidget);
      expect(find.text('On-device (transformers.js)'), findsOneWidget);
    });
  });

  /// The note the [WebLlmCacheSection] collapses to on platforms without the
  /// engine (`app_en.arb` `webllmCacheManagedByOs`) — the findable trace of an
  /// un-gated Settings render.
  const webLlmNote =
      'On-device models are managed by the OS/app storage on this platform.';

  Future<void> pumpSettings(
    WidgetTester tester, {
    FaProductConfig? productConfig,
    SettingsCategory? category,
  }) async {
    Widget child = SettingsScreen(registry: ProviderRegistry.inMemory());
    if (category != null) {
      child = SettingsScreen(
        registry: ProviderRegistry.inMemory(),
        category: category,
        embedded: true,
      );
    }
    if (productConfig != null) {
      child = ProductConfigScope(productConfig: productConfig, child: child);
    }
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: child)));
    await tester.pumpAndSettle();
  }

  group('Settings on-device cache sections product flag (gh-2556)', () {
    testWidgets('a branded profile without the flag hides the on-device '
        'cache sections from the full settings page', (tester) async {
      await pumpSettings(tester, productConfig: _branded());

      expect(find.text(webLlmNote), findsNothing);
    });

    testWidgets('a branded profile without the flag hides the on-device '
        'cache sections from the categorized models page', (tester) async {
      await pumpSettings(
        tester,
        productConfig: _branded(),
        category: SettingsCategory.providersModels,
      );

      expect(find.text(webLlmNote), findsNothing);
    });

    testWidgets('a branded profile with the flag keeps the sections '
        '(regression)', (tester) async {
      await pumpSettings(
        tester,
        productConfig: _branded(featureFlags: const ['onDeviceModels']),
      );

      expect(find.text(webLlmNote), findsOneWidget);
    });

    testWidgets('a branded profile with the flag keeps the categorized '
        'sections (regression)', (tester) async {
      await pumpSettings(
        tester,
        productConfig: _branded(featureFlags: const ['onDeviceModels']),
        category: SettingsCategory.providersModels,
      );

      expect(find.text(webLlmNote), findsOneWidget);
    });

    testWidgets('stock Fa (no profile scope) keeps the sections '
        '(regression)', (tester) async {
      await pumpSettings(tester);

      expect(find.text(webLlmNote), findsOneWidget);
    });
  });
}
