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

/// A bridge over an in-memory map (the localStorage stand-in). gh-2719:
/// the bridge is read-only in the storage sense — no write member exists
/// anymore, and the A1 pull answers null unless a test overrides it.
class _MapBridge implements HostSessionBridge {
  _MapBridge([Map<String, String>? values]) : values = values ?? {};
  final Map<String, String> values;
  @override
  String? read(String key) => values[key];

  @override
  Future<HostAccessToken?> freshAccessToken(String accessKey) async => null;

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

/// A bridge fake for the gh-2719 single-refresher contract: NO write path
/// (the harness never mutates host storage — the bridge is read-only in
/// the storage sense) and the A1 credential-acquisition call. Counts every
/// [HostSessionBridge.freshAccessToken] invocation.
class _PullBridge implements HostSessionBridge {
  _PullBridge({this.answer, Map<String, String>? values})
    : values = values ?? {};
  final Map<String, String> values;

  /// What [freshAccessToken] answers; null = the host has no usable token.
  HostAccessToken? answer;
  int freshCalls = 0;
  Object? throwOnCall;

  @override
  String? read(String key) => values[key];

  @override
  Future<HostAccessToken?> freshAccessToken(String accessKey) async {
    freshCalls++;
    if (throwOnCall != null) throw throwOnCall!;
    return answer;
  }
}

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
      final account = adoptedHostAccount(
        access: access,
        clock: () => _now,
      );
      expect(account, isNotNull);
      expect(account!.provider, 'host');
      expect(account.login, 'user@example.com');
      expect(account.displayName, 'User');
      expect(account.accessToken, access);
      // gh-2719 wallet hygiene: the refresh token is the host's credential
      // — never validated, never stored.
      expect(account.refreshToken, isEmpty);
      expect(account.source, WalletAccountSource.adopted);
      expect(account.isAdopted, isTrue);
      expect(account.accessExpiresAt, _now.add(const Duration(hours: 1)));
    });

    test('login and displayName fall back to sub when claims are absent', () {
      final access = jwt({'sub': 'subject-9'}, now: _now);
      final account = adoptedHostAccount(
        access: access,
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
        clock: () => _now.add(const Duration(seconds: 1)),
      );
      expect(account, isNotNull);
      // The past `exp` seeds accessExpiresAt; restoreAccount() then
      // takes the ordinary refresh path immediately.
      expect(account!.accessExpiresAt, _now);
      expect(account.accessToken, access);
    });

    test('gh-2719: the refresh token is NOT the harness credential — a '
        'missing/expired/garbage host refresh never blocks adoption', () {
      // The pre-gh-2719 gate required a decodable, unexpired refresh (it
      // was copied and rotated by the harness). Under the single-refresher
      // contract the host owns that token; only the ACCESS token decides
      // adoption, so the gate does not read a refresh key at all.
      final access = jwt({'sub': 'u'}, now: _now);
      expect(
        adoptedHostAccount(access: access, clock: () => _now),
        isNotNull,
      );
    });

    test('missing exp claim is rejected (freshness unknowable)', () {
      final claims = {'sub': 'u'};
      final part = base64Url.encode(utf8.encode(jsonEncode(claims)));
      final access = 'e30.$part.sig';
      expect(
        adoptedHostAccount(
          access: access,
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
            clock: () => _now,
          ),
          isNull,
          reason: 'access case: $access',
        );
      }
    });

    test('gh-2719: a corrupt or absent refresh key never blocks adoption '
        '(the harness never rotates, so it cannot die at a rotation)', () {
      final access = jwt({'sub': 'u'}, now: _now);
      expect(adoptedHostAccount(access: access, clock: () => _now), isNotNull);
    });

    test('an email-shaped sub is a valid opaque subject (gh-2657 R1)', () {
      // AIN (Auth0/Firebase-style) signs user JWTs with `sub = <email>`; the
      // subject is opaque — only emptiness and control characters ban it.
      final access = jwt({'sub': 'user@example.com'}, now: _now);
      expect(
        adoptedHostAccount(
          access: access,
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
          clock: () => _now,
        ),
        isNull,
      );
    });

    test('shared_preferences JSON-quoted values are tolerated', () {
      final access = jwt({'sub': 'u1'}, now: _now);
      // shared_preferences on web stores jsonEncode(value) — quotes included.
      final account = adoptedHostAccount(
        access: '"$access"',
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

    test('gh-2719: an EXPIRED refresh key no longer blocks boot adoption '
        '(the host owns it; freshness comes from the bridge)', () async {
      final bridge = _MapBridge({
        'flutter.ainAccess': jwt({'sub': 'u'}, now: _now),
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
      // The refresh token is never consulted: a fresh access token adopts
      // even when the host's stored refresh is expired.
      expect(account, isNotNull);
      expect(account!.refreshToken, isEmpty);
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

  group('single-refresher resume (E6 — kill/restart)', () {
    /// The clock at every step: the persisted adopted access token has
    /// just expired; the bridge holds the fresh token the host rotated to.
    final clock = () => _now.add(const Duration(minutes: 5));

    test('a persisted adopted account (access + expiry only) survives a '
        'restart, and the first post-resume expiry pulls the bridge — '
        'zero refresh POSTs', () async {
      // Previous run: adoption persisted access + expiry, refresh empty.
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(
        WalletAccount(
          provider: 'host',
          login: 'u@example.com',
          displayName: '',
          accessToken: access,
          accessExpiresAt: clock(),
          source: WalletAccountSource.adopted,
        ),
      );

      // New process: brand-new manager over the same wallet; the bridge
      // answers the fresh host token (the host rotated it on its own).
      final fresh = jwt({'sub': 'u'}, now: _now, expiresIn: Duration(hours: 2));
      final bridge = _PullBridge(
        answer: HostAccessToken(
          access: fresh,
          expiresAt: _now.add(const Duration(hours: 2)),
        ),
      );
      final http = FakeHttpClient();
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
        freshHostToken: () => bridge.freshAccessToken('flutter.ainAccess'),
      );

      // Boot restore: the expired persisted token pulls through the
      // bridge; the wallet is updated in place (access + expiry only).
      await manager.restoreAccount();

      expect(await manager.ensureFreshJwt(), fresh);
      expect(bridge.freshCalls, 1);
      expect(
        http.requests.where((r) => r.url.path.endsWith('/api/auth/refresh')),
        isEmpty,
      );
      expect(wallet.account!.accessToken, fresh);
      expect(wallet.account!.refreshToken, isEmpty);
    });

    test('REG-stock-rotation: a stock (OAuth) account still rotates exactly '
        'as before — one refresh POST, wallet pair persisted, bridge '
        'untouched', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final googleAccess = jwt(
        {'sub': 'g'},
        now: _now,
        expiresIn: const Duration(),
      );
      final googleRefresh = jwt({'sub': 'g'}, now: _now);
      await wallet.saveAccount(
        WalletAccount(
          provider: 'google',
          login: 'g@example.com',
          displayName: 'G',
          accessToken: googleAccess,
          refreshToken: googleRefresh,
          accessExpiresAt: clock(),
        ),
      );
      final rotatedAccess = jwt(
        {'sub': 'g'},
        now: _now,
        expiresIn: const Duration(hours: 2),
      );
      final http = FakeHttpClient()
        ..respond(
          200,
          body: jsonEncode({
            'access_token': rotatedAccess,
            'refresh_token': googleRefresh,
            'expires_in': 3600,
          }),
        );
      final bridge = _PullBridge();
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: http,
        wsConnector: FakeWsConnector(),
        clock: clock,
        freshHostToken: () => bridge.freshAccessToken('flutter.ainAccess'),
      );

      await manager.restoreAccount();

      expect(
        http.requests.where((r) => r.url.path.endsWith('/api/auth/refresh')),
        hasLength(1),
        reason: 'the stock rotation contract is byte-for-byte unchanged',
      );
      expect(bridge.freshCalls, 0, reason: 'stock never consults the bridge');
      expect(wallet.account!.provider, 'google');
      expect(wallet.account!.refreshToken, isNotEmpty);
    });
  });

  group('maybeRepairHostNetworkSession (dead-wallet self-heal)', () {
    final clock = () => _now.add(const Duration(minutes: 5));

    /// The wallet pair the auth server has terminally rejected: a STOCK
    /// (OAuth) account whose access token expired and whose refresh token
    /// still declares an unexpired `exp` — so the manager actually
    /// attempts a rotation and gets the 401. (gh-2719: an ADOPTED account
    /// can never reach this state — it never rotates; the bridge miss is
    /// transient instead.)
    ({String access, String refresh, WalletAccount account}) deadPair() {
      final access = jwt({'sub': 'u'}, now: _now, expiresIn: Duration.zero);
      final refresh = jwt({'sub': 'u'}, now: _now);
      return (
        access: access,
        refresh: refresh,
        account: WalletAccount(
          provider: 'google',
          login: 'u@example.com',
          displayName: '',
          accessToken: access,
          refreshToken: refresh,
          accessExpiresAt: clock(),
        ),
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
      // gh-2719: even the repair adopts access-only.
      expect(repaired.refreshToken, isEmpty);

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

  /// RED prediction (see outputs/gh-2719/rca.md): before the fix, the manager
/// routes an adopted account's expired access token through
/// `POST /api/auth/refresh` with the COPIED refresh token — the invariant
/// "zero refresh calls, one bridge call" fails at
/// `NetworkSessionManager._refreshExpiredAccount`.
group('single-refresher contract (gh-2719)', () {
  /// The clock at every step: the adopted access token has just expired.
  final clock = () => _now.add(const Duration(minutes: 5));

  Future<
    ({NetworkSessionManager manager, KeyWallet wallet, _PullBridge bridge, FakeHttpClient http})
  >
  adoptedContext({
    HostAccessToken? bridgeAnswer,
    bool legacyRefreshInWallet = false,
  }) async {
    final wallet = await KeyWallet.load(MemoryWalletBackend());
    final http = FakeHttpClient();
    final bridge = _PullBridge(answer: bridgeAnswer);
    final access = jwt({'sub': 'u'}, now: _now, expiresIn: const Duration());
    final refresh = jwt({'sub': 'u'}, now: _now);
    final account =
        adoptedHostAccount(access: access, clock: clock)!;
    if (legacyRefreshInWallet) {
      // Simulate the PRE-upgrade wallet: adoption copied the host refresh
      // token. The manager must still never replay it after the fix.
      await wallet.saveAccount(
        WalletAccount(
          provider: 'host',
          login: account.login,
          displayName: account.displayName,
          accessToken: access,
          refreshToken: refresh,
          accessExpiresAt: clock(),
        ),
      );
    } else {
      await wallet.saveAccount(account);
    }
    final manager = NetworkSessionManager(
      baseUrl: testBase,
      wallet: wallet,
      httpClient: http,
      wsConnector: FakeWsConnector(),
      clock: clock,
      freshHostToken: () => bridge.freshAccessToken('flutter.ainAccess'),
    );
    return (manager: manager, wallet: wallet, bridge: bridge, http: http);
  }

  int refreshCalls(FakeHttpClient http) => http.requests
      .where((r) => r.url.path.endsWith('/api/auth/refresh'))
      .length;

  test('IT-adopt-bridge-once: expired adopted access → one bridge call, '
      'ZERO auth refresh POSTs, wallet gains no refresh token', () async {
    final fresh = jwt({'sub': 'u'}, now: _now, expiresIn: Duration(hours: 2));
    final ctx = await adoptedContext(
      bridgeAnswer: HostAccessToken(
        access: fresh,
        expiresAt: _now.add(const Duration(hours: 2)),
      ),
    );

    expect(await ctx.manager.ensureFreshJwt(), fresh);
    expect(ctx.bridge.freshCalls, 1);
    expect(refreshCalls(ctx.http), 0);
    // Wallet hygiene: access + expiry only — never a refresh token.
    final saved = ctx.wallet.account!;
    expect(saved.refreshToken, isEmpty);
    expect(saved.isAdopted, isTrue);
    final payload = ctx.wallet.serialize();
    expect(payload.contains('"refreshToken": "'), isFalse);
    expect(payload.contains('"\\"'), isFalse);
  });

  test('legacy (pre-upgrade) wallet with a copied refresh token never '
      'replays it — the bridge owns freshness', () async {
    final fresh = jwt({'sub': 'u'}, now: _now, expiresIn: Duration(hours: 2));
    final ctx = await adoptedContext(
      bridgeAnswer: HostAccessToken(
        access: fresh,
        expiresAt: _now.add(const Duration(hours: 2)),
      ),
      legacyRefreshInWallet: true,
    );

    expect(await ctx.manager.ensureFreshJwt(), fresh);
    expect(refreshCalls(ctx.http), 0);
    expect(ctx.bridge.freshCalls, 1);
  });

  test('IT-adopt-401-bridge: a 401-driven token refresh pulls the bridge '
      'once, never rotates, and the new token lands in the wallet',
      () async {
    final fresh = jwt({'sub': 'u'}, now: _now, expiresIn: Duration(hours: 2));
    final ctx = await adoptedContext(
      bridgeAnswer: HostAccessToken(
        access: fresh,
        expiresAt: _now.add(const Duration(hours: 2)),
      ),
    );

    // The account-scoped 401 path calls refreshAccountJwt() (the
    // NetworkSession retry wiring is provider-agnostic and covered by the
    // network suite) — for an adopted account it must pull, not rotate.
    expect(await ctx.manager.refreshAccountJwt(), fresh);
    expect(ctx.bridge.freshCalls, 1);
    expect(refreshCalls(ctx.http), 0);
    expect(ctx.wallet.account!.accessToken, fresh);
    expect(ctx.wallet.account!.refreshToken, isEmpty);
  });

  test('concurrent freshness checks share ONE bridge call (single-flight)',
      () async {
    final fresh = jwt({'sub': 'u'}, now: _now, expiresIn: Duration(hours: 2));
    final ctx = await adoptedContext(
      bridgeAnswer: HostAccessToken(
        access: fresh,
        expiresAt: _now.add(const Duration(hours: 2)),
      ),
    );

    final results = await Future.wait([
      ctx.manager.ensureFreshJwt(),
      ctx.manager.ensureFreshJwt(),
      ctx.manager.ensureFreshJwt(),
    ]);

    expect(results, everyElement(fresh));
    expect(ctx.bridge.freshCalls, 1);
    expect(refreshCalls(ctx.http), 0);
  });

  test('IT-adopt-bridge-null: bridge null → sessionExpired, '
      'bridgeMissing, no refresh POST, still not terminally rejected',
      () async {
    final ctx = await adoptedContext(bridgeAnswer: null);

    expect(await ctx.manager.ensureFreshJwt(), isNull);
    expect(ctx.manager.sessionExpired, isTrue);
    expect(ctx.manager.authFailureReason, AuthFailureReason.bridgeMissing);
    expect(ctx.manager.sessionTerminallyRejected, isFalse);
    expect(refreshCalls(ctx.http), 0);
    expect(ctx.bridge.freshCalls, 1);
  });

  test('E4: bridge throw → bridgeDenied, transient (never terminal)',
      () async {
    final ctx = await adoptedContext(bridgeAnswer: null);
    ctx.bridge.throwOnCall = Exception('bridge timeout');

    expect(await ctx.manager.ensureFreshJwt(), isNull);
    expect(ctx.manager.sessionExpired, isTrue);
    expect(ctx.manager.authFailureReason, AuthFailureReason.bridgeDenied);
    expect(ctx.manager.sessionTerminallyRejected, isFalse);
    expect(refreshCalls(ctx.http), 0);
  });
});
}
