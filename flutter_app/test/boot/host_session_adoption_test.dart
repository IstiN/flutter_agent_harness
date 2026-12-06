// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Tests for the gh-2657 host-session adoption: the adopted-account parser
// (JWT claims → WalletAccount) and the boot gate (host-only ∧ faNetwork ∧
// no account ∧ sessionAdopt declared).

import 'dart:convert';

import 'package:fa/boot/host_session_adoption.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// A JWT with the given claims and the given expiry offset from [now].
String jwt(
  Map<String, Object?> claims, {
  required DateTime now,
  Duration expiresIn = const Duration(hours: 1),
}) {
  String part(Object o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  claims = {
    ...claims,
    'exp': now.add(expiresIn).millisecondsSinceEpoch ~/ 1000,
  };
  return '${part({'alg': 'HS256', 'typ': 'JWT'})}.${part(claims)}.sig';
}

final _now = DateTime.utc(2026, 6, 1, 12);

/// A bridge over an in-memory map (the localStorage stand-in).
class _MapBridge implements HostSessionBridge {
  _MapBridge([Map<String, String>? values]) : values = values ?? {};
  final Map<String, String> values;
  @override
  String? read(String key) => values[key];
}

FaProductConfig _hostOnlyProduct({required Map<String, Object?> sessionAdopt}) {
  return FaProductConfig.fromJson({
    'productId': 'host-product',
    'displayName': 'Host Workspace',
    'channels': 'host-only',
    'featureFlags': ['faNetwork'],
    'apiEndpoint': 'https://api.example/v1',
    'authEndpoint': 'https://auth.example/authorize',
    'hostConnection': {
      'baseUrl': 'https://api.example/v1',
      'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
      'defaultModel': 'host/flash',
      'sessionAdopt': sessionAdopt,
    },
  });
}

const _adoptKeys = {
  'storage': 'localStorage',
  'accessKey': 'flutter.ainAccess',
  'refreshKey': 'flutter.ainRefresh',
};

void main() {
  setUpAll(() {});

  group('adoptedHostAccount (the parser)', () {
    test('builds the wallet account from a fresh JWT pair', () {
      final access = jwt({
        'sub': 'user-123',
        'email': 'user@example.com',
        'name': 'User',
      }, now: _now);
      final refresh = jwt({'sub': 'user-123'}, now: _now);
      final account = adoptedHostAccount(
        access: access,
        refresh: refresh,
        clock: () => _now,
      );
      expect(account, isNotNull);
      expect(account!.provider, 'host');
      expect(account.login, 'user@example.com');
      expect(account.displayName, 'User');
      expect(account.accessToken, access);
      expect(account.refreshToken, refresh);
      expect(account.accessExpiresAt, _now.add(const Duration(hours: 1)));
    });

    test('login and displayName fall back to sub when claims are absent', () {
      final access = jwt({'sub': 'subject-9'}, now: _now);
      final account = adoptedHostAccount(
        access: access,
        refresh: jwt({'sub': 'subject-9'}, now: _now),
        clock: () => _now,
      );
      expect(account, isNotNull);
      expect(account!.login, 'subject-9');
      expect(account.displayName, '');
    });

    test('expired access token is ignored', () {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      expect(
        adoptedHostAccount(
          access: access,
          refresh: jwt({'sub': 'u'}, now: _now),
          clock: () => _now.add(const Duration(seconds: 1)),
        ),
        isNull,
      );
    });

    test('missing exp claim is rejected (freshness unknowable)', () {
      final claims = {'sub': 'u'};
      final part = base64Url.encode(utf8.encode(jsonEncode(claims)));
      final access = 'e30.$part.sig';
      expect(
        adoptedHostAccount(
          access: access,
          refresh: 'e30.$part.sig',
          clock: () => _now,
        ),
        isNull,
      );
    });

    test('garbage / malformed tokens are ignored', () {
      for (final access in ['', 'not-a-jwt', 'a.b', 'a.b.c', 'x.!!!.y']) {
        expect(
          adoptedHostAccount(
            access: access,
            refresh: jwt({'sub': 'u'}, now: _now),
            clock: () => _now,
          ),
          isNull,
          reason: 'access case: $access',
        );
      }
    });

    test(
      'a corrupt refresh token with a valid access token adopts nothing',
      () {
        // The documented contract: BOTH tokens decode. A pair whose refresh
        // token is garbage would pass the gate here and only die at the
        // first rotation (terminal refresh rejection → the dead-end
        // unauthenticated banner) — so it adopts nothing up front.
        final access = jwt({'sub': 'u'}, now: _now);
        expect(
          adoptedHostAccount(
            access: access,
            refresh: 'not-a-jwt',
            clock: () => _now,
          ),
          isNull,
        );
        expect(
          adoptedHostAccount(access: access, refresh: 'a.b', clock: () => _now),
          isNull,
        );
      },
    );

    test('missing refresh token is rejected (refresh cycle needs it)', () {
      final access = jwt({'sub': 'u'}, now: _now);
      expect(
        adoptedHostAccount(access: access, refresh: '', clock: () => _now),
        isNull,
      );
      expect(
        adoptedHostAccount(access: access, refresh: null, clock: () => _now),
        isNull,
      );
    });

    test('an email-shaped sub is a valid opaque subject (gh-2657 R1)', () {
      // AIN (Auth0/Firebase-style) signs user JWTs with `sub = <email>`; the
      // subject is opaque — only emptiness and control characters ban it.
      final access = jwt({'sub': 'user@example.com'}, now: _now);
      expect(
        adoptedHostAccount(
          access: access,
          refresh: jwt({'sub': 'user@example.com'}, now: _now),
          clock: () => _now,
        ),
        isNotNull,
      );
    });

    test('a subject with control characters adopts nothing', () {
      final access = jwt({'sub': 'bad\u0007sub'}, now: _now);
      expect(
        adoptedHostAccount(
          access: access,
          refresh: jwt({'sub': 'bad\u0007sub'}, now: _now),
          clock: () => _now,
        ),
        isNull,
      );
    });

    test('shared_preferences JSON-quoted values are tolerated', () {
      final access = jwt({'sub': 'u1'}, now: _now);
      final refresh = jwt({'sub': 'u1'}, now: _now);
      // shared_preferences on web stores jsonEncode(value) — quotes included.
      final account = adoptedHostAccount(
        access: '"$access"',
        refresh: '"$refresh"',
        clock: () => _now,
      );
      expect(account, isNotNull);
      expect(account!.accessToken, access);
    });
  });

  group('maybeAdoptHostNetworkSession (the boot gate)', () {
    test('adopts through the bridge when every gate is open', () async {
      final access = jwt({'sub': 'user-123'}, now: _now);
      final bridge = _MapBridge({
        'flutter.ainAccess': access,
        'flutter.ainRefresh': jwt({'sub': 'user-123'}, now: _now),
      });
      final product = _hostOnlyProduct(sessionAdopt: _adoptKeys);
      final manager = NetworkSessionManager(
        baseUrl: Uri.parse('https://network.example'),
        wallet: await KeyWallet.load(MemoryWalletBackend()),
      );
      final account = await maybeAdoptHostNetworkSession(
        productConfig: product,
        sessions: manager,
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNotNull);
      expect(account!.accessToken, access);
    });

    test('stock product (no hostConnection) never reads the bridge', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final account = await maybeAdoptHostNetworkSession(
        productConfig: FaProductConfig.stock,
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNull);
    });

    test('non-host-only channels gate adoption off', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final json = {
        'productId': 'host-product',
        'displayName': 'Host Workspace',
        'featureFlags': ['faNetwork'],
        'apiEndpoint': 'https://api.example/v1',
        'authEndpoint': 'https://auth.example/authorize',
        'hostConnection': {
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
          'defaultModel': 'host/flash',
          'sessionAdopt': _adoptKeys,
        },
      };
      final account = await maybeAdoptHostNetworkSession(
        productConfig: FaProductConfig.fromJson(json),
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNull);
    });

    test('faNetwork flag missing gates adoption off', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final json = {
        'productId': 'host-product',
        'displayName': 'Host Workspace',
        'channels': 'host-only',
        'featureFlags': <Object?>[],
        'apiEndpoint': 'https://api.example/v1',
        'authEndpoint': 'https://auth.example/authorize',
        'hostConnection': {
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
          'defaultModel': 'host/flash',
          'sessionAdopt': _adoptKeys,
        },
      };
      final account = await maybeAdoptHostNetworkSession(
        productConfig: FaProductConfig.fromJson(json),
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNull);
    });

    test('absent sessionAdopt section gates adoption off', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final json = {
        'productId': 'host-product',
        'displayName': 'Host Workspace',
        'channels': 'host-only',
        'featureFlags': ['faNetwork'],
        'apiEndpoint': 'https://api.example/v1',
        'authEndpoint': 'https://auth.example/authorize',
        'hostConnection': {
          'baseUrl': 'https://api.example/v1',
          'sessionBridge': {'storage': 'localStorage', 'key': 'bridge_key'},
          'defaultModel': 'host/flash',
        },
      };
      final account = await maybeAdoptHostNetworkSession(
        productConfig: FaProductConfig.fromJson(json),
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNull);
    });

    test('missing bridge keys adopt nothing', () async {
      final product = _hostOnlyProduct(sessionAdopt: _adoptKeys);
      final account = await maybeAdoptHostNetworkSession(
        productConfig: product,
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: _MapBridge(),
        clock: () => _now,
      );
      expect(account, isNull);
    });

    test('expired stored session adopts nothing', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt(
          {'sub': 'u'},
          now: _now,
          expiresIn: const Duration(),
        ),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final product = _hostOnlyProduct(sessionAdopt: _adoptKeys);
      final account = await maybeAdoptHostNetworkSession(
        productConfig: product,
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: await KeyWallet.load(MemoryWalletBackend()),
        ),
        bridge: bridge,
        clock: () => _now.add(const Duration(seconds: 1)),
      );
      expect(account, isNull);
    });
  });
}
