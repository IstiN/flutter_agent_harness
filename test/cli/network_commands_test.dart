// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/src/cli/network_commands.dart';
import 'package:flutter_agent_harness/src/cli/network_oauth_io.dart';
import 'package:flutter_agent_harness/src/cli/network_store.dart';
import 'package:flutter_agent_harness/src/cli/network_store_io.dart';
import 'package:flutter_agent_harness/src/network/connector/connector_daemon_protocol.dart';
import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:flutter_agent_harness/src/network/network_account_client.dart';
import 'package:flutter_agent_harness/src/network/network_roster.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  daemonLifecycleTests();
  group('fa network login --jwt + file persistence', () {
    late Directory home;

    setUp(() async => home = await Directory.systemTemp.createTemp('fa-net-'));
    tearDown(() async {
      if (await home.exists()) await home.delete(recursive: true);
    });

    test(
      'stores the JWT with metadata, redacts output, and logout clears',
      () async {
        final token = jwt({
          'sub': 'user-1',
          'email': 'dev@example.test',
          'exp': 4102444800,
        });
        final output = <String>[];
        final errors = <String>[];
        final store = FileNetworkCredentialStore(home.path);
        final runner = commandRunner(
          store: store,
          handler: (_) => throw StateError('login --jwt must not use HTTP'),
          out: output.add,
          error: errors.add,
        );

        expect(await runner.run(['login', '--jwt', token]), 0);
        expect(output.join('\n'), contains('dev@example.test'));
        expect(output.join('\n'), isNot(contains(token)));
        expect(errors, isEmpty);
        final file = File('${home.path}/.fah/network/account.json');
        expect(await file.exists(), isTrue);
        final json = jsonDecode(await file.readAsString()) as Map;
        expect(json['accessToken'], token);
        expect(json['email'], 'dev@example.test');
        final restored = await FileNetworkCredentialStore(
          home.path,
        ).readAccount();
        expect(restored?.accessToken, token);
        expect(restored?.subject, 'user-1');
        if (!Platform.isWindows) {
          expect(await file.stat().then((stat) => stat.mode & 63), 0);
        }

        expect(await runner.run(['logout']), 0);
        expect(await file.exists(), isFalse);
        expect(await store.readAccount(), isNull);
        expect(await store.readDevice(), isNull);
      },
    );
  });

  group('command dispatch and login options', () {
    test('help forms and unknown commands return usage exit codes', () async {
      final output = <String>[];
      final errors = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore(),
        handler: (_) => throw StateError('local usage must not use HTTP'),
        out: output.add,
        error: errors.add,
      );

      expect(await runner.run([]), 64);
      expect(await runner.run(['help']), 0);
      expect(await runner.run(['--help']), 0);
      expect(await runner.run(['unknown']), 64);
      expect(output, hasLength(3));
      expect(output, everyElement(NetworkCommandRunner.usage));
      expect(errors.join('\n'), contains('unknown network command: unknown'));
    });

    test('JWT and provider flags accept separate and equals forms', () async {
      final store = MemoryNetworkStore()
        ..device = const NetworkDeviceCredentials(
          deviceId: 'previous-device',
          deviceToken: 'previous-secret',
        );
      final runner = commandRunner(
        store: store,
        handler: (_) => throw StateError('pasted JWTs must not use HTTP'),
      );

      expect(await runner.run(['login', '--jwt=first-token']), 0);
      expect(store.account?.accessToken, 'first-token');
      expect(store.device, isNull);
      expect(
        await runner.run([
          'login',
          '--provider',
          'github',
          '--jwt',
          'second-token',
        ]),
        0,
      );
      expect(store.account?.accessToken, 'second-token');
      expect(
        await runner.run(['login', '--provider=github', '--jwt=third-token']),
        0,
      );
      expect(store.account?.accessToken, 'third-token');
    });

    final invalid = <List<String>, String>{
      ['login', '--jwt']: '--jwt requires a token',
      ['login', '--jwt', '   ']: '--jwt requires a token',
      ['login', '--provider']: '--provider requires a name',
      ['login', 'pasted-secret']: 'unknown login option',
    };
    for (final entry in invalid.entries) {
      test('login rejects ${entry.value}', () async {
        final errors = <String>[];
        final runner = commandRunner(
          store: MemoryNetworkStore(),
          handler: (_) => throw StateError('invalid input must not use HTTP'),
          error: errors.add,
        );

        expect(await runner.run(entry.key), 64);
        expect(errors.join('\n'), contains(entry.value));
        expect(errors.join('\n'), isNot(contains('pasted-secret')));
      });
    }

    test(
      'interactive JWT fallback prompts without echoing the token',
      () async {
        final output = <String>[];
        final questions = <(String, bool)>[];
        final store = MemoryNetworkStore();
        final runner = commandRunner(
          store: store,
          handler: (_) => throw StateError('pasted JWTs must not use HTTP'),
          out: output.add,
          prompt: (question, {secret = false}) async {
            questions.add((question, secret));
            return '  pasted-token  ';
          },
        );

        expect(await runner.run(['login', '--jwt']), 0);
        expect(store.account?.accessToken, 'pasted-token');
        expect(questions, hasLength(1));
        expect(questions.single.$2, isTrue);
        expect(output.join('\n'), isNot(contains('pasted-token')));
      },
    );

    test('login reports when loopback OAuth is unavailable', () async {
      final errors = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore(),
        handler: (_) => throw StateError('unavailable OAuth must not use HTTP'),
        error: errors.add,
      );

      expect(await runner.run(['login']), 64);
      expect(errors.join('\n'), contains('OAuth loopback is unavailable'));
    });

    test('login rejects an empty OAuth provider before starting', () async {
      final errors = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore(),
        handler: (_) => throw StateError('invalid provider must not use HTTP'),
        startReceiver: () async => fail('receiver must not start'),
        openUrl: (_) async => fail('browser must not open'),
        error: errors.add,
      );

      expect(await runner.run(['login', '--provider=']), 64);
      expect(errors.join('\n'), contains('--provider requires a name'));
    });
  });

  test('same-account login preserves the stored device identity', () async {
    final store = MemoryNetworkStore()
      ..account = NetworkAccount.fromJwt(jwt({'sub': 'user-1'}))
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-stable',
        deviceToken: 'device-secret',
        name: 'workstation',
      );
    final runner = commandRunner(
      store: store,
      handler: (_) => throw StateError('pasted JWTs must not use HTTP'),
    );

    expect(
      await runner.run([
        'login',
        '--jwt',
        jwt({'sub': 'user-1'}),
      ]),
      0,
    );
    expect(store.device?.deviceId, 'device-stable');
    expect(store.device?.deviceToken, 'device-secret');

    expect(
      await runner.run([
        'login',
        '--jwt',
        jwt({'sub': 'user-2'}),
      ]),
      0,
    );
    expect(store.device, isNull);
  });

  test('interactive enroll prompts with the hostname default and points to '
      'the live Devices surface', () async {
    final output = <String>[];
    final questions = <String>[];
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt');
    final runner = commandRunner(
      store: store,
      out: output.add,
      prompt: (question, {secret = false}) async {
        questions.add(question);
        return '';
      },
      handler: (_) async => http.Response(
        jsonEncode({'deviceId': 'device-1', 'deviceToken': 'device-secret'}),
        200,
      ),
    );

    expect(await runner.run(['enroll']), 0);
    expect(questions.single, contains('test-host'));
    expect(store.device?.name, 'test-host');
    expect(output.join('\n'), contains('Devices'));
    expect(output.join('\n'), contains('live sessions'));
    expect(output.join('\n'), contains('steerable'));
  });

  test(
    'interactive enroll cancellation and invalid hostname fail safely',
    () async {
      final store = MemoryNetworkStore()
        ..account = const NetworkAccount(accessToken: 'account-jwt');
      final cancelled = commandRunner(
        store: store,
        handler: (_) => throw StateError('cancelled enroll must not use HTTP'),
        prompt: (_, {secret = false}) async => null,
      );
      expect(await cancelled.run(['enroll']), 1);
      expect(store.device, isNull);

      final invalid = commandRunner(
        store: store,
        deviceName: ' ',
        handler: (_) => throw StateError('invalid enroll must not use HTTP'),
        prompt: (_, {secret = false}) async => '',
      );
      expect(await invalid.run(['enroll']), 64);
    },
  );

  test('existing device enrollment skips the prompt and repeats Devices '
      'discoverability', () async {
    final output = <String>[];
    var prompts = 0;
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt')
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-stable',
        deviceToken: 'device-secret',
      );
    final runner = commandRunner(
      store: store,
      out: output.add,
      prompt: (_, {secret = false}) async {
        prompts++;
        return 'duplicate-name';
      },
      handler: (_) => throw StateError('existing enroll must not use HTTP'),
    );

    expect(await runner.run(['enroll']), 0);
    expect(prompts, 0);
    expect(store.device?.deviceId, 'device-stable');
    expect(output.join('\n'), contains('Devices'));
  });

  test('interactive enroll accepts an explicit friendly answer', () async {
    String? enrolledName;
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt');
    final runner = commandRunner(
      store: store,
      prompt: (_, {secret = false}) async => 'Studio Mac',
      handler: (request) async {
        enrolledName = (jsonDecode(request.body) as Map)['name'] as String?;
        return http.Response(
          jsonEncode({'deviceId': 'device-1', 'deviceToken': 'device-secret'}),
          200,
        );
      },
    );

    expect(await runner.run(['enroll']), 0);
    expect(enrolledName, 'Studio Mac');
  });

  test('email-only account matching preserves identity but a subject boundary '
      'clears it', () async {
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(
        accessToken: 'old',
        email: 'Dev@Example.test',
      )
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-stable',
        deviceToken: 'device-secret',
      );
    final runner = commandRunner(
      store: store,
      handler: (_) => throw StateError('pasted JWTs must not use HTTP'),
    );

    expect(
      await runner.run([
        'login',
        '--jwt',
        jwt({'email': 'dev@example.test'}),
      ]),
      0,
    );
    expect(store.device?.deviceId, 'device-stable');

    store
      ..account = const NetworkAccount(
        accessToken: 'subject-account',
        subject: 'user-1',
        email: 'dev@example.test',
      )
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-stable',
        deviceToken: 'device-secret',
      );
    expect(
      await runner.run([
        'login',
        '--jwt',
        jwt({'email': 'dev@example.test'}),
      ]),
      0,
    );
    expect(store.device, isNull);
  });

  test(
    'enroll sends name/platform + account bearer and persists device',
    () async {
      final store = MemoryNetworkStore()
        ..account = const NetworkAccount(accessToken: 'account-jwt');
      final requests = <http.Request>[];
      final runner = commandRunner(
        store: store,
        platform: 'macos',
        handler: (request) async {
          requests.add(request);
          return http.Response(
            jsonEncode({
              'deviceId': 'device-1',
              'deviceToken': 'device-secret',
              'personalNetwork': {'id': 'personal-1'},
            }),
            200,
          );
        },
      );

      expect(await runner.run(['enroll', '--name', 'workstation']), 0);
      expect(requests, hasLength(1));
      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.toString(), 'https://relay.test/api/devices/enroll');
      expect(request.headers['authorization'], 'Bearer account-jwt');
      expect(jsonDecode(request.body), {
        'name': 'workstation',
        'platform': 'macos',
      });
      expect(store.device?.deviceId, 'device-1');
      expect(store.device?.deviceToken, 'device-secret');
      expect(store.device?.personalNetworkId, 'personal-1');
    },
  );

  test('status reports account/device/phase without either bearer', () async {
    final output = <String>[];
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(
        accessToken: 'account-secret',
        email: 'owner@example.test',
      )
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-1',
        deviceToken: 'device-secret',
        personalNetworkId: 'personal-1',
        name: 'workstation',
      );
    final runner = commandRunner(
      store: store,
      out: output.add,
      handler: (_) => throw StateError('status is local'),
    );

    expect(await runner.run(['status']), 0);
    final text = output.join('\n');
    expect(text, contains('account: owner@example.test'));
    expect(text, contains('device: device-1 (workstation)'));
    expect(text, contains('personal network: personal-1'));
    expect(text, contains('phase: enrolled'));
    expect(text, isNot(contains('account-secret')));
    expect(text, isNot(contains('device-secret')));
  });

  test('HTTP error diagnostics redact token-shaped response fields', () async {
    final errors = <String>[];
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt');
    final runner = commandRunner(
      store: store,
      error: errors.add,
      handler: (_) async => http.Response(
        jsonEncode({
          'error': 'rejected',
          'access_token': 'returned-secret',
          'deviceToken': 'device-secret',
        }),
        400,
      ),
    );

    expect(await runner.run(['devices']), 1);
    final text = errors.join('\n');
    expect(text, contains('rejected'));
    expect(text, contains('<redacted>'));
    expect(text, isNot(contains('returned-secret')));
    expect(text, isNot(contains('device-secret')));
  });

  test('devices lists own machines; rename PATCHes THIS device', () async {
    final output = <String>[];
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt')
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-1',
        deviceToken: 'device-secret',
        name: 'old-host',
        dmPrivateKeys: {'agent@device-1': 'private-seed'},
      );
    final requests = <http.Request>[];
    final runner = commandRunner(
      store: store,
      out: output.add,
      handler: (request) async {
        requests.add(request);
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'devices': [
                {
                  'deviceId': 'device-1',
                  'name': 'old-host',
                  'friendlyName': 'Workstation',
                  'createdAt': '2026-01-02T03:04:05Z',
                },
                {'deviceId': 'device-2', 'name': 'build-box'},
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({'deviceId': 'device-1', 'friendlyName': 'New Mac'}),
          200,
        );
      },
    );

    expect(await runner.run(['devices']), 0);
    expect(
      output.join('\n'),
      contains('device-1  Workstation (host: old-host)'),
    );
    expect(output.join('\n'), contains('device-2  build-box'));
    expect(await runner.run(['rename', 'New', 'Mac']), 0);
    expect(requests, hasLength(2));
    expect(requests[0].method, 'GET');
    expect(requests[0].url.path, '/api/devices');
    expect(requests[0].headers['authorization'], 'Bearer account-jwt');
    expect(requests[1].method, 'PATCH');
    expect(requests[1].url.path, '/api/devices/device-1/name');
    expect(jsonDecode(requests[1].body), {'name': 'New Mac'});
    expect(requests[1].headers['authorization'], 'Bearer account-jwt');
    expect(store.device?.friendlyName, 'New Mac');
    expect(store.device?.dmPrivateKeys, {'agent@device-1': 'private-seed'});
  });

  group('rename validation', () {
    final invalid = <List<String>, String>{
      ['rename', '--clear', 'other']: '--clear cannot be combined with a name',
      ['rename']: 'rename requires a name, or --clear',
      ['rename', '   ']: 'rename requires a name',
      ['rename', 'x' * 65]: 'friendly name must be at most 64 characters',
    };
    for (final entry in invalid.entries) {
      test('rejects ${entry.value}', () async {
        final errors = <String>[];
        final runner = commandRunner(
          store: MemoryNetworkStore(),
          handler: (_) => throw StateError('invalid input must not use HTTP'),
          error: errors.add,
        );

        expect(await runner.run(entry.key), 64);
        expect(errors.join('\n'), contains(entry.value));
      });
    }

    test('requires an enrolled device', () async {
      final errors = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore()
          ..account = const NetworkAccount(accessToken: 'account-jwt'),
        handler: (_) => throw StateError('missing device must not use HTTP'),
        error: errors.add,
      );

      expect(await runner.run(['rename', 'valid-name']), 64);
      expect(errors.join('\n'), contains('not enrolled; run enroll first'));
    });
  });

  test(
    'rename --clear sends an empty friendly name and clears local status',
    () async {
      final store = MemoryNetworkStore()
        ..account = const NetworkAccount(accessToken: 'account-jwt')
        ..device = const NetworkDeviceCredentials(
          deviceId: 'device-1',
          deviceToken: 'device-secret',
          friendlyName: 'Old Name',
        );
      late String sentName;
      final runner = commandRunner(
        store: store,
        handler: (request) async {
          sentName = (jsonDecode(request.body) as Map)['name'] as String;
          return http.Response(
            jsonEncode({'deviceId': 'device-1', 'friendlyName': ''}),
            200,
          );
        },
      );

      expect(await runner.run(['rename', '--clear']), 0);
      expect(sentName, isEmpty);
      expect(store.device?.friendlyName, isNull);
    },
  );

  test('expired accounts refresh before device REST calls', () async {
    final store = MemoryNetworkStore()
      ..account = NetworkAccount(
        accessToken: 'expired-jwt',
        refreshToken: 'refresh-secret',
        expiresAt: DateTime.utc(2025),
      );
    final requests = <http.Request>[];
    final runner = commandRunner(
      store: store,
      handler: (request) async {
        requests.add(request);
        if (request.url.path == '/api/auth/refresh') {
          expect(jsonDecode(request.body), {'refreshToken': 'refresh-secret'});
          return http.Response(
            jsonEncode({
              'access_token': 'fresh-jwt',
              'refresh_token': 'next-refresh',
              'expires_in': 3600,
            }),
            200,
          );
        }
        expect(request.url.path, '/api/devices');
        expect(request.headers['authorization'], 'Bearer fresh-jwt');
        return http.Response(jsonEncode({'devices': []}), 200);
      },
    );

    expect(await runner.run(['devices']), 0);
    expect(requests, hasLength(2));
    expect(store.account?.accessToken, 'fresh-jwt');
    expect(store.account?.refreshToken, 'next-refresh');
  });

  test(
    'expired accounts without refresh tokens fail with login guidance',
    () async {
      final errors = <String>[];
      final store = MemoryNetworkStore()
        ..account = NetworkAccount(
          accessToken: 'expired-jwt',
          expiresAt: DateTime.utc(2025),
        );
      final runner = commandRunner(
        store: store,
        handler: (_) => throw StateError('failed refresh must not use HTTP'),
        error: errors.add,
      );

      expect(await runner.run(['devices']), 1);
      expect(errors.join('\n'), contains('access token expired'));
      expect(errors.join('\n'), contains('login --jwt'));
    },
  );

  test(
    'devices --roster renders the socket projection without account HTTP',
    () async {
      final output = <String>[];
      final store = MemoryNetworkStore()
        ..device = const NetworkDeviceCredentials(
          deviceId: 'device-1',
          deviceToken: 'device-secret',
        );
      final runner = commandRunner(
        store: store,
        out: output.add,
        handler: (_) => throw StateError('--roster uses the socket reader'),
        rosterReader: () async => [
          const NetworkDeviceRow(
            deviceId: 'device-1',
            name: 'workstation',
            presence: 'online',
            networkIds: {'personal-1'},
            agentAddresses: {'mailbox@device-1'},
            sessionIds: {'session-1'},
          ),
        ],
      );

      expect(await runner.run(['devices', '--roster']), 0);
      expect(output.join('\n'), contains('roster devices: 1'));
      expect(
        output.join('\n'),
        contains('device-1  workstation  online  networks=personal-1'),
      );
    },
  );

  test('desktop OAuth runs initiate, browser, callback and exchange', () async {
    final store = MemoryNetworkStore();
    final requests = <http.Request>[];
    final opened = <Uri>[];
    final receiver = _FakeReceiver(
      Uri.parse('http://127.0.0.1:9876/callback?code=one-time&state=state-1'),
    );
    final runner = commandRunner(
      store: store,
      startReceiver: () async => receiver,
      openUrl: (uri) async => opened.add(uri),
      handler: (request) async {
        requests.add(request);
        if (request.url.path.endsWith('/initiate')) {
          return http.Response(
            jsonEncode({
              'auth_url': 'https://auth.test/authorize?client=fa',
              'state': 'state-1',
              'expires_in': 300,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'access_token': 'oauth-access',
            'refresh_token': 'oauth-refresh',
            'expires_in': 3600,
          }),
          200,
        );
      },
    );

    expect(await runner.run(['login']), 0);
    expect(opened.single.toString(), 'https://auth.test/authorize?client=fa');
    expect(receiver.closed, isTrue);
    expect(store.account?.accessToken, 'oauth-access');
    expect(store.account?.refreshToken, 'oauth-refresh');
    expect(store.account?.expiresAt, isNotNull);
    expect(requests, hasLength(2));
    expect(jsonDecode(requests[0].body), {
      'provider': 'google',
      'client_redirect_uri': 'http://127.0.0.1:9876/callback',
      'client_type': 'desktop',
      'environment': 'prod',
    });
    expect(jsonDecode(requests[1].body), {
      'code': 'one-time',
      'state': 'state-1',
    });
  });

  test(
    'OAuth rejects a state mismatch and still closes the receiver',
    () async {
      final receiver = _FakeReceiver(
        Uri.parse('http://127.0.0.1:9876/callback?code=x&state=attacker'),
      );
      final flow = NetworkOAuthFlow(
        client: NetworkAccountClient(
          baseUrl: 'https://auth.test',
          httpClient: MockClient(
            (_) async => http.Response(
              jsonEncode({'auth_url': 'https://auth.test/a', 'state': 'good'}),
              200,
            ),
          ),
        ),
        startReceiver: () async => receiver,
        openUrl: (_) async {},
      );

      await expectLater(flow.signIn(), throwsA(isA<NetworkAuthException>()));
      expect(receiver.closed, isTrue);
    },
  );

  test(
    'OAuth loopback handles invalid requests and one valid callback',
    () async {
      final receiver = await NetworkOAuthLoopback.bind();
      final client = http.Client();
      addTearDown(() async {
        client.close();
        await receiver.close();
      });

      final wrongPath = await client.get(
        receiver.redirectUri.replace(path: '/not-the-callback'),
      );
      expect(wrongPath.statusCode, HttpStatus.notFound);
      expect(wrongPath.body, 'Not found');
      expect(wrongPath.headers['content-type'], contains('text/plain'));

      final wrongMethod = await client.post(receiver.redirectUri);
      expect(wrongMethod.statusCode, HttpStatus.notFound);

      final expected = receiver.redirectUri.replace(
        queryParameters: {'code': 'one-time', 'state': 'state-1'},
      );
      final callback = receiver.callback;
      final accepted = await client.get(expected);
      expect(accepted.statusCode, HttpStatus.ok);
      expect(accepted.headers['content-type'], contains('text/html'));
      expect(accepted.body, contains('login complete'));
      final callbackUri = await callback;
      expect(callbackUri.path, expected.path);
      expect(callbackUri.queryParameters, expected.queryParameters);

      final duplicate = await client.get(
        receiver.redirectUri.replace(
          queryParameters: {'code': 'ignored', 'state': 'other'},
        ),
      );
      expect(duplicate.statusCode, HttpStatus.ok);
      expect(await callback, callbackUri);
      await receiver.close();
      await receiver.close();
    },
  );

  group('fa network devices --forget (stale clones)', () {
    const signedIn = NetworkAccount(accessToken: 'account-jwt');
    const clone = NetworkDeviceCredentials(
      deviceId: 'device-1',
      deviceToken: 'device-secret',
      name: 'EPBYGROW03B0',
      dmPrivateKeys: {'agent@device-1': 'private-seed'},
    );
    final accountDevices = [
      {
        'deviceId': 'device-1',
        'name': 'EPBYGROW03B0',
        'createdAt': '2026-12-01T03:04:05Z',
      },
      {'deviceId': 'c5b0b2ce8241', 'name': 'EPBYGROW03B0'},
      {'deviceId': 'c5b0b2aaaaaa', 'name': 'iPhone'},
      {
        'deviceId': '750f324b46ea',
        'name': 'EPBYGROW03B0',
        'friendlyName': 'clone',
      },
    ];

    /// A runner whose handler records requests, answers the device LIST
    /// with [accountDevices] and leaves the DELETE to [onDelete].
    (NetworkCommandRunner, List<http.Request>, List<String>, List<String>)
    forgetRunner(
      Future<http.Response> Function() onDelete, {
      NetworkDeviceCredentials? device = clone,
    }) {
      final requests = <http.Request>[];
      final output = <String>[];
      final errors = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore()
          ..account = signedIn
          ..device = device,
        out: output.add,
        error: errors.add,
        handler: (request) async {
          requests.add(request);
          if (request.method == 'GET') {
            return http.Response(jsonEncode({'devices': accountDevices}), 200);
          }
          return onDelete();
        },
      );
      return (runner, requests, output, errors);
    }

    test('an unambiguous prefix DELETEs with the account JWT and names what '
        'went', () async {
      final (runner, requests, output, errors) = forgetRunner(
        () async => http.Response('', 204),
      );
      expect(await runner.run(['devices', '--forget', '750f']), 0);
      expect(errors, isEmpty);
      expect(requests.map((r) => '${r.method} ${r.url.path}'), [
        'GET /api/devices',
        'DELETE /api/devices/750f324b46ea',
      ]);
      expect(requests.last.headers['authorization'], 'Bearer account-jwt');
      expect(
        output.join('\n'),
        contains('forgot 750f324b46ea  clone: revoked on the server'),
      );
    });

    test('the --forget=<prefix> form works too', () async {
      final (runner, requests, _, _) = forgetRunner(
        () async => http.Response('', 204),
      );
      expect(await runner.run(['devices', '--forget=c5b0b2aaaaaa']), 0);
      expect(requests.last.url.path, '/api/devices/c5b0b2aaaaaa');
    });

    test(
      'the inline --forget= form cannot be combined with --roster either',
      () async {
        final (runner, requests, _, errors) = forgetRunner(
          () async => http.Response('', 204),
        );
        expect(await runner.run(['devices', '--forget=c5b0', '--roster']), 64);
        expect(
          await runner.run(['devices', '--forget=c5b0', 'extra']),
          64,
          reason: 'exactly one prefix, like the positional form',
        );
        expect(requests, isEmpty, reason: 'rejected before any HTTP');
        expect(errors.join('\n'), contains('--forget cannot be combined'));
      },
    );

    test('refuses THIS device (device.json) before any HTTP call', () async {
      final (runner, requests, output, errors) = forgetRunner(
        () async => http.Response('', 204),
      );
      expect(await runner.run(['devices', '--forget', 'device-1']), 1);
      expect(requests, isEmpty, reason: 'no list, no DELETE');
      expect(output, isEmpty);
      expect(
        errors.single,
        'fa network: refusing to forget "device-1": it is THIS device '
        '(device-1) — to remove this machine\'s enrollment run '
        'fa network logout here',
      );
    });

    test(
      'an ambiguous prefix lists the candidates and deletes nothing',
      () async {
        final (runner, requests, output, errors) = forgetRunner(
          () async => http.Response('', 204),
        );
        expect(await runner.run(['devices', '--forget', 'c5b0b2']), 64);
        expect(requests.map((r) => r.method), ['GET']);
        expect(output, isEmpty);
        expect(
          errors.first,
          startsWith(
            'fa network: "c5b0b2" matches 2 devices '
            '— use a longer prefix:',
          ),
        );
        expect(errors[1], 'c5b0b2ce8241  EPBYGROW03B0');
        expect(errors[2], 'c5b0b2aaaaaa  iPhone');
      },
    );

    test('no match → exit 64 and the way to see the ids', () async {
      final (runner, requests, _, errors) = forgetRunner(
        () async => http.Response('', 204),
      );
      expect(await runner.run(['devices', '--forget', 'zzz']), 64);
      expect(requests.map((r) => r.method), ['GET']);
      expect(
        errors.single,
        'fa network: no device of this account starts with "zzz" — fa network '
        'devices lists the ids',
      );
    });

    test('404 / 403 from the server are worded, exit 1', () async {
      for (final (status, wording) in [
        (404, 'no device 750f324b46ea on the server (already revoked?)'),
        (403, 'this account does not own device 750f324b46ea'),
      ]) {
        final (runner, requests, output, errors) = forgetRunner(
          () async => http.Response(
            jsonEncode({
              'error': {'code': 'rejected'},
            }),
            status,
          ),
        );
        expect(
          await runner.run(['devices', '--forget', '750f']),
          1,
          reason: '$status',
        );
        expect(requests.map((r) => r.method), ['GET', 'DELETE']);
        expect(output, isEmpty);
        expect(errors.single, startsWith('fa network: '));
        expect(errors.single, contains('DeviceEnrollmentException($status)'));
        expect(errors.single, contains(wording));
      }
    });

    test(
      'malformed: a missing prefix or --roster alongside is a usage error',
      () async {
        final (runner, requests, _, errors) = forgetRunner(
          () async => http.Response('', 204),
        );
        expect(await runner.run(['devices', '--forget']), 64);
        expect(
          await runner.run(['devices', '--forget', '750f', '--roster']),
          64,
        );
        expect(await runner.run(['devices', '--forget', ' ']), 64);
        expect(await runner.run(['devices', '--forget=']), 64);
        expect(requests, isEmpty);
        // Each call prints its reason, then the usage text: 0/1, 2/3, 4/5, 6/7.
        expect(
          errors[0],
          contains('--forget takes exactly one device id prefix'),
        );
        expect(
          errors[2],
          contains('--forget cannot be combined with --roster'),
        );
        expect(
          errors[4],
          contains('--forget takes exactly one device id prefix'),
        );
        expect(
          errors[6],
          contains('--forget takes exactly one device id prefix'),
        );
        expect(
          errors[7],
          contains('fa network devices --forget <id-prefix>'),
          reason: 'the usage text names the verb',
        );
      },
    );

    test('not signed in → the login fallback, no HTTP', () async {
      final requests = <http.Request>[];
      final errors = <String>[];
      final output = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore(),
        out: output.add,
        error: errors.add,
        handler: (r) async {
          requests.add(r);
          return http.Response('', 204);
        },
      );
      expect(await runner.run(['devices', '--forget', '750f']), 1);
      expect(requests, isEmpty);
      expect(errors.single, contains('not signed in; run login first'));
    });
  });

  group('fa network devices listing (this device + duplicate names)', () {
    test('marks the current device and warns once per shared name', () async {
      final output = <String>[];
      final runner = commandRunner(
        store: MemoryNetworkStore()
          ..account = const NetworkAccount(accessToken: 'account-jwt')
          ..device = const NetworkDeviceCredentials(
            deviceId: 'c5b0b2ce8241',
            deviceToken: 'device-secret',
            name: 'EPBYGROW03B0',
          ),
        out: output.add,
        handler: (_) async => http.Response(
          jsonEncode({
            'devices': [
              {'deviceId': '750f324b46ea', 'name': 'EPBYGROW03B0'},
              {'deviceId': 'c5b0b2ce8241', 'name': 'EPBYGROW03B0'},
              {'deviceId': '59ab681d2a10', 'name': 'EPBYGROW03B0'},
              {'deviceId': '24d03831b8a6', 'name': 'MacBook-Pro.local'},
              {
                'deviceId': '3c2db06efb74',
                'name': 'MacBook-Pro.local',
                'friendlyName': 'office',
              },
              {'deviceId': 'd06758af436e', 'name': 'iPhone'},
              {
                'deviceId': 'dead0000dead',
                'name': 'EPBYGROW03B0',
                'revokedAt': '2026-11-01T00:00:00Z',
              },
            ],
          }),
          200,
        ),
      );
      expect(await runner.run(['devices']), 0);
      expect(output.first, 'devices: 7');
      expect(
        output[1],
        '750f324b46ea  EPBYGROW03B0',
        reason: 'a clone of this name, not this device',
      );
      expect(output[2], 'c5b0b2ce8241  EPBYGROW03B0 (this device)');
      expect(output[4], '24d03831b8a6  MacBook-Pro.local');
      expect(
        output[5],
        '3c2db06efb74  office (host: MacBook-Pro.local)',
        reason: 'a friendly name tells the clones apart: no warning for it',
      );
      expect(
        output[7],
        'dead0000dead  EPBYGROW03B0 [revoked]',
        reason: 'a revoked clone keeps no socket: not counted',
      );
      expect(output.sublist(8), [
        '⚠ 3 devices named "EPBYGROW03B0" — stale clones keep their '
            'socket: fa network devices --forget <id>',
      ]);
    });

    test('duplicateDeviceNameWarnings: one line per shared live name', () {
      expect(
        duplicateDeviceNameWarnings(const [
          DeviceSummary(deviceId: 'a', name: 'one'),
          DeviceSummary(deviceId: 'b', name: 'two'),
          DeviceSummary(deviceId: 'c', name: ' '),
          DeviceSummary(deviceId: 'd', name: ''),
        ]),
        isEmpty,
      );
      expect(
        duplicateDeviceNameWarnings([
          const DeviceSummary(deviceId: 'a', name: 'x', friendlyName: 'Laptop'),
          const DeviceSummary(deviceId: 'b', name: 'x', friendlyName: 'Desk'),
          const DeviceSummary(deviceId: 'c', name: 'x'),
          const DeviceSummary(deviceId: 'd', name: 'y', revokedAt: null),
          DeviceSummary(
            deviceId: 'e',
            name: 'y',
            revokedAt: DateTime.utc(2026, 11, 1),
          ),
        ]),
        isEmpty,
        reason:
            'display names Laptop, Desk and x are distinct; a revoked y '
            'keeps no socket: no pair',
      );
      expect(
        duplicateDeviceNameWarnings(const [
          DeviceSummary(deviceId: 'a', name: 'x'),
          DeviceSummary(deviceId: 'b', name: 'x'),
          DeviceSummary(deviceId: 'c', name: 'x'),
          DeviceSummary(deviceId: 'd', name: 'y'),
          DeviceSummary(deviceId: 'e', name: 'y'),
        ]),
        [
          '⚠ 3 devices named "x" — stale clones keep their socket: fa network '
              'devices --forget <id>',
          '⚠ 2 devices named "y" — stale clones keep their socket: fa network '
              'devices --forget <id>',
        ],
      );
    });
  });

  group('fa network status connector line (shared daemon health)', () {
    const sentence =
        'device identity conflict: another machine holds device device-1 '
        '(4 consecutive 4001 since 2026-12-03T10:00:00.000Z) — on the machine '
        'that must NOT keep this identity run: fa network logout && fa network '
        'login';
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(accessToken: 'account-jwt')
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-1',
        deviceToken: 'device-secret',
        name: 'host',
      );

    test(
      'running pid/port + link, and the conflict sentence with its fix',
      () async {
        final output = <String>[];
        final runner = commandRunner(
          store: store,
          out: output.add,
          handler: (_) async => http.Response('{}', 500),
          connectorHealth: () async => const ConnectorDaemonHealth(
            pid: 4242,
            port: 5151,
            deviceId: 'device-1',
            phase: 'disconnected',
            link: ConnectorDaemonLink.conflict,
            conflict: sentence,
          ),
        );
        expect(await runner.run(['status']), 0);
        expect(output, [
          'account: signed in',
          'access expiry: not declared',
          'device: device-1 (host)',
          'personal network: -',
          'phase: enrolled',
          'connector: running (pid=4242 port=5151) link=conflict',
          sentence,
        ]);
      },
    );

    test('a connected daemon prints link=up; a dead one prints stopped; no '
        'seam (hub plugin) prints no connector line at all', () async {
      final output = <String>[];
      ConnectorDaemonHealth? health = const ConnectorDaemonHealth(
        pid: 4242,
        deviceId: 'device-1',
        phase: 'connected',
        link: ConnectorDaemonLink.up,
      );
      final runner = commandRunner(
        store: store,
        out: output.add,
        handler: (_) async => http.Response('{}', 500),
        connectorHealth: () async => health,
      );
      expect(await runner.run(['status']), 0);
      expect(output.last, 'connector: running (pid=4242) link=up');
      health = null;
      await runner.run(['status']);
      expect(output.last, 'connector: stopped');
      final plain = commandRunner(
        store: store,
        out: output.add,
        handler: (_) async => http.Response('{}', 500),
      );
      final before = output.length;
      expect(await plain.run(['status']), 0);
      expect(output.sublist(before), isNot(contains(contains('connector:'))));
    });
  });

  group('fa network status autostart row (gh-2605, read-only seam)', () {
    final store = MemoryNetworkStore()
      ..account = const NetworkAccount(
        accessToken: '[REDACTED:Sensitive-Value]',
      )
      ..device = const NetworkDeviceCredentials(
        deviceId: 'device-1',
        deviceToken: 'device-secret-token',
        name: 'host',
      );

    Future<List<String>> statusLines(
      NetworkAutostartStatusReader? autostartStatus,
    ) async {
      final output = <String>[];
      final runner = commandRunner(
        store: store,
        out: output.add,
        handler: (_) async => http.Response('{}', 500),
        connectorHealth: () async => null,
        autostartStatus: autostartStatus,
      );
      expect(await runner.run(['status']), 0);
      return output;
    }

    test(
      'the exact definition rows beside the unchanged connector line',
      () async {
        expect(
          await statusLines(() async => 'autostart: launchd dev.fa.connector'),
          contains('autostart: launchd dev.fa.connector'),
        );
        expect(
          await statusLines(
            () async => 'autostart: systemd fa-connector.service',
          ),
          contains('autostart: systemd fa-connector.service'),
        );
        expect(
          await statusLines(() async => 'autostart: not installed'),
          contains('autostart: not installed'),
        );
        expect(
          await statusLines(() async => 'autostart: unsupported'),
          contains('autostart: unsupported'),
        );
      },
    );

    test('no seam or a null answer prints no autostart line', () async {
      final withoutSeam = await statusLines(null);
      expect(
        withoutSeam.where((line) => line.startsWith('autostart:')),
        isEmpty,
      );
      final nullAnswer = await statusLines(() async => null);
      expect(
        nullAnswer.where((line) => line.startsWith('autostart:')),
        isEmpty,
      );
    });

    test('status stays read-only and leaks no credential, token or stamp '
        'payload', () async {
      const stampVersion = '9.9.9-stamp-sentinel';
      var reads = 0;
      final output = await statusLines(() async {
        reads++;
        return 'autostart: launchd dev.fa.connector';
      });
      expect(reads, 1, reason: 'exactly one read-only status probe');
      final joined = output.join('\n');
      expect(joined.contains('device-secret-token'), isFalse);
      expect(joined.contains(stampVersion), isFalse);
      expect(joined.contains('autostart: launchd dev.fa.connector'), isTrue);
    });
  });
}

// gh-2592: the machine's connector daemon follows the account lifecycle.
void daemonLifecycleTests() {
  group('fa network daemon lifecycle (gh-2592)', () {
    late Directory home;
    late FileNetworkCredentialStore store;
    late List<String> output;
    late List<String> errors;

    setUp(() async {
      home = await Directory.systemTemp.createTemp('fa_net_lifecycle');
      store = FileNetworkCredentialStore(home.path);
      output = [];
      errors = [];
    });

    tearDown(() async {
      if (await home.exists()) await home.delete(recursive: true);
    });

    test('login --jwt tells the host `enrolled`; logout tells `loggedOut` '
        'BEFORE the credentials are cleared', () async {
      final events = <NetworkDaemonEvent>[];
      final deviceAtLogout = <bool>[];
      final runner = commandRunner(
        store: store,
        handler: (_) => throw StateError('no HTTP expected'),
        out: output.add,
        error: errors.add,
        daemonLifecycle: (event) async {
          events.add(event);
          if (event == NetworkDaemonEvent.loggedOut) {
            deviceAtLogout.add(await store.readAccount() != null);
          }
        },
      );
      expect(
        await runner.run([
          'login',
          '--jwt',
          jwt({'sub': 'user-1'}),
        ]),
        0,
      );
      expect(events, [NetworkDaemonEvent.enrolled]);
      expect(await runner.run(['logout']), 0);
      expect(events, [
        NetworkDaemonEvent.enrolled,
        NetworkDaemonEvent.loggedOut,
      ]);
      expect(deviceAtLogout, [true], reason: 'the daemon stops first');
      expect(await store.readAccount(), isNull);
      expect(errors, isEmpty);
    });

    test('a failing follow-up is reported, never fatal', () async {
      final runner = commandRunner(
        store: store,
        handler: (_) => throw StateError('no HTTP expected'),
        out: output.add,
        error: errors.add,
        daemonLifecycle: (_) async => throw StateError('launchctl down'),
      );
      expect(
        await runner.run([
          'login',
          '--jwt',
          jwt({'sub': 'user-1'}),
        ]),
        0,
        reason: 'the credentials are in place regardless',
      );
      expect(errors.single, contains('connector daemon follow-up failed'));
      expect(errors.single, contains('launchctl down'));
      expect(await store.readAccount(), isNotNull);
    });

    test('a host without the seam (hub plugin runner) hears nothing', () async {
      final runner = commandRunner(
        store: store,
        handler: (_) => throw StateError('no HTTP expected'),
        out: output.add,
        error: errors.add,
      );
      expect(
        await runner.run([
          'login',
          '--jwt',
          jwt({'sub': 'user-1'}),
        ]),
        0,
      );
      expect(await runner.run(['logout']), 0);
      expect(errors, isEmpty);
    });
  });
}

NetworkCommandRunner commandRunner({
  required NetworkCredentialStore store,
  required Future<http.Response> Function(http.Request) handler,
  void Function(String)? out,
  void Function(String)? error,
  String platform = 'test-os',
  String deviceName = 'test-host',
  NetworkStartOAuthReceiver? startReceiver,
  NetworkOpenAuthUrl? openUrl,
  NetworkRosterReader? rosterReader,
  Future<String?> Function(String, {bool secret})? prompt,
  NetworkConnectorHealthReader? connectorHealth,
  NetworkDaemonLifecycle? daemonLifecycle,
  NetworkAutostartStatusReader? autostartStatus,
}) {
  final client = MockClient(handler);
  return NetworkCommandRunner(
    store: store,
    accountClient: NetworkAccountClient(
      baseUrl: 'https://auth.test',
      httpClient: client,
      clock: () => DateTime.utc(2026),
    ),
    deviceClient: DeviceEnrollmentClient(httpClient: client),
    relayBaseUrl: 'https://relay.test',
    deviceName: deviceName,
    platform: platform,
    startReceiver: startReceiver,
    openUrl: openUrl,
    rosterReader: rosterReader,
    connectorHealth: connectorHealth,
    daemonLifecycle: daemonLifecycle,
    autostartStatus: autostartStatus,
    prompt: prompt,
    clock: () => DateTime.utc(2026),
    out: out,
    error: error,
  );
}

String jwt(Map<String, Object?> claims) {
  String part(Map<String, Object?> json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  return '${part({'alg': 'none', 'typ': 'JWT'})}.${part(claims)}.signature';
}

final class _FakeReceiver implements NetworkOAuthCallbackReceiver {
  _FakeReceiver(this._callback);

  final Uri _callback;
  bool closed = false;

  @override
  Uri get redirectUri => Uri.parse('http://127.0.0.1:9876/callback');

  @override
  Future<Uri> get callback async => _callback;

  @override
  Future<void> close() async => closed = true;
}
