// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'package:fa/services/host_balance.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('HostBalanceController.parseAmountByn', () {
    test('micro units win over the decimal string', () {
      expect(
        HostBalanceController.parseAmountByn({
          'balance_micro_byn': 500971502,
          'balance_byn': '500.971502',
        }),
        closeTo(500.971502, 1e-9),
      );
    });

    test('decimal string and numeric fallbacks parse', () {
      expect(
        HostBalanceController.parseAmountByn({'balance_byn': '12.5'}),
        12.5,
      );
      expect(HostBalanceController.parseAmountByn({'balance_byn': 7}), 7.0);
    });

    test('garbage yields null', () {
      expect(
        HostBalanceController.parseAmountByn({'balance_byn': 'n/a'}),
        isNull,
      );
      expect(HostBalanceController.parseAmountByn({}), isNull);
    });
  });

  group('HostBalanceController.formatBynAmount', () {
    test('two decimals for normal amounts, four for sub-cent remainders', () {
      expect(HostBalanceController.formatBynAmount(500.971502), '500.97 BYN');
      expect(HostBalanceController.formatBynAmount(0), '0.00 BYN');
      expect(HostBalanceController.formatBynAmount(0.004), '0.0040 BYN');
    });
  });

  test('debugAmount drives the rail label', () {
    final controller = HostBalanceController();
    expect(controller.label, '—');
    controller.debugAmount(500.971502);
    expect(controller.label, '500.97 BYN');
    controller.dispose();
  });
}
