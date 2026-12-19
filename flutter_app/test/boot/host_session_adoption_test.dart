// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// Tests for the gh-2657 host-session adoption and the gh-2683 follow-up:
// the adopted-account parser (JWT claims → WalletAccount), the boot gate
// (host-only ∧ faNetwork ∧ no account ∧ sessionAdopt declared), and the
// adopted-account refresh lifecycle (expired-access adoption + rotation
// write-back).

import 'dart:convert';

import 'package:fa/boot/host_session_adoption.dart';
import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

import '../network/fakes.dart';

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

/// A bridge over an in-memory map (the localStorage stand-in). The write
/// path stores the raw rotated pair — the JSON quoting a real web bridge
/// applies (shared_preferences format) is the web implementation's own
/// concern, and the read path tolerates both forms.
class _MapBridge implements HostSessionBridge {
  _MapBridge([Map<String, String>? values]) : values = values ?? {};
  final Map<String, String> values;
  @override
  String? read(String key) => values[key];

  @override
  void write({
    required String accessKey,
    required String refreshKey,
    required String access,
    required String refresh,
  }) {
    values[accessKey] = access;
    values[refreshKey] = refresh;
  }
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

  group('adoptedHostAccessSecret', () {
    test('exposes the declared key in raw and web-quoted forms', () {
      final product = _hostOnlyProduct(sessionAdopt: _adoptKeys);
      final bridge = _MapBridge({'flutter.ainAccess': 'raw-token'});
      expect(
        adoptedHostAccessSecret(productConfig: product, bridge: bridge),
        'raw-token',
      );
      bridge.values['flutter.ainAccess'] = jsonEncode('quoted-token');
      expect(
        adoptedHostAccessSecret(productConfig: product, bridge: bridge),
        'quoted-token',
      );
    });

    test('stock and empty host sessions expose nothing', () {
      expect(
        adoptedHostAccessSecret(productConfig: FaProductConfig.stock),
        isNull,
      );
      expect(
        adoptedHostAccessSecret(
          productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
          bridge: _MapBridge({'flutter.ainAccess': ' '}),
        ),
        isNull,
      );
    });
  });

  group('withAdoptedHostSessionAuth', () {
    final product = _hostOnlyProduct(sessionAdopt: _adoptKeys);
    final bridge = _MapBridge({'flutter.ainAccess': 'host-jwt'});

    test('attaches the adopted token only inside the host API prefix', () {
      final headers = withAdoptedHostSessionAuth(
        productConfig: product,
        requestUrl: Uri.parse('https://api.example/v1/keys?days=30'),
        headers: const {'Accept': 'application/json'},
        allowed: true,
        bridge: bridge,
      );
      expect(headers, {
        'Accept': 'application/json',
        'Authorization': 'Bearer host-jwt',
      });
    });

    test('keeps tokens out of JS and rejects disallowed or foreign calls', () {
      for (final testCase in [
        (allowed: false, url: 'https://api.example/v1/keys'),
        (allowed: true, url: 'https://api.example/v1x'),
        (allowed: true, url: 'https://evil.example/v1/keys'),
      ]) {
        final headers = withAdoptedHostSessionAuth(
          productConfig: product,
          requestUrl: Uri.parse(testCase.url),
          headers: const {'Accept': 'application/json'},
          allowed: testCase.allowed,
          bridge: bridge,
        );
        expect(headers.containsKey('Authorization'), isFalse);
      }
      final stock = withAdoptedHostSessionAuth(
        productConfig: FaProductConfig.stock,
        requestUrl: Uri.parse('https://api.example/v1/keys'),
        headers: const {},
        allowed: true,
        bridge: bridge,
      );
      expect(stock, isEmpty);
    });

    test('preserves an explicit app Authorization header', () {
      final headers = withAdoptedHostSessionAuth(
        productConfig: product,
        requestUrl: Uri.parse('https://api.example/v1/keys'),
        headers: const {'authorization': 'Bearer app-key'},
        allowed: true,
        bridge: bridge,
      );
      expect(headers, {'authorization': 'Bearer app-key'});
    });
  });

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

    test('expired access with a live refresh adopts, seeding the past expiry '
        '(gh-2683)', () {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      final account = adoptedHostAccount(
        access: access,
        refresh: jwt({'sub': 'u'}, now: _now),
        clock: () => _now.add(const Duration(seconds: 1)),
      );
      expect(account, isNotNull);
      // The past `exp` seeds accessExpiresAt; restoreAccount() then
      // takes the ordinary refresh path immediately.
      expect(account!.accessExpiresAt, _now);
      expect(account.accessToken, access);
    });

    test('an expired refresh adopts nothing, even with a fresh access', () {
      final refresh = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      expect(
        adoptedHostAccount(
          access: jwt({'sub': 'u'}, now: _now),
          refresh: refresh,
          clock: () => _now.add(const Duration(seconds: 1)),
        ),
        isNull,
      );
    });

    test('a refresh without an exp claim adopts nothing', () {
      final claims = {'sub': 'u'};
      final part = base64Url.encode(utf8.encode(jsonEncode(claims)));
      expect(
        adoptedHostAccount(
          access: jwt({'sub': 'u'}, now: _now),
          refresh: 'e30.$part.sig',
          clock: () => _now,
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

    test('a stored session with an EXPIRED refresh adopts nothing', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt(
          {'sub': 'u'},
          now: _now,
          expiresIn: const Duration(),
        ),
        'flutter.ainRefresh': jwt(
          {'sub': 'u'},
          now: _now,
          expiresIn: const Duration(),
        ),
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

    test('an existing wallet account always wins (gh-2683 e)', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(
        WalletAccount(
          provider: 'google',
          login: 'signed-in@example.com',
          displayName: 'Signed In',
          accessToken: 'google-access',
          refreshToken: 'google-refresh',
          accessExpiresAt: _now.subtract(const Duration(days: 1)),
        ),
      );
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now),
      });
      final account = await maybeAdoptHostNetworkSession(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: NetworkSessionManager(
          baseUrl: Uri.parse('https://network.example'),
          wallet: wallet,
        ),
        bridge: bridge,
        clock: () => _now,
      );
      expect(account, isNull);
      expect(wallet.account!.provider, 'google');
    });
  });

  group('adopted-account refresh lifecycle (gh-2683)', () {
    /// The clock at every step below: the stored access token has just
    /// expired, the stored refresh token lives another hour.
    final clock = () => _now.add(const Duration(minutes: 5));

    /// The expired-access/live-refresh pair from the production report,
    /// plus the JWT-shaped pair the fake auth service rotates to (the
    /// bridge write-back stores it, so re-adoption must accept it).
    ({
      String access,
      String refresh,
      WalletAccount account,
      String rotatedAccess,
      String rotatedRefresh,
      String rotatedBody,
    })
    expiredPair() {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      final refresh = jwt({'sub': 'u'}, now: _now);
      final account = adoptedHostAccount(
        access: access,
        refresh: refresh,
        clock: clock,
      );
      final rotatedAccess = jwt(
        {'sub': 'u'},
        now: _now,
        expiresIn: const Duration(hours: 2),
      );
      final rotatedRefresh = jwt(
        {'sub': 'u'},
        now: _now,
        expiresIn: const Duration(days: 30),
      );
      return (
        access: access,
        refresh: refresh,
        account: account!,
        rotatedAccess: rotatedAccess,
        rotatedRefresh: rotatedRefresh,
        rotatedBody: jsonEncode({
          'access_token': rotatedAccess,
          'refresh_token': rotatedRefresh,
          'expires_in': 3600,
        }),
      );
    }

    Future<
      ({NetworkSessionManager manager, KeyWallet wallet, FakeHttpClient http})
    >
    freshManager(String rotatedBody) async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final http = FakeHttpClient()..respond(200, body: rotatedBody);
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );
      return (manager: manager, wallet: wallet, http: http);
    }

    int refreshCalls(FakeHttpClient http) => http.requests
        .where((r) => r.url.path.endsWith('/api/auth/refresh'))
        .length;

    test('expired access + valid refresh adopts and issues exactly one '
        'refresh (a)', () async {
      final pair = expiredPair();
      final ctx = await freshManager(pair.rotatedBody);
      await ctx.manager.adoptAccount(pair.account);

      await ctx.manager.restoreAccount();

      expect(ctx.wallet.account!.accessToken, pair.rotatedAccess);
      expect(ctx.wallet.account!.refreshToken, pair.rotatedRefresh);
      expect(refreshCalls(ctx.http), 1);
      expect(await ctx.manager.ensureFreshJwt(), pair.rotatedAccess);
      // The second freshness check serves the rotated token — no second
      // refresh.
      expect(refreshCalls(ctx.http), 1);
    });

    test('rotated tokens are written back to the host keys (b)', () async {
      final pair = expiredPair();
      final bridge = _MapBridge({
        'flutter.ainAccess': pair.access,
        'flutter.ainRefresh': pair.refresh,
      });
      final ctx = await freshManager(pair.rotatedBody);
      await ctx.manager.adoptAccount(
        pair.account,
        onRotated: (access, refresh) => bridge.write(
          accessKey: 'flutter.ainAccess',
          refreshKey: 'flutter.ainRefresh',
          access: access,
          refresh: refresh,
        ),
      );

      await ctx.manager.restoreAccount();

      expect(bridge.values['flutter.ainAccess'], pair.rotatedAccess);
      expect(bridge.values['flutter.ainRefresh'], pair.rotatedRefresh);
    });

    test(
      'a hard reload after rotation still restores, without a refresh (c)',
      () async {
        final pair = expiredPair();
        final bridge = _MapBridge({
          'flutter.ainAccess': pair.access,
          'flutter.ainRefresh': pair.refresh,
        });
        final first = await freshManager(pair.rotatedBody);
        await first.manager.adoptAccount(
          pair.account,
          onRotated: (access, refresh) => bridge.write(
            accessKey: 'flutter.ainAccess',
            refreshKey: 'flutter.ainRefresh',
            access: access,
            refresh: refresh,
          ),
        );
        await first.manager.restoreAccount();

        // Hard reload: brand-new wallet + manager, the bridge holding the
        // rotated pair (the wallet file does not exist yet — adoption runs
        // from the bridge again).
        final reloadedWallet = await KeyWallet.load(MemoryWalletBackend());
        final http = FakeHttpClient();
        final reloaded = NetworkSessionManager(
          baseUrl: testBase,
          wallet: reloadedWallet,
          httpClient: http,
          wsConnector: FakeWsConnector(),
          clock: clock,
        );
        final adopted = await maybeAdoptHostNetworkSession(
          productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
          sessions: reloaded,
          bridge: bridge,
          clock: clock,
        );
        expect(adopted, isNotNull);
        expect(adopted!.accessToken, pair.rotatedAccess);

        await reloaded.adoptAccount(adopted);
        await reloaded.restoreAccount();

        // The rotated access token (exp = _now+2h, clock = _now+5min) is
        // fresh — the reload restores WITHOUT touching /api/auth/refresh.
        expect(await reloaded.ensureFreshJwt(), pair.rotatedAccess);
        expect(refreshCalls(http), 0);
      },
    );

    test(
      'no write-back is wired for a non-adopted (stock) refresh (e-guard)',
      () async {
        final wallet = await KeyWallet.load(MemoryWalletBackend());
        await wallet.saveAccount(
          WalletAccount(
            provider: 'google',
            login: 'u@example.com',
            displayName: 'U',
            accessToken: 'google-access',
            refreshToken: 'google-refresh',
            accessExpiresAt: _now.subtract(const Duration(days: 1)),
          ),
        );
        final bridge = _MapBridge();
        final http = FakeHttpClient()
          ..respond(200, body: expiredPair().rotatedBody);
        final manager = NetworkSessionManager(
          baseUrl: testBase,
          wallet: wallet,
          httpClient: http,
          wsConnector: FakeWsConnector(),
          clock: () => _now.add(const Duration(minutes: 5)),
        );

        await manager.restoreAccount();

        expect(refreshCalls(http), 1);
        // A stock wallet refresh never writes the host session keys.
        expect(bridge.values, isEmpty);
      },
    );
  });

  group('persisted adopted account (gh-2683 rework)', () {
    /// The clock at every step: the stored access token has just expired,
    /// the stored refresh token lives another hour.
    final clock = () => _now.add(const Duration(minutes: 5));

    /// The state a PREVIOUS run left behind: the wallet persists the
    /// adopted account (expired access), the bridge still holds the same
    /// pair, and the auth service rotates to a fresh JWT-shaped pair.
    ({
      WalletAccount account,
      String bridgeAccess,
      String bridgeRefresh,
      String rotatedAccess,
      String rotatedRefresh,
      String rotatedBody,
    })
    persistedState() {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      final refresh = jwt({'sub': 'u'}, now: _now);
      final account = adoptedHostAccount(
        access: access,
        refresh: refresh,
        clock: clock,
      )!;
      final rotatedAccess = jwt(
        {'sub': 'u'},
        now: _now,
        expiresIn: const Duration(hours: 2),
      );
      final rotatedRefresh = jwt(
        {'sub': 'u'},
        now: _now,
        expiresIn: const Duration(days: 30),
      );
      return (
        account: account,
        bridgeAccess: access,
        bridgeRefresh: refresh,
        rotatedAccess: rotatedAccess,
        rotatedRefresh: rotatedRefresh,
        rotatedBody: jsonEncode({
          'access_token': rotatedAccess,
          'refresh_token': rotatedRefresh,
          'expires_in': 3600,
        }),
      );
    }

    void Function(String access, String refresh) bridgeWriter(
      _MapBridge bridge,
    ) =>
        (access, refresh) => bridge.write(
          accessKey: 'flutter.ainAccess',
          refreshKey: 'flutter.ainRefresh',
          access: access,
          refresh: refresh,
        );

    int refreshCalls(FakeHttpClient http) => http.requests
        .where((r) => r.url.path.endsWith('/api/auth/refresh'))
        .length;

    test('restart with a persisted wallet re-attaches the write-back: the '
        'restoring refresh updates the bridge keys (f)', () async {
      final state = persistedState();
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(state.account);
      final bridge = _MapBridge({
        'flutter.ainAccess': state.bridgeAccess,
        'flutter.ainRefresh': state.bridgeRefresh,
      });
      final http = FakeHttpClient()..respond(200, body: state.rotatedBody);
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );

      // Boot re-attaches the sink BEFORE restoreAccount() can rotate
      // the persisted expired pair — one refresh, written back to the
      // host keys (the review's "restart with a persisted wallet"
      // scenario).
      reattachAdoptedHostSessionWriter(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: manager,
        bridge: bridge,
        onRotated: bridgeWriter(bridge),
      );
      await manager.restoreAccount();

      expect(refreshCalls(http), 1);
      expect(wallet.account!.accessToken, state.rotatedAccess);
      expect(bridge.values['flutter.ainAccess'], state.rotatedAccess);
      expect(bridge.values['flutter.ainRefresh'], state.rotatedRefresh);
    });

    test('a mismatched bridge pair (stale or foreign session) never '
        're-attaches — the wallet wins and the bridge is untouched', () async {
      final state = persistedState();
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(state.account);
      final staleAccess = jwt({'sub': 'other'}, now: _now);
      final staleRefresh = jwt({'sub': 'other'}, now: _now);
      final bridge = _MapBridge({
        'flutter.ainAccess': staleAccess,
        'flutter.ainRefresh': staleRefresh,
      });
      final http = FakeHttpClient()..respond(200, body: state.rotatedBody);
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );

      reattachAdoptedHostSessionWriter(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: manager,
        bridge: bridge,
        onRotated: bridgeWriter(bridge),
      );
      await manager.restoreAccount();

      expect(refreshCalls(http), 1);
      expect(wallet.account!.accessToken, state.rotatedAccess);
      // Only a bridge pair that IS the wallet's session may receive the
      // rotation — a stale/foreign pair is never overwritten.
      expect(bridge.values['flutter.ainAccess'], staleAccess);
      expect(bridge.values['flutter.ainRefresh'], staleRefresh);
    });

    // The production web bridge writes jsonEncode(token) — the same
    // shared_preferences JSON quoting the read path tolerates — so the
    // re-attach match must see through the quoted form too (format
    // contract lock; the review's optional polish item).
    test('a JSON-quoted stored pair (shared_preferences web format) '
        're-attaches and the rotation writes back', () async {
      final state = persistedState();
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(state.account);
      final bridge = _MapBridge({
        'flutter.ainAccess': jsonEncode(state.bridgeAccess),
        'flutter.ainRefresh': jsonEncode(state.bridgeRefresh),
      });
      final http = FakeHttpClient()..respond(200, body: state.rotatedBody);
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );

      reattachAdoptedHostSessionWriter(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: manager,
        bridge: bridge,
        onRotated: bridgeWriter(bridge),
      );
      await manager.restoreAccount();

      expect(refreshCalls(http), 1);
      expect(bridge.values['flutter.ainAccess'], state.rotatedAccess);
      expect(bridge.values['flutter.ainRefresh'], state.rotatedRefresh);
    });

    test('re-attach without a persisted account is a no-op', () async {
      final state = persistedState();
      final bridge = _MapBridge({
        'flutter.ainAccess': state.bridgeAccess,
        'flutter.ainRefresh': state.bridgeRefresh,
      });
      final http = FakeHttpClient();
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: await KeyWallet.load(MemoryWalletBackend()),
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );

      reattachAdoptedHostSessionWriter(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: manager,
        bridge: bridge,
        onRotated: bridgeWriter(bridge),
      );
      await manager.restoreAccount();

      expect(manager.hasAccount, isFalse);
      expect(refreshCalls(http), 0);
      expect(bridge.values['flutter.ainAccess'], state.bridgeAccess);
      expect(bridge.values['flutter.ainRefresh'], state.bridgeRefresh);
    });
  });

  group('maybeRepairHostNetworkSession (dead-wallet self-heal)', () {
    final clock = () => _now.add(const Duration(minutes: 5));

    /// The wallet pair the auth server has terminally rejected: the access
    /// token expired, the refresh token still declares an unexpired `exp`
    /// (so the manager actually attempts a rotation and gets the 401).
    ({String access, String refresh, WalletAccount account}) deadPair() {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: Duration.zero);
      final refresh = jwt({'sub': 'u'}, now: _now);
      return (
        access: access,
        refresh: refresh,
        account: adoptedHostAccount(access: access, refresh: refresh, clock: clock)!,
      );
    }

    Future<({NetworkSessionManager manager, KeyWallet wallet, FakeHttpClient http})>
    managerWithDeadWallet(WalletAccount account, {int status = 401}) async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(account);
      final http = FakeHttpClient()..respond(status, body: '{"error":"invalid refresh token"}');
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
      );
      return (manager: manager, wallet: wallet, http: http);
    }

    test('returns the host pair when the wallet was terminally rejected and '
        'the host signed in again', () async {
      final dead = deadPair();
      final ctx = await managerWithDeadWallet(dead.account);
      await ctx.manager.restoreAccount();
      expect(ctx.manager.sessionTerminallyRejected, isTrue);

      final hostAccess = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(hours: 2));
      final hostRefresh = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(days: 30));
      final bridge = _MapBridge({
        'flutter.ainAccess': hostAccess,
        'flutter.ainRefresh': hostRefresh,
      });

      final repaired = await maybeRepairHostNetworkSession(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: ctx.manager,
        bridge: bridge,
        clock: clock,
      );
      expect(repaired, isNotNull);
      expect(repaired!.accessToken, hostAccess);

      await ctx.manager.dropRejectedAccount();
      expect(ctx.manager.hasAccount, isFalse);
      expect(ctx.wallet.account, isNull);
      await ctx.manager.adoptAccount(repaired);
      expect(ctx.manager.hasJwt, isTrue);
    });

    test('a transient (500) refresh failure keeps the account: no repair', () async {
      final dead = deadPair();
      final ctx = await managerWithDeadWallet(dead.account, status: 500);
      await ctx.manager.restoreAccount();
      expect(ctx.manager.sessionExpired, isTrue);
      expect(ctx.manager.sessionTerminallyRejected, isFalse);

      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(hours: 2)),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(days: 30)),
      });
      final repaired = await maybeRepairHostNetworkSession(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: ctx.manager,
        bridge: bridge,
        clock: clock,
      );
      expect(repaired, isNull);
      // dropRejectedAccount is a no-op for a transient failure.
      await ctx.manager.dropRejectedAccount();
      expect(ctx.manager.hasAccount, isTrue);
    });

    test('an identical host pair is not a repair (the host is dead too)', () async {
      final dead = deadPair();
      final ctx = await managerWithDeadWallet(dead.account);
      await ctx.manager.restoreAccount();
      expect(ctx.manager.sessionTerminallyRejected, isTrue);

      final bridge = _MapBridge({
        'flutter.ainAccess': dead.access,
        'flutter.ainRefresh': dead.refresh,
      });
      final repaired = await maybeRepairHostNetworkSession(
        productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
        sessions: ctx.manager,
        bridge: bridge,
        clock: clock,
      );
      expect(repaired, isNull);
    });

    test('stock product / no wallet account / absent sessionAdopt: null', () async {
      final dead = deadPair();
      final ctx = await managerWithDeadWallet(dead.account);
      await ctx.manager.restoreAccount();
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(hours: 2)),
        'flutter.ainRefresh': jwt({'sub': 'u'}, now: _now, expiresIn: const Duration(days: 30)),
      });
      expect(
        await maybeRepairHostNetworkSession(
          productConfig: FaProductConfig.stock,
          sessions: ctx.manager,
          bridge: bridge,
          clock: clock,
        ),
        isNull,
      );
      final empty = NetworkSessionManager(
        baseUrl: testBase,
        wallet: await KeyWallet.load(MemoryWalletBackend()),
        httpClient: FakeHttpClient(),
        wsConnector: FakeWsConnector(),
        clock: clock,
      );
      expect(
        await maybeRepairHostNetworkSession(
          productConfig: _hostOnlyProduct(sessionAdopt: _adoptKeys),
          sessions: empty,
          bridge: bridge,
          clock: clock,
        ),
        isNull,
      );
      final noAdopt = FaProductConfig.fromJson({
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
      });
      expect(
        await maybeRepairHostNetworkSession(
          productConfig: noAdopt,
          sessions: ctx.manager,
          bridge: bridge,
          clock: clock,
        ),
        isNull,
      );
    });
  });
}
