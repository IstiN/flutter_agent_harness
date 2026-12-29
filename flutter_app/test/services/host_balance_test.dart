// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'package:fake_async/fake_async.dart';
import 'package:fa/services/host_balance.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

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

  group('HostBalanceController.refresh', () {
    final endpoint = Uri.parse('https://api.example/v1/balance');

    test('loads the amount with host headers', () async {
      late http.Request captured;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        headersOverride: (_) => const {'Authorization': 'Bearer test'},
        client: MockClient((request) async {
          captured = request;
          return http.Response('{"balance_micro_byn":500970000}', 200);
        }),
      );
      await controller.refresh();
      expect(captured.headers['Authorization'], 'Bearer test');
      expect(controller.amountByn, closeTo(500.97, 1e-9));
      expect(controller.error, isNull);
      expect(controller.loading, isFalse);
      controller.dispose();
    });

    test('HTTP and malformed-payload failures clear the amount', () async {
      var status = 401;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        headersOverride: (_) => const {},
        client: MockClient((request) async {
          if (status == 200) return http.Response('[]', 200);
          return http.Response('denied', status);
        }),
      );
      controller.debugAmount(12);
      await controller.refresh();
      expect(controller.error, 'HTTP 401');
      expect(controller.amountByn, isNull);
      status = 200;
      await controller.refresh();
      expect(controller.error, 'unparsable balance payload');
      expect(controller.amountByn, isNull);
      controller.dispose();
    });

    test('skips the request when no adopted session is authorized', () async {
      var calls = 0;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        client: MockClient((request) async {
          calls++;
          return http.Response('{"balance_byn":"1.25"}', 200);
        }),
      );
      await controller.refresh();
      expect(calls, 0);
      expect(controller.amountByn, isNull);
      expect(controller.error, isNull);
      controller.dispose();
    });

    test('uses the session token source: no token → no request, a token → '
        'Bearer header (gh-2719 follow-up)', () async {
      var calls = 0;
      String? token;
      late http.Request captured;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        ensureToken: () async => token,
        client: MockClient((request) async {
          calls++;
          captured = request;
          return http.Response('{"balance_byn":"1.25"}', 200);
        }),
      );
      await controller.refresh();
      expect(calls, 0);
      expect(controller.error, isNull);
      token = 'jwt-fresh';
      await controller.refresh();
      expect(calls, 1);
      expect(captured.headers['Authorization'], 'Bearer jwt-fresh');
      expect(controller.amountByn, 1.25);
      controller.dispose();
    });

    test('a 401 forces one credential re-read and retries once', () async {
      final seen = <String>[];
      var refreshCalls = 0;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        ensureToken: () async => 'jwt-stale',
        refreshToken: () async {
          refreshCalls++;
          return 'jwt-fresh';
        },
        client: MockClient((request) async {
          seen.add(request.headers['Authorization'] ?? '');
          return seen.length == 1
              ? http.Response('{"error":"invalid token"}', 401)
              : http.Response('{"balance_byn":"2.5"}', 200);
        }),
      );
      await controller.refresh();
      expect(refreshCalls, 1);
      expect(seen, ['Bearer jwt-stale', 'Bearer jwt-fresh']);
      expect(controller.amountByn, 2.5);
      expect(controller.error, isNull);
      controller.dispose();
    });

    test('a 401 with no fresh credential keeps the HTTP error', () async {
      var calls = 0;
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        ensureToken: () async => 'jwt-stale',
        refreshToken: () async => null,
        client: MockClient((request) async {
          calls++;
          return http.Response('{"error":"invalid token"}', 401);
        }),
      );
      await controller.refresh();
      expect(calls, 1);
      expect(controller.error, 'HTTP 401');
      expect(controller.amountByn, isNull);
      controller.dispose();
    });

    test('transport failure is contained', () async {
      final controller = HostBalanceController(
        endpointOverride: endpoint,
        headersOverride: (_) => const {},
        client: MockClient((request) async => throw StateError('offline')),
      );
      await controller.refresh();
      expect(controller.error, contains('offline'));
      expect(controller.amountByn, isNull);
      expect(controller.loading, isFalse);
      controller.dispose();
    });

    test('auto refresh polls the balance until disposed', () {
      var calls = 0;
      fakeAsync((async) {
        final controller = HostBalanceController(
          endpointOverride: endpoint,
          headersOverride: (_) => const {},
          client: MockClient((request) async {
            calls++;
            return http.Response('{"balance_byn":"1.25"}', 200);
          }),
        );
        controller.startAutoRefresh(interval: const Duration(seconds: 10));
        async.elapse(const Duration(seconds: 31));
        expect(calls, greaterThanOrEqualTo(3));
        expect(controller.amountByn, 1.25);
        controller.dispose();
        async.elapse(const Duration(seconds: 30));
        expect(calls, lessThanOrEqualTo(4));
      });
    });
    test('no configured endpoint performs no request', () async {
      final controller = HostBalanceController(
        client: MockClient((request) async => throw StateError('unexpected')),
      );
      await controller.refresh();
      expect(controller.loading, isFalse);
      expect(controller.amountByn, isNull);
      controller.dispose();
    });
  });
}
