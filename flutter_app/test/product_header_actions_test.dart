// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/ui/widgets/messenger_section_header.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart';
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

void main() {
  late _RecordingUrlLauncher launcher;
  late UrlLauncherPlatform previousLauncher;

  setUp(() {
    launcher = _RecordingUrlLauncher();
    previousLauncher = UrlLauncherPlatform.instance;
    UrlLauncherPlatform.instance = launcher;
    FaUiHost.headerActionsBuilder = null;
  });

  tearDown(() {
    UrlLauncherPlatform.instance = previousLauncher;
    FaUiHost.headerActionsBuilder = null;
  });

  Future<void> pumpHeader(
    WidgetTester tester, {
    FaProductConfig config = FaProductConfig.stock,
    double width = 720,
    bool compact = false,
    Locale? locale,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 240);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        theme: buildFaTheme(
          direction: FaVisualDirection.graphite,
          brightness: Brightness.dark,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ProductConfigScope(
          productConfig: config,
          child: Scaffold(
            body: SizedBox(
              width: width,
              child: MessengerSectionHeader(
                title: 'Chats',
                searchController: null,
                searchHint: 'Search',
                onProfile: null,
                onNew: () {},
                compact: compact,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  FaProductConfig configWithLinks() => FaProductConfig.fromJson({
    'productId': 'host',
    'displayName': 'Host',
    'featureFlags': <Object?>[],
    'headerLinks': [
      {
        'label': 'Pricing',
        'labelI18n': {'en': 'Pricing', 'ru': 'Тарифы'},
        'url': ' https://example.com/models?plan=pro ',
        'icon': 'open_in_new',
      },
      {
        'label': 'Docs',
        'labelI18n': {'en': 'Docs', 'ru': 'Документация'},
        'url': 'http://localhost:8080/docs',
      },
    ],
  });

  testWidgets('AC3: two product links follow the logo in declaration order '
      'and launch the exact URL externally in a new web tab', (tester) async {
    await pumpHeader(tester, config: configWithLinks());

    final brand = tester.getCenter(
      find.byKey(const ValueKey('wideShellFaBrand')),
    );
    final pricing = find.byKey(const ValueKey('productHeaderLink-0'));
    final docs = find.byKey(const ValueKey('productHeaderLink-1'));
    expect(pricing, findsOneWidget);
    expect(docs, findsOneWidget);
    expect(tester.getCenter(pricing).dx, greaterThan(brand.dx));
    expect(
      tester.getCenter(docs).dx,
      greaterThan(tester.getCenter(pricing).dx),
    );

    await tester.tap(pricing);
    await tester.pump();
    expect(launcher.launches, hasLength(1));
    final (url, options) = launcher.launches.single;
    expect(url, 'https://example.com/models?plan=pro');
    expect(options.mode, PreferredLaunchMode.externalApplication);
    expect(options.webOnlyWindowName, '_blank');
  });

  testWidgets('product header links resolve RU labels and retain EN defaults', (
    tester,
  ) async {
    await pumpHeader(
      tester,
      config: configWithLinks(),
      locale: const Locale('ru'),
    );
    expect(find.text('Тарифы'), findsOneWidget);
    expect(find.text('Документация'), findsOneWidget);
    expect(find.text('Pricing'), findsNothing);
    expect(find.text('Docs'), findsNothing);

    await pumpHeader(tester, config: configWithLinks());
    expect(find.text('Pricing'), findsOneWidget);
    expect(find.text('Docs'), findsOneWidget);
  });

  testWidgets('AC4: rejected schemes never render or launch', (tester) async {
    final config = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'featureFlags': <Object?>[],
      'headerLinks': [
        {'label': 'JS', 'url': 'javascript:alert(1)'},
        {'label': 'Data', 'url': 'data:text/html,hello'},
        {'label': 'File', 'url': 'file:///etc/passwd'},
        {'label': 'Safe', 'url': 'https://example.com/safe'},
      ],
    }, onWarning: (_) {});
    await pumpHeader(tester, config: config);

    expect(find.text('JS'), findsNothing);
    expect(find.text('Data'), findsNothing);
    expect(find.text('File'), findsNothing);
    expect(find.text('Safe'), findsOneWidget);
    await tester.tap(find.text('Safe'));
    await tester.pump();
    expect(launcher.launches.single.$1, 'https://example.com/safe');
  });

  testWidgets('AC5: a host builder renders a working custom action', (
    tester,
  ) async {
    var pressed = 0;
    FaUiHost.headerActionsBuilder = (context) => [
      IconButton(
        key: const ValueKey('customHeaderAction'),
        onPressed: () => pressed++,
        icon: const Icon(Icons.bolt),
      ),
    ];
    await pumpHeader(tester, config: configWithLinks());

    expect(find.byKey(const ValueKey('customHeaderAction')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('customHeaderAction')));
    expect(pressed, 1);

    await pumpHeader(
      tester,
      config: FaProductConfig.stock,
      width: 360,
      compact: true,
    );
    expect(find.byKey(const ValueKey('customHeaderAction')), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey('productHeaderActionsOverflow')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('customHeaderAction')));
    await tester.pump();
    expect(pressed, 2);
  });

  testWidgets('AC6 + E2 + E5: stock, empty config, and empty builder add no '
      'visible action or placeholder', (tester) async {
    void expectEmptySlot() {
      expect(find.byKey(const ValueKey('productHeaderLink-0')), findsNothing);
      expect(
        find.byKey(const ValueKey('productHeaderActionsOverflow')),
        findsNothing,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('productHeaderActions'))),
        Size.zero,
      );
    }

    await pumpHeader(tester);
    expectEmptySlot();

    FaUiHost.headerActionsBuilder = (_) => const [];
    await pumpHeader(
      tester,
      config: FaProductConfig.fromJson({
        'productId': 'host',
        'displayName': 'Host',
        'featureFlags': <Object?>[],
        'headerLinks': <Object?>[],
      }),
    );
    expectEmptySlot();
  });

  testWidgets('AC7 + E4: 360px collapses actions into leading overflow '
      'without render overflow and long labels ellipsize', (tester) async {
    final config = FaProductConfig.fromJson({
      'productId': 'host',
      'displayName': 'Host',
      'featureFlags': <Object?>[],
      'headerLinks': [
        {
          'label': 'A very long pricing and documentation destination label',
          'url': 'https://example.com/pricing',
        },
        {'label': 'Docs', 'url': 'https://example.com/docs'},
      ],
    });
    await pumpHeader(tester, config: config, width: 360, compact: true);

    expect(find.byKey(const ValueKey('productHeaderLink-0')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.tap(
      find.byKey(const ValueKey('productHeaderActionsOverflow')),
    );
    await tester.pumpAndSettle();
    final longLabel = tester.widget<Text>(
      find.text('A very long pricing and documentation destination label'),
    );
    expect(longLabel.maxLines, 1);
    expect(longLabel.overflow, TextOverflow.ellipsis);
    await tester.tap(find.text('Docs'));
    await tester.pump();
    expect(launcher.launches.single.$1, 'https://example.com/docs');
    expect(tester.takeException(), isNull);
  });
}
