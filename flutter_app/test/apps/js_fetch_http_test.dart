// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT-style license that can be
// found in the LICENSE file.

import 'package:fa/apps/js_fetch_http.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'POST carries the JSON body verbatim (rename/top-up payloads)',
    () async {
      final seen = <http.Request>[];
      final client = MockClient((request) async {
        seen.add(request);
        return http.Response('{"ok":true}', 200);
      });

      final body = await fetchJsonViaHttp(
        Uri.parse('https://api.aiin.by/v1/payments/webpay/create'),
        'POST',
        {'Content-Type': 'application/json'},
        '{"package_id":"start"}',
        client,
      );

      expect(body, '{"ok":true}');
      expect(seen.single.method, 'POST');
      expect(seen.single.body, '{"package_id":"start"}');
    },
  );

  test('GET without a body sends an empty body', () async {
    final seen = <http.Request>[];
    final client = MockClient((request) async {
      seen.add(request);
      return http.Response('[]', 200);
    });

    await fetchJsonViaHttp(
      Uri.parse('https://api.aiin.by/v1/models'),
      'GET',
      const {},
      null,
      client,
    );

    expect(seen.single.method, 'GET');
    expect(seen.single.body, isEmpty);
  });
}
