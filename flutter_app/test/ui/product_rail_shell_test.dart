// Copyright (c) 2026, the Flutter Agent Harness authors.

/// gh-2567: the branded product rail in the wide shell — brand logo tile +
/// custom link entries in the rail (honouring `brand.logoClick`), the chat
/// header dropping the brand block, and stock Fa untouched (REG).
library;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/main.dart' show faHomeScreen;
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/app_theme.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

final class _RecordingUrlLauncher extends UrlLauncherPlatform {
  final launches = <(String, LaunchOptions)>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    launches.add((url, options));
    return true;
  }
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

Future<void> _pumpShell(
  WidgetTester tester, {
  required FaProductConfig productConfig,
}) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final env = MemoryExecutionEnv();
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

/// The AIIN-shaped rail profile: brand, two custom links, stock filters.
FaProductConfig _railProfile({
  Object? logoClick,
  List<Object?>? rail,
}) => FaProductConfig.fromJson({
  'productId': 'ain',
  'displayName': 'AIN',
  'featureFlags': <Object?>[],
  if (logoClick != null)
    'brand': {'logoClick': logoClick},
  'rail':
      rail ??
      [
        {'type': 'brand'},
        {
          'type': 'link',
          'label': 'Pricing',
          'url': 'https://ain.example/pricing',
          'icon': 'payments',
        },
        {
          'type': 'link',
          'label': 'Docs',
          'url': 'https://ain.example/docs',
        },
        {'type': 'sessionFilters'},
      ],
});

void main() {
  late _RecordingUrlLauncher launcher;
  late UrlLauncherPlatform previousLauncher;

  setUp(() {
    launcher = _RecordingUrlLauncher();
    previousLauncher = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = launcher;
  });

  tearDown(() {
    UrlLauncherPlatform.instance = previousLauncher;
  });

  testWidgets('AC1: branded rail renders logo tile + links + stock filters; '
      'the header keeps only the title', (tester) async {
    await _pumpShell(tester, productConfig: _railProfile());

    // Rail: brand tile, custom links in order, stock filters below.
    expect(find.byKey(const ValueKey('productRailBrandRow')), findsOneWidget);
    expect(find.byKey(const ValueKey('productRailLink-0')), findsOneWidget);
    expect(find.byKey(const ValueKey('productRailLink-1')), findsOneWidget);
    expect(find.text('Pricing'), findsOneWidget);
    expect(find.text('Docs'), findsOneWidget);
    final link1 = tester.getRect(
      find.byKey(const ValueKey('productRailLink-0')),
    );
    final link2 = tester.getRect(
      find.byKey(const ValueKey('productRailLink-1')),
    );
    final filters = tester.getRect(
      find.byKey(const ValueKey('chatFilter-all')).first,
    );
    expect(link2.top, greaterThan(link1.top));
    expect(filters.top, greaterThanOrEqualTo(link2.bottom));

    // Header: the brand tile and the header links moved OUT.
    expect(find.byKey(const ValueKey('wideShellFaBrand')), findsNothing);
    expect(find.byKey(const ValueKey('productHeaderLink-0')), findsNothing);
    expect(
      find.byKey(const ValueKey('productHeaderActions')),
      findsOneWidget,
      reason: 'the header actions slot collapses to an empty shrink',
    );
  });

  testWidgets('AC2: logoClick chat reveals the chat without duplicate '
      'creation (E5: repeated taps stay stable)', (tester) async {
    await _pumpShell(tester, productConfig: _railProfile());

    await tester.tap(find.byKey(const ValueKey('productRailBrandRow')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('productRailBrandRow')));
    await tester.pumpAndSettle();

    expect(launcher.launches, isEmpty);
    expect(find.byKey(const ValueKey('productRailBrandRow')), findsOneWidget);
    expect(find.byKey(const ValueKey('messengerNavRail')), findsOneWidget);
  });

  testWidgets('AC2: logoClick {url} opens the URL in an external browser', (
    tester,
  ) async {
    await _pumpShell(
      tester,
      productConfig: _railProfile(
        logoClick: {'url': 'https://ain.example/home'},
      ),
    );

    await tester.tap(find.byKey(const ValueKey('productRailBrandRow')));
    await tester.pump();
    expect(launcher.launches, hasLength(1));
    final (url, options) = launcher.launches.single;
    expect(url, 'https://ain.example/home');
    expect(options.mode, PreferredLaunchMode.externalApplication);
    expect(options.webOnlyWindowName, '_blank');
  });

  testWidgets('AC2: logoClick none is inert — no launch, no navigation', (
    tester,
  ) async {
    await _pumpShell(tester, productConfig: _railProfile(logoClick: 'none'));

    final row = find.byKey(const ValueKey('productRailBrandRow'));
    expect(row, findsOneWidget);
    await tester.tap(row, warnIfMissed: false);
    await tester.pump();
    expect(launcher.launches, isEmpty);
    expect(
      find.descendant(of: row, matching: find.byType(InkWell)),
      findsNothing,
      reason: 'no gesture recognizer is attached for logoClick=none',
    );
  });

  testWidgets('AC2/UT: rail link entries launch their exact URL externally', (
    tester,
  ) async {
    await _pumpShell(tester, productConfig: _railProfile());

    await tester.tap(find.byKey(const ValueKey('productRailLink-0')));
    await tester.pump();
    expect(launcher.launches.single.$1, 'https://ain.example/pricing');

    await tester.tap(find.byKey(const ValueKey('productRailLink-1')));
    await tester.pump();
    expect(launcher.launches, hasLength(2));
    expect(launcher.launches.last.$1, 'https://ain.example/docs');
  });

  testWidgets('REG: stock Fa keeps the header brand and has no rail rows', (
    tester,
  ) async {
    await _pumpShell(tester, productConfig: FaProductConfig.stock);

    expect(find.byKey(const ValueKey('wideShellFaBrand')), findsOneWidget);
    expect(find.byKey(const ValueKey('productRailBrandRow')), findsNothing);
    expect(find.byKey(const ValueKey('chatFilter-all')), findsWidgets);
  });
}
