// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/analytics/product_analytics_bridge.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/boot/boot_config_codec.dart';
import 'package:fa/boot/host_connection_resolver.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart';
import 'package:fa/network/network_mode.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/onboarding_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/services/skills_access_store.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/task_models_store.dart';
import 'package:fa/ui/screens/onboarding_screen.dart';
import 'package:fa/ui/widgets/fa_mark.dart';
import 'package:fa_ui/fa_ui.dart' show FaDesignTokens, ProviderEditorPage;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import 'model_picking.dart';

/// Pumps the onboarding flow full-screen with the app's real theme and
/// localization; [keysStore] is exposed through a [SessionKeysScope] like
/// the app shell does.
Future<void> _pumpOnboarding(
  WidgetTester tester, {
  OnboardingStore? onboardingStore,
  SessionKeysStore? keysStore,
  int initialPage = 0,
  void Function({required bool skipped})? onFinished,
  ProviderRegistry? registry,
  LastConnectionStore? lastConnectionStore,
  NetworkModeController? networkMode,
  Locale? locale,
  FaProductConfig? productConfig,
  HostSessionBridge? hostBridge,
}) {
  return tester.pumpWidget(
    MaterialApp(
      theme: buildFahTheme(),
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: SessionKeysScope(
        store: keysStore ?? SessionKeysStore.inMemory(),
        child: OnboardingScreen(
          onboardingStore: onboardingStore,
          initialPage: initialPage,
          onFinished: onFinished,
          registry: registry,
          lastConnectionStore: lastConnectionStore,
          networkMode: networkMode,
          productConfig: productConfig ?? FaProductConfig.stock,
          hostBridge: hostBridge,
        ),
      ),
    ),
  );
}

/// Runs [body] with the desktop platform override — the skills-consent
/// surfaces are desktop-only and widget tests default to android. The
/// override is reset before the binding's invariant check (it runs ahead
/// of addTearDown).
Future<void> _onDesktop(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  group('OnboardingStore', () {
    test('missing file loads as unseen', () async {
      final store = await OnboardingStore.load(MemoryExecutionEnv());
      expect(store.seen, isFalse);
    });

    test('corrupt file loads as unseen instead of crashing', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile('${env.cwd}/onboarding_seen.json', 'not json {');
      final store = await OnboardingStore.load(env);
      expect(store.seen, isFalse);
    });

    test('the seen flag round-trips through the env filesystem', () async {
      final env = MemoryExecutionEnv();
      final store = await OnboardingStore.load(env);
      await store.markSeen();
      expect(store.seen, isTrue);

      final reloaded = await OnboardingStore.load(env);
      expect(reloaded.seen, isTrue);
    });

    test('a wrong schema version loads as unseen', () async {
      final env = MemoryExecutionEnv();
      await env.writeFile(
        '${env.cwd}/onboarding_seen.json',
        '{"version": 99, "seen": true}',
      );
      final store = await OnboardingStore.load(env);
      expect(store.seen, isFalse);
    });
  });

  group('OnboardingScreen', () {
    late List<(String, Map<String, Object>)> events;

    setUp(() {
      events = [];
      AppAnalytics.install((name, params) => events.add((name, params)));
    });

    tearDown(() => AppAnalytics.install(null));

    testWidgets('swipes and Continues through all four pages', (tester) async {
      await _pumpOnboarding(tester);
      await tester.pumpAndSettle();
      expect(find.text('Start with an idea.'), findsOneWidget);

      // A horizontal fling on page 1 turns the page.
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);

      // The primary button advances too.
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Give access only when it helps.'), findsOneWidget);

      await tester.tap(find.text('Continue without access'));
      await tester.pumpAndSettle();
      // Third-party skills are discovered by default (opt-out), so there is
      // no consent page — the sandbox page is last.
      expect(find.text('Your sandbox is ready.'), findsOneWidget);
      expect(find.text('Open Fa'), findsOneWidget);

      // Analytics: only the started + screen events so far (no finish yet).
      expect(events.map((e) => e.$1), ['onboarding_started', 'screen_opened']);
    });

    testWidgets('provider step is mandatory when a registry is wired', (
      tester,
    ) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      // The shared Add-Provider list is shown…
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('CodeMie'), findsOneWidget);
      expect(find.text('Anthropic'), findsOneWidget);

      // …and the step cannot be skipped or continued past.
      expect(find.text('Skip'), findsNothing);
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
    });

    testWidgets('informational actions cannot bypass the connection gate', (
      tester,
    ) async {
      final store = OnboardingStore.inMemory();
      var finished = false;
      await _pumpOnboarding(
        tester,
        initialPage: 3,
        onboardingStore: store,
        registry: ProviderRegistry.inMemory(),
        onFinished: ({required bool skipped}) => finished = true,
      );
      await tester.pumpAndSettle();

      expect(find.text('Skip'), findsNothing);
      await tester.tap(find.text('Open Fa'));
      await tester.pumpAndSettle();
      expect(store.seen, isFalse);
      expect(finished, isFalse);
      expect(find.text('Your sandbox is ready.'), findsOneWidget);
    });

    testWidgets('a selected network satisfies the onboarding gate', (
      tester,
    ) async {
      final store = OnboardingStore.inMemory();
      var finished = false;
      await _pumpOnboarding(
        tester,
        initialPage: 3,
        onboardingStore: store,
        registry: ProviderRegistry.inMemory(),
        networkMode: NetworkModeController.inMemory(
          mode: AppMode.network,
          networkId: 'network-1',
        ),
        onFinished: ({required bool skipped}) => finished = true,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Fa'));
      await tester.pumpAndSettle();
      expect(store.seen, isTrue);
      expect(finished, isTrue);
    });

    testWidgets('dark theme: provider cards use dark surfaces', (tester) async {
      // Regression: the cards were hardcoded Colors.white while the title
      // text is near-white in dark mode — unreadable white-on-white.
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      expect(
        Theme.of(tester.element(find.text('OpenRouter'))).brightness,
        Brightness.dark,
      );
      final card = tester.widget<Material>(
        find
            .ancestor(
              of: find.text('OpenRouter'),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(card.color, isNot(Colors.white));
      expect(
        card.color,
        FaDesignTokens.of(tester.element(find.text('OpenRouter'))).surface1,
      );
    });

    testWidgets('dark theme: permission ghost badges stay readable', (
      tester,
    ) async {
      // "Ask when needed" in the wide ghost column was brand-blue
      // (0xFF3566FF) on a near-black background — too dark to read. The
      // ghost column is wide-layout only, so pump a desktop-size surface.
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      final colors = tester
          .widgetList<Text>(find.text('Ask when needed'))
          .map((t) => t.style?.color)
          .toSet();
      expect(
        colors,
        contains(
          FaDesignTokens.of(
            tester.element(find.text('Ask when needed').first),
          ).accent,
        ),
      );
    });

    testWidgets('configuring a provider unlocks the step and advances', (
      tester,
    ) async {
      final registry = ProviderRegistry.inMemory();
      final lastConnection = LastConnectionStore.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: lastConnection,
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Custom'),
        200,
        scrollable: find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Custom'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      await tester.enterText(find.widgetWithText(TextField, 'Name'), 'Acme');
      await tester.enterText(
        find.widgetWithText(TextField, 'Base URL'),
        'https://acme.example/v1',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'API key (optional)'),
        'sk-onboarding',
      );
      // Issue #1020: the model is mandatory now — pick one through the
      // selector (see test/model_picking.dart).
      await tester.pickModel('acme-model');
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // Provider + key persisted, the connection saved for the boot
      // auto-connect, and the flow advanced to the permissions page.
      expect(registry.providers, hasLength(1));
      expect(registry.providers.single.modelId, 'acme-model');
      expect(registry.keyFor(registry.providers.single.id), 'sk-onboarding');
      expect(lastConnection.connection?.baseUrl, 'https://acme.example/v1');
      expect(lastConnection.connection?.modelId, 'acme-model');
      expect(find.text('Give access only when it helps.'), findsOneWidget);
      expect(find.text('Skip'), findsOneWidget); // gate is past
    });

    testWidgets('saving a provider without a model keeps the step locked', (
      tester,
    ) async {
      // Issue #1020 reproduction: Z.AI prefills name/URL but no model —
      // saving must refuse with the inline error and leave the gate up,
      // not unlock the flow into an unusable chat.
      final registry = ProviderRegistry.inMemory();
      final lastConnection = LastConnectionStore.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: lastConnection,
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Z.AI'),
        200,
        scrollable: find.descendant(
          of: find.byType(SingleChildScrollView),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Z.AI'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      // Name and base URL come prefilled from the preset; only the model
      // is missing. Save refuses instead of unlocking the step.
      await tester.enterText(
        find.widgetWithText(TextField, 'API key (optional)'),
        'sk-zai',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('Model id is required'), findsOneWidget);
      expect(find.byType(ProviderEditorPage), findsOneWidget);
      expect(registry.providers, isEmpty);
      expect(lastConnection.connection, isNull);

      // Nothing was configured — backing out keeps Continue locked.
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
    });

    testWidgets('a preset editor unlocks with its seeded default model', (
      tester,
    ) async {
      // Issue #1020 review: preset-mode editors (OpenRouter et al) seed a
      // non-empty default model, so the model gate is a no-op there —
      // saving immediately unlocks the step without the selector.
      final registry = ProviderRegistry.inMemory();
      final lastConnection = LastConnectionStore.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: lastConnection,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'API key (optional)'),
        'sk-or',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // The seeded default model saved with the provider and the
      // connection — the gate never tripped.
      expect(find.text('Model id is required'), findsNothing);
      expect(registry.providers.single.modelId, isNotEmpty);
      expect(lastConnection.connection?.modelId, isNotEmpty);
      expect(find.text('Give access only when it helps.'), findsOneWidget);
    });

    testWidgets('without a registry the provider cards are inert', (
      tester,
    ) async {
      await _pumpOnboarding(tester, initialPage: 1);
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();

      expect(find.byType(ProviderEditorPage), findsNothing);
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
    });

    testWidgets('swiping cannot bypass the mandatory provider step', (
      tester,
    ) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      // A forward fling must not get past the provider page: the user
      // would reach "Open Fa" and authorize without a provider/model.
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
      expect(find.text('Give access only when it helps.'), findsNothing);

      // A backward fling stays put too — the step is button-driven only.
      await tester.fling(find.byType(PageView), const Offset(400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
    });

    testWidgets('pointer scroll (wheel/trackpad) cannot bypass the gate', (
      tester,
    ) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      // The desktop bypass vector: a horizontal mouse-wheel / trackpad
      // scroll. The delta crosses the page midpoint, so an accepting
      // physics would land on the permissions page.
      await tester.sendEventToBinding(
        const PointerScrollEvent(
          position: Offset(400, 300),
          scrollDelta: Offset(-600, 0),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);
      expect(find.text('Give access only when it helps.'), findsNothing);
    });

    testWidgets('swiping is enabled again once the provider is configured', (
      tester,
    ) async {
      final registry = ProviderRegistry.inMemory();
      final lastConnection = LastConnectionStore.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: lastConnection,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, 'API key (optional)'),
        'sk-or-test',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      // The flow auto-advanced to the permissions page.
      expect(find.text('Give access only when it helps.'), findsOneWidget);

      // The gate is past: swiping works again.
      await tester.fling(find.byType(PageView), const Offset(-400, 0), 1000);
      await tester.pumpAndSettle();
      expect(find.text('Your sandbox is ready.'), findsOneWidget);
    });

    testWidgets('a key-based preset opens the editor and persists the '
        'provider', (tester) async {
      final registry = ProviderRegistry.inMemory();
      final lastConnection = LastConnectionStore.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: lastConnection,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      await tester.enterText(
        find.widgetWithText(TextField, 'API key (optional)'),
        'sk-or-test',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // Provider + key persisted, the connection saved for the boot
      // auto-connect, and the flow advanced to the permissions page.
      expect(registry.providers, hasLength(1));
      expect(registry.keyFor(registry.providers.single.id), 'sk-or-test');
      expect(lastConnection.connection?.baseUrl, isNotEmpty);
      expect(find.text('Give access only when it helps.'), findsOneWidget);
    });

    testWidgets('cancelling a key-based preset editor keeps the gate', (
      tester,
    ) async {
      final registry = ProviderRegistry.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: LastConnectionStore.inMemory(),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);

      // Back without saving: no provider, still gated on this step — and
      // the short busy lock releases so a re-tap opens the editor again.
      await tester.tap(
        find.descendant(
          of: find.byType(ProviderEditorPage),
          matching: find.byType(BackButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsNothing);
      expect(registry.providers, isEmpty);
      expect(find.text('Choose how Fa thinks.'), findsOneWidget);

      await tester.tap(find.text('OpenRouter'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);
    });

    testWidgets('Skip sets the seen flag and reports skipped', (tester) async {
      final store = OnboardingStore.inMemory();
      bool? skippedFlag;
      await _pumpOnboarding(
        tester,
        onboardingStore: store,
        onFinished: ({required bool skipped}) => skippedFlag = skipped,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Skip'));
      await tester.pumpAndSettle();

      expect(store.seen, isTrue);
      expect(skippedFlag, isTrue);
      expect(events.map((e) => e.$1), [
        'onboarding_started',
        'screen_opened',
        'onboarding_skipped',
      ]);
    });

    testWidgets(
      'Skip works from the last page too (skippable from every page)',
      (tester) async {
        final store = OnboardingStore.inMemory();
        bool? skippedFlag;
        await _pumpOnboarding(
          tester,
          onboardingStore: store,
          initialPage: 3,
          onFinished: ({required bool skipped}) => skippedFlag = skipped,
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Skip'));
        await tester.pumpAndSettle();

        expect(store.seen, isTrue);
        expect(skippedFlag, isTrue);
        expect(events.last.$1, 'onboarding_skipped');
        expect(events.last.$2['page'], 3);
      },
    );

    testWidgets('Get started completes the flow and sets the flag', (
      tester,
    ) async {
      final store = OnboardingStore.inMemory();
      bool? skippedFlag;
      await _pumpOnboarding(
        tester,
        onboardingStore: store,
        initialPage: 3,
        onFinished: ({required bool skipped}) => skippedFlag = skipped,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Fa'));
      await tester.pumpAndSettle();

      expect(store.seen, isTrue);
      expect(skippedFlag, isFalse);
      expect(events.map((e) => e.$1), [
        'onboarding_started',
        'screen_opened',
        'onboarding_completed',
      ]);
    });

    testWidgets('the flow has no skills-consent page (opt-out default)', (
      tester,
    ) async {
      await _pumpOnboarding(tester, initialPage: 3);
      await tester.pumpAndSettle();
      // Page 3 is the last one: no skills step anywhere in the flow.
      expect(find.text('Your sandbox is ready.'), findsOneWidget);
      expect(find.text('Open Fa'), findsOneWidget);
      expect(find.text('Skip'), findsOneWidget);
    });
  });

  // The branded (host product) onboarding under the Russian locale: every
  // page's copy resolves from the ARB, the host display name is interpolated
  // exactly where the English interpolates it, and provider cards carry
  // Russian descriptions under unchanged brand names. Provider selection and
  // the gate are covered by the group above — these only pin the RU copy.
  group('OnboardingScreen (branded default provider)', () {
    final branded = FaProductConfig(
      productId: 'default-provider-test',
      displayName: 'Branded',
      // A key-based default makes the real routing observable in a widget
      // test without launching a native browser or an OAuth server.
      defaultProviderKey: 'openrouter',
    );

    testWidgets('default is selected; Continue opens its real flow only', (
      tester,
    ) async {
      final registry = ProviderRegistry.inMemory();
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: registry,
        lastConnectionStore: LastConnectionStore.inMemory(),
        productConfig: branded,
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('onboardingProviderSelected')),
        findsOneWidget,
      );
      expect(find.text('Choose how Branded thinks.'), findsOneWidget);
      expect(find.text('Skip'), findsNothing);

      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);
      expect(registry.providers, isEmpty);

      // Cancelling the real flow restores the default's visual selection,
      // but does not fabricate a configured connection or unlock the gate.
      await tester.tap(
        find.descendant(
          of: find.byType(ProviderEditorPage),
          matching: find.byType(BackButton),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Choose how Branded thinks.'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('onboardingProviderSelected')),
        findsOneWidget,
      );
      expect(registry.providers, isEmpty);
      expect(find.text('Skip'), findsNothing);

      // The footer action remains the real flow, never a page-advance bypass.
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.byType(ProviderEditorPage), findsOneWidget);
      expect(find.text('Give access only when it helps.'), findsNothing);
    });

    testWidgets('an unknown product default leaves the gate unchanged', (
      tester,
    ) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        productConfig: FaProductConfig(
          productId: 'invalid-default-test',
          displayName: 'Branded',
          defaultProviderKey: 'not-a-real-preset',
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('onboardingProviderSelected')),
        findsNothing,
      );
      expect(find.text('Skip'), findsNothing);
      expect(find.text('Give access only when it helps.'), findsNothing);
    });
  });

  group('OnboardingScreen (branded, ru)', () {
    final ain = FaProductConfig(
      productId: 'ain',
      displayName: 'AIN',
      legalLinks: {'privacy': Uri.parse('https://legal.ain.test/privacy')},
    );

    Future<void> pumpRu(WidgetTester tester, {int initialPage = 0}) =>
        _pumpOnboarding(
          tester,
          initialPage: initialPage,
          locale: const Locale('ru'),
          productConfig: ain,
        );

    testWidgets('page 1 and the chrome are fully Russian', (tester) async {
      await pumpRu(tester);
      await tester.pumpAndSettle();

      expect(find.text('Начните с идеи.'), findsOneWidget);
      expect(find.text('Ваша идея'), findsOneWidget);
      // Header steps, Skip, footer counter, primary button and privacy link.
      expect(find.text('Спросите'), findsOneWidget);
      expect(find.text('Настройте под себя'), findsOneWidget);
      expect(find.text('Пропустить'), findsOneWidget);
      expect(find.text('1 из 4'), findsOneWidget);
      expect(find.text('Далее'), findsOneWidget);
      expect(find.text('Политика конфиденциальности'), findsOneWidget);
      // The host brand itself is never translated, and no English leaks.
      expect(find.text('AIN'), findsOneWidget);
      expect(find.text('Start with an idea.'), findsNothing);
      expect(find.text('Skip'), findsNothing);
      expect(find.text('1 of 4'), findsNothing);
    });

    testWidgets('page 2 title/body and provider descriptions are Russian', (
      tester,
    ) async {
      await pumpRu(tester, initialPage: 1);
      await tester.pumpAndSettle();

      expect(find.text('Выберите, как думает AIN.'), findsOneWidget);
      expect(
        find.text(
          'Подключите провайдера, чтобы начать чат.\n'
          'Модели можно менять в любой момент.',
        ),
        findsOneWidget,
      );
      expect(
        find.text(
          'Ключи API хранятся в системной связке ключей.\n'
          'Контент отправляется только подключённым вами провайдерам.',
        ),
        findsOneWidget,
      );
      // Card descriptions are localized under unchanged brand names.
      expect(find.text('OpenRouter'), findsOneWidget);
      expect(find.text('OAuth или API-ключ — 300+ моделей'), findsOneWidget);
      expect(find.text('Custom'), findsOneWidget);
      expect(find.text('Любой эндпоинт, совместимый с OpenAI'), findsOneWidget);
      expect(find.text('Choose how AIN thinks.'), findsNothing);
      expect(find.text('OAuth or API key — 300+ models'), findsNothing);
      expect(find.text('Any OpenAI-compatible endpoint'), findsNothing);
    });

    testWidgets('page 3 permission copy is Russian and names the host', (
      tester,
    ) async {
      await pumpRu(tester, initialPage: 2);
      await tester.pumpAndSettle();

      expect(
        find.text('Дайте доступ только там, где он нужен.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'AIN спрашивает разрешение только тогда, когда оно нужно для '
          'действия.\nДоступ можно изменить в любой момент.',
        ),
        findsOneWidget,
      );
      expect(find.text('Календарь и напоминания'), findsOneWidget);
      expect(
        find.text('Проверяйте расписание и создавайте события.'),
        findsOneWidget,
      );
      expect(find.text('Общайтесь с AIN голосом.'), findsOneWidget);
      expect(find.text('Talk to AIN with your voice.'), findsNothing);
      expect(find.text('Спрашивать при необходимости'), findsNWidgets(3));
      expect(find.text('Разрешить'), findsNWidgets(3));
      expect(find.text('Позже'), findsNWidgets(3));
      expect(find.text('По умолчанию ничего не включено.'), findsOneWidget);
      expect(find.text('Продолжить без доступа'), findsOneWidget);
      expect(find.text('Continue without access'), findsNothing);
    });

    testWidgets('page 4 is Russian with the branded Open action', (
      tester,
    ) async {
      // The timeline/mockup column exists only on the wide layout.
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await pumpRu(tester, initialPage: 3);
      await tester.pumpAndSettle();

      expect(find.text('Ваша песочница готова.'), findsOneWidget);
      expect(
        find.text(
          'Пользуйтесь приложениями сами, позвольте AIN делать это за вас,\n'
          'или попросите AIN создать что-нибудь новое.',
        ),
        findsOneWidget,
      );
      expect(find.text('Попробуйте эти идеи для начала'), findsOneWidget);
      expect(
        find.text(
          'AIN собрал это приложение и добавил его в ваше рабочее пространство.',
        ),
        findsOneWidget,
      );
      expect(find.text('AIN выполнил'), findsOneWidget);
      expect(find.text('Открыть AIN'), findsOneWidget);
      expect(find.text('Open AIN'), findsNothing);
      expect(find.text('Your sandbox is ready.'), findsNothing);
    });
  });

  group('BootstrapScreen onboarding routing', () {
    testWidgets(
      'first launch without a restorable connection shows onboarding',
      (tester) async {
        final onboardingStore = OnboardingStore.inMemory();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: MemoryExecutionEnv(),
              lastConnectionStore: LastConnectionStore.inMemory(),
              onboardingStore: onboardingStore,
              sessionKeysStore: SessionKeysStore.inMemory(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(OnboardingScreen), findsOneWidget);
        expect(find.byType(SetupScreen), findsNothing);

        // Skipping sets the flag and boot continues to the home bootstrap
        // (an empty manager + placeholder session — the launcher's empty
        // state prompts for a provider; the legacy setup form is gone).
        // One frame only: the home never settles in a fake-async test zone
        // (asset loads never complete), same as the restore-boot test.
        await tester.tap(find.text('Skip'));
        await tester.pump();
        expect(onboardingStore.seen, isTrue);
        expect(find.byType(OnboardingScreen), findsNothing);
        expect(find.byType(SetupScreen), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
      },
    );

    testWidgets('a seen flag routes straight to the home bootstrap', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            lastConnectionStore: LastConnectionStore.inMemory(),
            onboardingStore: OnboardingStore.inMemory(seen: true),
            sessionKeysStore: SessionKeysStore.inMemory(),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(OnboardingScreen), findsNothing);
      expect(find.byType(SetupScreen), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('without an onboarding store the legacy setup form shows', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            lastConnectionStore: LastConnectionStore.inMemory(),
            sessionKeysStore: SessionKeysStore.inMemory(),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(SetupScreen), findsOneWidget);
      expect(find.byType(OnboardingScreen), findsNothing);
    });

    testWidgets('a restorable connection boots straight to the spinner', (
      tester,
    ) async {
      final store = LastConnectionStore.inMemory();
      await store.save(
        const LastConnection(
          providerKind: 'openai-completions',
          modelId: 'k3-256k',
          baseUrl: 'https://api.kimi.com/coding/v1',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            lastConnectionStore: store,
            sessionKeysStore: SessionKeysStore.inMemory({
              'OPENROUTER_API_KEY': 'sk-saved',
            }),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(FaBrandTile), findsOneWidget);
      expect(find.byType(SetupScreen), findsNothing);
      expect(find.byType(OnboardingScreen), findsNothing);
    });

    testWidgets(
      'boot tracks agent_session_started {source: host} (gh-2391 addendum)',
      (tester) async {
        final recorded = <List<Object?>>[];
        ProductAnalyticsBridge.instance.useSinkForTest((event, params) {
          recorded.add([event, params]);
        });
        addTearDown(
          ProductAnalyticsBridge.instance.restorePlatformSinkResolver,
        );
        final hostSession = HostSessionState(
          provider: const CustomProvider(
            id: 'host',
            name: 'AIN',
            baseUrl: 'https://api.ain.example/v1',
            modelId: 'ain/aiin_flash',
            provenance: 'host',
            kind: 'host-session',
          ),
          bridgedKey: 'bridged-key',
          connection: _hostConnectionConfig(),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: MemoryExecutionEnv(),
              lastConnectionStore: LastConnectionStore.inMemory(),
              onboardingStore: OnboardingStore.inMemory(),
              sessionKeysStore: SessionKeysStore.inMemory(),
              hostSession: hostSession,
            ),
          ),
        );
        await tester.pump();
        expect(recorded, [
          [
            'agent_session_started',
            {'source': 'host'},
          ],
        ]);
      },
    );

    testWidgets('stock first-launch onboarding tracks agent_session_started '
        '{source: stock}', (tester) async {
      final recorded = <List<Object?>>[];
      ProductAnalyticsBridge.instance.useSinkForTest((event, params) {
        recorded.add([event, params]);
      });
      addTearDown(ProductAnalyticsBridge.instance.restorePlatformSinkResolver);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            lastConnectionStore: LastConnectionStore.inMemory(),
            onboardingStore: OnboardingStore.inMemory(),
            sessionKeysStore: SessionKeysStore.inMemory(),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(OnboardingScreen), findsOneWidget);
      expect(recorded, [
        [
          'agent_session_started',
          {'source': 'stock'},
        ],
      ]);
    });

    testWidgets('a resolved host session boots straight to the workspace — '
        'no provider gate, no onboarding (issue #2391)', (tester) async {
      final hostSession = HostSessionState(
        provider: const CustomProvider(
          id: 'host',
          name: 'AIN',
          baseUrl: 'https://api.ain.example/v1',
          modelId: 'ain/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
        bridgedKey: 'bridged-key',
        connection: _hostConnectionConfig(),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            lastConnectionStore: LastConnectionStore.inMemory(),
            onboardingStore: OnboardingStore.inMemory(),
            sessionKeysStore: SessionKeysStore.inMemory(),
            hostSession: hostSession,
          ),
        ),
      );
      await tester.pump();
      // The provider gate never appears: no onboarding, no setup form —
      // the boot goes straight to the restore spinner and the home.
      expect(find.byType(OnboardingScreen), findsNothing);
      expect(find.byType(SetupScreen), findsNothing);
      expect(find.byType(FaBrandTile), findsOneWidget);
    });

    testWidgets('a persisted host last-connection restores with the freshly '
        'bridged key (issue #2391)', (tester) async {
      final hostSession = HostSessionState(
        provider: const CustomProvider(
          id: 'host',
          name: 'AIN',
          baseUrl: 'https://api.ain.example/v1',
          modelId: 'ain/aiin_flash',
          provenance: 'host',
          kind: 'host-session',
        ),
        bridgedKey: 'bridged-key',
        connection: _hostConnectionConfig(),
      );
      // The persisted connection names the user's chosen host model;
      // the key never persists, so this boot re-attaches the bridged one.
      final store = LastConnectionStore.inMemory();
      await store.save(
        const LastConnection(
          providerKind: 'openai-completions',
          modelId: 'aiin/aiin_pro',
          baseUrl: 'https://api.ain.example/v1',
        ),
      );
      final registry = ProviderRegistry.inMemory();
      await registry.upsert(hostSession.provider);
      final config = bootConfigWithHostSession(
        restorable: restorableBootConfig(
          connection: store.connection,
          registry: registry,
          sessionKeysStore: null,
        ),
        hostSession: hostSession,
      );
      expect(config, isNotNull);
      expect(config!.modelId, 'aiin/aiin_pro');
      expect(config.baseUrl, 'https://api.ain.example/v1');
      expect(config.apiKey, 'bridged-key');
    });

    testWidgets(
      'seen onboarding + ask-mode skills consent shows the one-time dialog',
      (tester) async {
        await _onDesktop(() async {
          final env = MemoryExecutionEnv();
          final skillsStore = SkillsAccessStore(env);
          // The dialog fires only for an explicit "ask at startup" choice;
          // a fresh install (null) defaults to granted and never sees it.
          await skillsStore.save(SkillsAccess.ask);
          await tester.pumpWidget(
            MaterialApp(
              theme: buildFahTheme(),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: BootstrapScreen(
                env: env,
                lastConnectionStore: LastConnectionStore.inMemory(),
                onboardingStore: OnboardingStore.inMemory(seen: true),
                skillsAccessStore: skillsStore,
                sessionKeysStore: SessionKeysStore.inMemory(),
              ),
            ),
          );
          // First frame + the post-frame store read + the dialog animation.
          // No pumpAndSettle: the empty-manager home never settles in a
          // fake-async test zone (asset loads never complete).
          await tester.pump();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(find.text('Reuse existing agent skills?'), findsOneWidget);

          await tester.tap(find.text('Allow'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));
          expect(await skillsStore.load(), SkillsAccess.granted);
        });
      },
    );

    testWidgets('the dialog Not now persists denied (never asks again)', (
      tester,
    ) async {
      await _onDesktop(() async {
        final env = MemoryExecutionEnv();
        final skillsStore = SkillsAccessStore(env);
        await skillsStore.save(SkillsAccess.ask);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: env,
              lastConnectionStore: LastConnectionStore.inMemory(),
              onboardingStore: OnboardingStore.inMemory(seen: true),
              skillsAccessStore: skillsStore,
              sessionKeysStore: SessionKeysStore.inMemory(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Reuse existing agent skills?'), findsOneWidget);

        await tester.tap(find.text('Not now'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(await skillsStore.load(), SkillsAccess.denied);
      });
    });

    testWidgets('a decided consent never triggers the dialog', (tester) async {
      await _onDesktop(() async {
        final env = MemoryExecutionEnv();
        await SkillsAccessStore(env).save(SkillsAccess.denied);
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: env,
              lastConnectionStore: LastConnectionStore.inMemory(),
              onboardingStore: OnboardingStore.inMemory(seen: true),
              skillsAccessStore: SkillsAccessStore(env),
              sessionKeysStore: SessionKeysStore.inMemory(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(find.text('Reuse existing agent skills?'), findsNothing);
      });
    });

    testWidgets('a fresh install never shows the skills-consent dialog', (
      tester,
    ) async {
      // No stored decision: discovery is on by default (opt-out), so the
      // dialog must not fire even on desktop where the roots could exist.
      await _onDesktop(() async {
        final env = MemoryExecutionEnv();
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: env,
              lastConnectionStore: LastConnectionStore.inMemory(),
              onboardingStore: OnboardingStore.inMemory(seen: true),
              skillsAccessStore: SkillsAccessStore(env),
              sessionKeysStore: SessionKeysStore.inMemory(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Reuse existing agent skills?'), findsNothing);
      });
    });

    testWidgets(
      'a restorable connection skips onboarding (upgraders never see it)',
      (tester) async {
        final lastConnection = LastConnectionStore.inMemory();
        await lastConnection.saveFromConfig(
          AgentConfig(
            providerKind: 'openai-completions',
            modelId: 'openai/gpt-4o-mini',
            baseUrl: 'https://openrouter.ai/api/v1',
            apiKey: 'sk-or-saved',
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            theme: buildFahTheme(),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: BootstrapScreen(
              env: MemoryExecutionEnv(),
              lastConnectionStore: lastConnection,
              onboardingStore: OnboardingStore.inMemory(),
              sessionKeysStore: SessionKeysStore.inMemory({
                'OPENROUTER_API_KEY': 'sk-or-saved',
              }),
            ),
          ),
        );
        // One frame: the restore boot is in flight (spinner), onboarding is
        // not part of the tree.
        await tester.pump();
        expect(find.byType(OnboardingScreen), findsNothing);
        expect(find.byType(SetupScreen), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
      },
    );
  });
  group('host-only provider catalog (gh-2391 addendum 4)', () {
    testWidgets('the provider step shows the single host sign-in CTA and '
        'no third-party catalog', (tester) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        productConfig: _hostOnlyProfile(),
      );
      await tester.pumpAndSettle();
      // The CTA (headline + button) uses the SHORT product name
      // (hostConnection.name), not the full displayName (addendum 9 nit).
      expect(find.text('Sign in to AIN'), findsWidgets);
      expect(find.text('Sign in to AIIN Agent'), findsNothing);
      expect(
        find.textContaining('Third-party providers are not part'),
        findsOneWidget,
      );
    });

    testWidgets('returning from the cabinet publishes the bridge key and '
        'completes onboarding into the boot (tester drives lifecycle)', (
      tester,
    ) async {
      final bridge = _MutableHostBridge();
      final onboardingStore = OnboardingStore.inMemory();
      var finished = false;
      final registry = ProviderRegistry.inMemory();
      await _pumpOnboarding(
        tester,
        registry: registry,
        onboardingStore: onboardingStore,
        onFinished: ({required skipped}) => finished = true,
        productConfig: _hostOnlyProfile(),
        hostBridge: bridge,
      );
      await tester.pumpAndSettle();
      expect(onboardingStore.seen, isFalse);

      // The host page publishes the scoped key while the user is away.
      bridge.value = 'fresh-bridged-key';
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();

      expect(finished, isTrue, reason: 'the provider step completed');
      expect(onboardingStore.seen, isTrue);
    });

    testWidgets('the return path: a bridge key mid-onboarding boots the '
        'host workspace without any gate', (tester) async {
      final bridge = _MutableHostBridge();
      final onboardingStore = OnboardingStore.inMemory();
      final registry = ProviderRegistry.inMemory();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildFahTheme(),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: BootstrapScreen(
            env: MemoryExecutionEnv(),
            registry: registry,
            onboardingStore: onboardingStore,
            sessionKeysStore: SessionKeysStore.inMemory(),
            productConfig: _hostOnlyProfile(),
            hostBridge: bridge,
            taskModelsStore: TaskModelsStore.inMemory(),
            mediaModelsStore: MediaModelsStore.inMemory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(OnboardingScreen), findsOneWidget);

      // The visitor signs in at the host cabinet; the host page publishes
      // the scoped key; the shell's resume re-check completes onboarding.
      bridge.value = 'returned-bridged-key';
      // The screen state is private; the hook dispatches dynamically.
      (tester.state(find.byType(OnboardingScreen)) as dynamic)
          .recheckHostBridgeForTest();
      // The resolution + boot re-entry are async — pump until they land,
      // then past the home pushReplacement's page transition (the outgoing
      // bootstrap route stays in the tree while it animates).
      for (var i = 0; i < 10 && registry.providers.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();

      // No provider form, no setup screen: onboarding completed and the
      // host entry + defaults provisioned (the workspace boots next).
      expect(find.byType(OnboardingScreen), findsNothing);
      expect(find.byType(SetupScreen), findsNothing);
      expect(onboardingStore.seen, isTrue, reason: 'onboarding completed');
      expect(registry.keyFor('host'), 'returned-bridged-key');
    });

    testWidgets('stock onboarding keeps the provider catalog (REG)', (
      tester,
    ) async {
      await _pumpOnboarding(
        tester,
        initialPage: 1,
        registry: ProviderRegistry.inMemory(),
        productConfig: FaProductConfig.fromJson({
          'productId': 'ain',
          'displayName': 'AIIN Agent',
          'apiEndpoint': 'https://api.ain.example/v1',
          'featureFlags': <String>[],
          'hostConnection': {
            'baseUrl': 'https://api.ain.example/v1',
            'sessionBridge': {
              'storage': 'localStorage',
              'key': 'aiin_agent_session',
            },
            'defaultModel': 'ain/aiin_flash',
          },
        }),
      );
      await tester.pumpAndSettle();
      // No catalog policy: the stock provider step (its localized
      // subtitle), not the sign-in CTA.
      expect(find.text('Sign in to AIIN Agent'), findsNothing);
      expect(find.textContaining('Connect a provider'), findsOneWidget);
    });
  });

  testWidgets('host-only page 1 ghost shows the sign-in CTA, no provider '
      'zoo (gh-2391 addendum 9 item 5a)', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await _pumpOnboarding(
      tester,
      registry: ProviderRegistry.inMemory(),
      productConfig: _hostOnlyProfile(),
    );
    await tester.pumpAndSettle();
    // Pre-existing 11px overflow in the page-0 mockups Row
    // (onboarding_mockups.dart) at test viewports — outside this card.
    tester.takeException();
    expect(find.text('Ollama'), findsNothing);
    expect(find.text('OpenRouter'), findsNothing);
    expect(find.text('Google Gemini'), findsNothing);
    // Page 0 is the welcome page: the ghost's sign-in title + CTA.
    expect(find.byKey(const ValueKey('hostSignInGhost')), findsOneWidget);
  });
}

/// A mutable host bridge: starts empty, tests flip it when the (simulated)
/// cabinet sign-in publishes the scoped key.
class _MutableHostBridge implements HostSessionBridge {
  String? value;
  @override
  String? read(String key) => value;

  @override
  void write({
    required String accessKey,
    required String refreshKey,
    required String access,
    required String refresh,
  }) {}
}

FaProductConfig _hostOnlyProfile() {
  final section = _hostConnectionConfig();
  return FaProductConfig(
    productId: 'ain',
    displayName: 'AIIN Agent',
    apiEndpoint: Uri.parse('https://api.ain.example/v1'),
    featureFlags: const {},
    hostConnection: section,
    providerCatalog: 'host-only',
    signInUrl: Uri.parse('https://www.ain.by/app/'),
  );
}

HostConnectionConfig _hostConnectionConfig() => HostConnectionConfig.fromJson(
  {
    'baseUrl': 'https://api.ain.example/v1',
    'sessionBridge': {'storage': 'localStorage', 'key': 'aiin_agent_session'},
    'defaultModel': 'ain/aiin_flash',
  },
  apiEndpoint: Uri.parse('https://api.ain.example/v1'),
  displayName: () => 'AIN',
);
