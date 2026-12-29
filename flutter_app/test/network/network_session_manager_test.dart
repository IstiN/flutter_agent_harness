// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:fa/boot/host_session_bridge.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

NetworkSessionManager _manager({
  required KeyWallet wallet,
  required FakeHttpClient httpClient,
  String? jwt,
}) => NetworkSessionManager(
  baseUrl: testBase,
  wallet: wallet,
  httpClient: httpClient,
  wsConnector: FakeWsConnector(),
  jwtToken: jwt,
);

void main() {
  group('NetworkSessionManager create/delete', () {
    test('createNetwork with isPublic PATCHes the directory listing flag '
        'before joining', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final httpClient = FakeHttpClient()
        // POST /api/networks → 201 network + join credentials
        ..respond(
          201,
          body:
              '{"network":{"id":"net1","name":"fa-team","ownerId":"u1",'
              '"publicChannels":[]},"joinCredentials":{"networkId":"net1","password":null}}',
        )
        // PATCH /api/networks/net1 → 200 network
        ..respond(
          200,
          body:
              '{"id":"net1","name":"fa-team","ownerId":"u1",'
              '"public":true,"publicChannels":[]}',
        )
        // POST join
        ..respond(200, body: joinBodyOk)
        // session start: channels + members
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final manager = _manager(
        wallet: wallet,
        httpClient: httpClient,
        jwt: 'jwt-1',
      );

      final session = await manager.createNetwork(
        name: 'fa-team',
        password: 'supersecret1',
        isPublic: true,
      );
      addTearDown(manager.disconnectAll);

      expect(session.networkId, 'net1');
      final patch = httpClient.requests.firstWhere(
        (r) => r.method == 'PATCH' && r.url.path == '/api/networks/net1',
      );
      expect(patch.headers['authorization'], 'Bearer jwt-1');
      expect(jsonDecode(patch.body), {'public': true});
      expect(wallet.networks['net1'], isNotNull);
    });

    test('createNetwork without isPublic never PATCHes', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final httpClient = FakeHttpClient()
        ..respond(
          201,
          body:
              '{"network":{"id":"net1","name":"fa-team","ownerId":"u1",'
              '"publicChannels":[]},"joinCredentials":{"networkId":"net1","password":null}}',
        )
        ..respond(200, body: joinBodyOk)
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final manager = _manager(
        wallet: wallet,
        httpClient: httpClient,
        jwt: 'jwt-1',
      );

      await manager.createNetwork(name: 'fa-team', password: 'supersecret1');
      addTearDown(manager.disconnectAll);

      expect(httpClient.requests.where((r) => r.method == 'PATCH'), isEmpty);
    });

    test('deleteNetwork DELETEs on the relay and drops the live session '
        'plus wallet membership', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.addNetwork(
        networkId: 'net1',
        name: 'fa-team',
        memberClass: 'owner',
      );
      final httpClient = FakeHttpClient()..respond(204);
      final manager = _manager(
        wallet: wallet,
        httpClient: httpClient,
        jwt: 'jwt-1',
      );
      manager.sessions['net1'] = buildSession(
        httpClient: FakeHttpClient(),
        connector: FakeWsConnector(),
        wallet: wallet,
      );

      await manager.deleteNetwork('net1');

      expect(manager.sessions.containsKey('net1'), isFalse);
      final delete = httpClient.requests.single;
      expect(delete.method, 'DELETE');
      expect(delete.url.path, '/api/networks/net1');
      expect(delete.headers['authorization'], 'Bearer jwt-1');
      expect(wallet.networks['net1'], isNull);
    });

    test('deleteNetwork 403 surfaces and keeps the local membership', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.addNetwork(networkId: 'net1', name: 'fa-team');
      final httpClient = FakeHttpClient()
        ..respond(
          403,
          body:
              '{"error":{"code":"forbidden_by_class",'
              '"message":"owner or admin required"}}',
        );
      final manager = _manager(
        wallet: wallet,
        httpClient: httpClient,
        jwt: 'jwt-1',
      );

      await expectLater(
        manager.deleteNetwork('net1'),
        throwsA(
          isA<Exception>().having(
            (e) => e.toString(),
            'message',
            contains('owner or admin required'),
          ),
        ),
      );
      expect(wallet.networks['net1'], isNotNull);
    });
  });

  group('NetworkSessionManager join', () {
    test('join by name rekeys a legacy name-keyed membership to the '
        'echoed canonical id', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.createIfMissing(displayName: 'Me');
      await wallet.addNetwork(
        networkId: 'fa-team',
        name: 'fa-team',
        memberClass: 'member',
        displayName: 'Me',
        password: 'legacy-pw',
      );
      await wallet.addChannelKeys(
        networkId: 'fa-team',
        channel: 'c1',
        pub: 'ch-pub',
        priv: 'ch-priv',
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: joinBodyOk)
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final manager = _manager(wallet: wallet, httpClient: httpClient);

      final session = await manager.join(
        networkId: 'fa-team',
        password: 'legacy-pw',
        displayName: 'Me',
      );
      addTearDown(manager.disconnectAll);

      expect(session.networkId, 'net1');
      expect(manager.sessions.containsKey('fa-team'), isFalse);
      expect(wallet.networks.keys.toList(), ['net1']);
      expect(wallet.networks['net1']!.password, 'legacy-pw');
      expect(wallet.channelKeysFor('net1', 'c1'), (
        pub: 'ch-pub',
        priv: 'ch-priv',
      ));
      expect(wallet.channelKeysFor('fa-team', 'c1'), isNull);
    });
  });

  group('NetworkSessionManager adoptAccount (gh-2657)', () {
    WalletAccount _account({
      String access = 'jwt-a',
      String refresh = 'jwt-r',
      DateTime? expiresAt,
    }) => WalletAccount(
      provider: 'host',
      login: 'user@example.com',
      displayName: 'User',
      accessToken: access,
      refreshToken: refresh,
      accessExpiresAt: expiresAt ?? DateTime.utc(2099, 1, 1),
    );

    test('seeds the empty wallet, sets the jwt and notifies', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final manager = _manager(wallet: wallet, httpClient: FakeHttpClient());
      var notified = 0;
      manager.addListener(() => notified++);

      await manager.adoptAccount(_account());

      expect(wallet.account, isNotNull);
      expect(wallet.account!.provider, 'host');
      expect(manager.hasAccount, isTrue);
      expect(manager.hasJwt, isTrue);
      expect(notified, 1);
      // A fresh adopted token serves every account read with zero network.
      expect(await manager.ensureFreshJwt(), 'jwt-a');
      expect(manager.wallet.account!.accessExpiresAt, DateTime.utc(2099, 1, 1));
    });

    test('an existing wallet account wins — adoption is a no-op', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(
        _account(access: 'jwt-old', refresh: 'jwt-r-old'),
      );
      final manager = _manager(wallet: wallet, httpClient: FakeHttpClient());
      var notified = 0;
      manager.addListener(() => notified++);

      await manager.adoptAccount(_account(access: 'jwt-new'));

      expect(wallet.account!.accessToken, 'jwt-old');
      // adoptAccount itself is silent on the no-op path (ensureFreshJwt's
      // legitimate first-token notify comes later, in its own call).
      expect(notified, 0);
      expect(await manager.ensureFreshJwt(), 'jwt-old');
    });

    test(
      'gh-2719: an expired adopted token pulls the host bridge — zero '
      'refresh POSTs, wallet keeps access + expiry only',
      () async {
        final wallet = await KeyWallet.load(MemoryWalletBackend());
        final httpClient = FakeHttpClient();
        var bridgeCalls = 0;
        final manager = NetworkSessionManager(
          baseUrl: testBase,
          wallet: wallet,
          httpClient: httpClient,
          wsConnector: FakeWsConnector(),
          freshHostToken: () async {
            bridgeCalls++;
            return HostAccessToken(
              access: 'jwt-new',
              expiresAt: DateTime.utc(2099, 1, 1),
            );
          },
        );
        await manager.adoptAccount(
          _account(access: 'jwt-stale', expiresAt: DateTime.utc(2020, 1, 1)),
        );

        final jwt = await manager.ensureFreshJwt();

        expect(jwt, 'jwt-new');
        expect(bridgeCalls, 1);
        expect(manager.adoptedSessionExpired, isFalse);
        expect(
          httpClient.requests
              .where((r) => r.url.path.endsWith('/api/auth/refresh')),
          isEmpty,
          reason: 'I1: the harness never rotates an adopted credential',
        );
        expect(wallet.account!.accessToken, 'jwt-new');
        expect(wallet.account!.refreshToken, isEmpty);
      },
    );

    test(
      'gh-2719: no bridge wired → the expired adopted account lands in '
      'sessionExpired + bridgeMissing, transient, zero refresh POSTs',
      () async {
        final wallet = await KeyWallet.load(MemoryWalletBackend());
        final httpClient = FakeHttpClient();
        final manager = _manager(wallet: wallet, httpClient: httpClient);
        await manager.adoptAccount(
          _account(access: 'jwt-stale', expiresAt: DateTime.utc(2020, 1, 1)),
        );

        final jwt = await manager.ensureFreshJwt();

        expect(jwt, isNull);
        expect(manager.sessionExpired, isTrue);
        expect(manager.authFailureReason, AuthFailureReason.bridgeMissing);
        expect(manager.sessionTerminallyRejected, isFalse);
        // gh-2719 follow-up: the host-only gate keys on this — a bridge
        // miss on an ADOPTED account is a dead end the app cannot heal.
        expect(manager.adoptedSessionExpired, isTrue);
        expect(
          httpClient.requests
              .where((r) => r.url.path.endsWith('/api/auth/refresh')),
          isEmpty,
        );
      },
    );

    test(
      'gh-2719 follow-up: a stock account that merely failed to refresh is '
      'NOT adoptedSessionExpired (transient, the in-app retry still owns it)',
      () async {
        final wallet = await KeyWallet.load(MemoryWalletBackend());
        await wallet.saveAccount(
          WalletAccount(
            provider: 'google',
            login: 'user@example.com',
            displayName: 'User',
            accessToken: 'jwt-expired',
            refreshToken: 'refresh-token',
            accessExpiresAt: DateTime.utc(2020, 1, 1),
          ),
        );
        final manager = _manager(
          wallet: wallet,
          httpClient: FakeHttpClient()..respond(500, body: '{}'),
        );

        expect(await manager.ensureFreshJwt(), isNull);

        expect(manager.sessionExpired, isTrue);
        expect(manager.adoptedSessionExpired, isFalse);
      },
    );
  });
}
