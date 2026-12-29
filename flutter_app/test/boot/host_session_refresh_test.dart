// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2719 follow-up (AIN incident 2026-12-29): the web bridge performs the
// host's own refresh when the host's 24h access token expired and the
// cabinet page (the declared refresh owner) is not loaded on /agent/.

import 'dart:convert';

import 'package:fa/boot/host_session_refresh.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final _now = DateTime.utc(2026, 12, 29, 9);

String _jwt({required DateTime expiresAt}) {
  String part(Object o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${part({'alg': 'HS256'})}.'
      '${part({'exp': expiresAt.millisecondsSinceEpoch ~/ 1000})}.sig';
}

final _authBase = Uri.parse('https://auth.aiin.by');

/// A shared_preferences-style storage: values persist as jsonEncode(v).
final class _Store {
  final Map<String, String> values = {};

  String? read(String key) => values[key];

  void write(String key, String value) => values[key] = jsonEncode(value);

  void seed(String key, String value) => values[key] = jsonEncode(value);
}

HostSessionRefresher _refresher(
  _Store store,
  http.Client client, {
  String accessKey = 'flutter.aiinAccess',
  String refreshKey = 'flutter.aiinRefresh',
}) => HostSessionRefresher(
  accessKey: accessKey,
  refreshKey: refreshKey,
  authBaseUrl: _authBase,
  read: store.read,
  write: store.write,
  client: client,
  clock: () => _now,
);

void main() {
  const accessKey = 'flutter.aiinAccess';
  const refreshKey = 'flutter.aiinRefresh';

  test('a fresh stored access token is served with no HTTP call', () async {
    final store = _Store()
      ..seed(accessKey, _jwt(expiresAt: _now.add(const Duration(hours: 3))));
    var calls = 0;
    final refresher = _refresher(
      store,
      MockClient((request) async {
        calls++;
        return http.Response('{}', 200);
      }),
    );

    final token = await refresher.freshAccessToken();

    expect(token, isNotNull);
    expect(token!.access, jsonDecode(store.values[accessKey]!));
    expect(calls, 0);
  });

  test('an expired access token is refreshed and the pair written back', () async {
    final store = _Store()
      ..seed(accessKey, _jwt(expiresAt: _now.subtract(const Duration(hours: 1))))
      ..seed(refreshKey, 'rt-1');
    final freshAccess = _jwt(expiresAt: _now.add(const Duration(hours: 23)));
    final requests = <http.Request>[];
    final refresher = _refresher(
      store,
      MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({'accessToken': freshAccess, 'refreshToken': 'rt-2'}),
          200,
        );
      }),
    );

    final token = await refresher.freshAccessToken();

    expect(requests, hasLength(1));
    expect(requests.single.method, 'POST');
    expect(
      requests.single.url.toString(),
      'https://auth.aiin.by/api/auth/refresh',
    );
    expect(jsonDecode(requests.single.body), {'refreshToken': 'rt-1'});
    expect(token!.access, freshAccess);
    expect(token.expiresAt, _now.add(const Duration(hours: 23)));
    // Single-use refresh: the rotated pair MUST reach the host's storage.
    expect(jsonDecode(store.values[accessKey]!), freshAccess);
    expect(jsonDecode(store.values[refreshKey]!), 'rt-2');
  });

  test('a 401 with the same stored refresh token is a miss (null)', () async {
    final store = _Store()
      ..seed(accessKey, _jwt(expiresAt: _now.subtract(const Duration(hours: 1))))
      ..seed(refreshKey, 'rt-dead');
    var calls = 0;
    final refresher = _refresher(
      store,
      MockClient((request) async {
        calls++;
        return http.Response('{"error":"invalid refresh token"}', 401);
      }),
    );

    expect(await refresher.freshAccessToken(), isNull);
    expect(calls, 1, reason: 'no second attempt for the same token');
    expect(jsonDecode(store.values[refreshKey]!), 'rt-dead');
  });

  test('a 401 retries once with the refresh token another tab rotated in', () async {
    final store = _Store()
      ..seed(accessKey, _jwt(expiresAt: _now.subtract(const Duration(hours: 1))))
      ..seed(refreshKey, 'rt-1');
    final freshAccess = _jwt(expiresAt: _now.add(const Duration(hours: 23)));
    final sent = <String>[];
    final refresher = _refresher(
      store,
      MockClient((request) async {
        final rt = (jsonDecode(request.body) as Map)['refreshToken'] as String;
        sent.add(rt);
        if (rt == 'rt-1') {
          // Another tab (the cabinet) rotated the pair meanwhile.
          store.seed(refreshKey, 'rt-rotated');
          return http.Response('{"error":"invalid refresh token"}', 401);
        }
        return http.Response(
          jsonEncode({'accessToken': freshAccess, 'refreshToken': 'rt-3'}),
          200,
        );
      }),
    );

    final token = await refresher.freshAccessToken();

    expect(sent, ['rt-1', 'rt-rotated']);
    expect(token!.access, freshAccess);
    expect(jsonDecode(store.values[refreshKey]!), 'rt-3');
  });

  test('no stored refresh token means no request and a null answer', () async {
    final store = _Store()
      ..seed(accessKey, _jwt(expiresAt: _now.subtract(const Duration(hours: 1))));
    var calls = 0;
    final refresher = _refresher(
      store,
      MockClient((request) async {
        calls++;
        return http.Response('{}', 200);
      }),
    );

    expect(await refresher.freshAccessToken(), isNull);
    expect(calls, 0);
  });

  test('transport failure, non-200 and malformed bodies are misses', () async {
    for (final client in <http.Client>[
      MockClient((request) async => throw StateError('offline')),
      MockClient((request) async => http.Response('{"error":"boom"}', 500)),
      MockClient((request) async => http.Response('not json', 200)),
      MockClient(
        (request) async => http.Response('{"accessToken":""}', 200),
      ),
    ]) {
      final store = _Store()
        ..seed(
          accessKey,
          _jwt(expiresAt: _now.subtract(const Duration(hours: 1))),
        )
        ..seed(refreshKey, 'rt-1');
      expect(await _refresher(store, client).freshAccessToken(), isNull);
    }
  });
}
