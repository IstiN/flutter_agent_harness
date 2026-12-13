// Copyright (c) 2026, the Flutter Agent Harness authors.

import 'package:fa/ui/widgets/messenger_nav_rail.dart';
import 'package:fa/services/host_balance.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/product_rail.dart';
import 'package:fa_ui/fa_ui.dart' show FaVisualDirection, buildFaTheme;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _wrap(Widget child, {FaProductConfig config = FaProductConfig.stock}) =>
    MaterialApp(
      theme: buildFaTheme(
        direction: FaVisualDirection.nebula,
        brightness: Brightness.dark,
      ),
      home: ProductConfigScope(
        productConfig: config,
        child: Scaffold(body: child),
      ),
    );

FaProductConfig _branded() => FaProductConfig.fromJson(const {
  'productId': 'host',
  'displayName': 'Host Workspace',
  'featureFlags': <Object?>[],
});

void main() {
  group('productRailIcon', () {
    test('maps every declarative icon name to a Material icon', () {
      for (final name in faProductRailIconNames) {
        expect(
          productRailIcon(name),
          isNotNull,
          reason: 'rail icon "$name" must map to a Material icon',
        );
      }
    });

    test('unknown names map to null so the shell can guard', () {
      expect(productRailIcon('not_an_icon'), isNull);
      expect(productRailIcon(null), isNull);
    });
  });

  group('productRailIconData', () {
    test('resolves the declared Material glyph for the narrow dock', () {
      expect(
        productRailIconData(const FaProductMaterialIcon('sell')),
        Icons.sell_outlined,
      );
      expect(
        productRailIconData(const FaProductMaterialIcon('vpn_key')),
        Icons.vpn_key_outlined,
      );
    });

    test('svg artwork and unknown names fall back to the caller glyph', () {
      expect(productRailIconData(const FaProductSvgIconRef('<svg/>')), isNull);
      expect(
        productRailIconData(const FaProductMaterialIcon('not_an_icon')),
        isNull,
      );
      expect(productRailIconData(null), isNull);
    });
  });

  group('ProductRailBalanceRow', () {
    testWidgets(
      'renders the title and the live amount; the row is the top-up',
      (tester) async {
        final controller = HostBalanceController()..debugAmount(500.971502);
        var topUps = 0;
        await tester.pumpWidget(
          _wrap(
            ProductRailBalanceRow(
              entry: FaProductRailBalance(
                topUpUrl: Uri.parse('https://www.aiin.by/app/'),
                title: 'Баланс',
              ),
              controller: controller,
              onTopUp: () => topUps++,
            ),
          ),
        );
        expect(find.text('Баланс'), findsOneWidget);
        expect(find.text('500.97 BYN'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('productRailBalanceRow')));
        expect(topUps, 1);
        controller.dispose();
      },
    );
  });

  group('ProductRailBrandRow', () {
    testWidgets('renders the product brand tile in the rail row geometry', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(const ProductRailBrandRow(), config: _branded()),
      );

      final row = tester.getRect(
        find.byKey(const ValueKey('productRailBrandRow')),
      );
      expect(row.width, MessengerNavRail.width);
      expect(row.height, MessengerNavRail.rowPitch);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('productRailBrandRow')),
          matching: find.byKey(const ValueKey('productBrandImage')),
        ),
        findsNothing,
        reason: 'the deterministic monogram renders without declared assets',
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('productRailBrandRow')),
          matching: find.byKey(const ValueKey('productBrandMonogram')),
        ),
        findsOneWidget,
      );
      final semantics = tester.widget<Semantics>(
        find
            .descendant(
              of: find.byKey(const ValueKey('productRailBrandRow')),
              matching: find.byType(Semantics),
            )
            .first,
      );
      expect(semantics.properties.label, 'Host Workspace');
    });

    testWidgets('tap invokes the handler (logoClick=chat path)', (
      tester,
    ) async {
      var taps = 0;
      await tester.pumpWidget(_wrap(ProductRailBrandRow(onTap: () => taps++)));
      await tester.tap(find.byKey(const ValueKey('productRailBrandRow')));
      expect(taps, 1);
    });

    testWidgets('logoClick=none renders an inert tile with no tap handler', (
      tester,
    ) async {
      await tester.pumpWidget(_wrap(const ProductRailBrandRow()));

      final row = find.byKey(const ValueKey('productRailBrandRow'));
      expect(row, findsOneWidget);
      await tester.tap(row, warnIfMissed: false);
      // No gesture recognizer is attached: nothing to call, no crash.
      expect(
        find.descendant(of: row, matching: find.byType(InkWell)),
        findsNothing,
      );
    });

    testWidgets('rail keeps its width when ONLY the brand is configured '
        '(E1: no collapse)', (tester) async {
      await tester.pumpWidget(
        _wrap(
          MessengerNavRail(
            leadingRows: const [ProductRailBrandRow()],
            destinations: const [],
            settingsLabel: 'Settings',
            onSettingsTap: () {},
          ),
        ),
      );

      final row = tester.getRect(
        find.byKey(const ValueKey('productRailBrandRow')),
      );
      expect(row.width, MessengerNavRail.width);
    });
  });
}
