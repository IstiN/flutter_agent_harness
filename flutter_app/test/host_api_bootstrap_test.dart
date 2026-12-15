import 'dart:convert';

import 'package:fa/services/host_api_bootstrap.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

FaProductConfig _product() => FaProductConfig.fromJson({
  'productId': 'ain',
  'displayName': 'AIIN Agent',
  'apiEndpoint': 'https://api.ain.example/v1',
  'featureFlags': <String>[],
  'hostConnection': {
    'name': 'AIIN',
    'baseUrl': 'https://api.ain.example/v1',
    'sessionBridge': {'storage': 'localStorage', 'key': 'session'},
    'defaultModel': 'ain/aiin_flash',
    'tools': {
      'namespace': 'ain',
      'swaggerUrl': 'https://api.ain.example/billing/swagger/doc.json',
    },
  },
});

String _spec({bool empty = false}) => jsonEncode({
  'swagger': '2.0',
  'host': 'api.ain.example',
  'basePath': '/',
  'paths': {
    if (!empty)
      '/v1/balance': {
        'get': {'summary': 'Get caller balance'},
      },
  },
});

void main() {
  test('install registers the generated family and logs its size', () async {
    final bootstrap = HostApiBootstrap(
      client: MockClient((request) async => http.Response(_spec(), 200)),
    );
    final registered = <String>[];
    final logs = <String>[];
    await bootstrap.install(
      _product(),
      register: (tools) => registered.addAll(tools.map((tool) => tool.name)),
      disposed: () => false,
      log: logs.add,
    );
    expect(registered, ['hostapi.ain.get_balance']);
    expect(logs.single, contains('1 Swagger tools installed'));
  });

  test('stock and disposed surfaces never register', () async {
    var calls = 0;
    final bootstrap = HostApiBootstrap(
      client: MockClient((request) async {
        calls++;
        return http.Response(_spec(empty: true), 200);
      }),
    );
    var registrations = 0;
    await bootstrap.install(
      FaProductConfig.stock,
      register: (_) => registrations++,
      disposed: () => false,
      log: (_) {},
    );
    await bootstrap.install(
      _product(),
      register: (_) => registrations++,
      disposed: () => true,
      log: (_) {},
    );
    await bootstrap.install(
      _product(),
      register: (_) => registrations++,
      disposed: () => false,
      log: (_) {},
    );
    expect(registrations, 0);
    expect(
      calls,
      1,
      reason:
          'stock performs no HTTP; both non-stock installs share the cached empty spec',
    );
  });

  test('TTL shares a document and a failed fetch is not cached', () async {
    var now = DateTime.utc(2026, 12, 15);
    var calls = 0;
    final bootstrap = HostApiBootstrap(
      now: () => now,
      client: MockClient((request) async {
        calls++;
        if (calls == 1) return http.Response('offline', 503);
        return http.Response(_spec(), 200);
      }),
    );
    final config = _product().hostConnection!.tools!;
    await expectLater(bootstrap.swaggerDocument(config), throwsStateError);
    await bootstrap.swaggerDocument(config);
    await bootstrap.swaggerDocument(config);
    expect(calls, 2, reason: 'failure + first success + one TTL hit');
    now = now.add(const Duration(minutes: 16));
    await bootstrap.swaggerDocument(config);
    expect(calls, 3, reason: 'TTL expiry refetches');
  });

  test('non-object JSON is contained by install', () async {
    final logs = <String>[];
    final bootstrap = HostApiBootstrap(
      client: MockClient((request) async => http.Response('[]', 200)),
    );
    await bootstrap.install(
      _product(),
      register: (_) => fail('must not register'),
      disposed: () => false,
      log: logs.add,
    );
    expect(logs.single, contains('FormatException'));
  });
}
