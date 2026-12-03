// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:flutter_agent_harness/src/cli/network_presence.dart';
import 'package:flutter_agent_harness/src/cli/network_store.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:flutter_agent_harness/src/network/network_roster.dart';
import 'package:test/test.dart';

void main() {
  test(
    'live CLI session publishes mailbox agent + session presence rows',
    () async {
      final socket = _FakeSocket();
      final transport = _FakeTransport(socket);
      final controller = NetworkPresenceController(
        device: const NetworkDeviceCredentials(
          deviceId: 'device-1',
          deviceToken: 'device-secret',
          personalNetworkId: 'personal-1',
        ),
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket-1',
        transport: transport,
        idFactory: sequentialIds(),
      );

      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'session-1',
          mailboxPrefix: 'mailbox-1',
        ),
      );
      final frame = await _waitForPresence(socket, state: 'live');

      // Presence is device-level; network membership is registry-enforced.
      expect(frame.network, isNull);
      expect(frame.from, isNull);
      final agents = (frame.payload['agents']! as List).cast<Map>();
      expect(agents, hasLength(1));
      expect(agents.single['address'], 'mailbox-1@device-1');
      expect(agents.single['state'], 'live');
      final sessions = (frame.payload['sessions']! as List).cast<Map>();
      expect(sessions, hasLength(1));
      expect(sessions.single['id'], 'session-1');
      expect(sessions.single['state'], 'live');
      expect(transport.dials.single.scheme, 'wss');
      expect(transport.dials.single.host, 'relay.test');
      expect(transport.dials.single.path, '/ws');
      expect(transport.dials.single.queryParameters['ticket'], 'ticket-1');
      expect(
        transport.dials.single.toString(),
        isNot(contains('device-secret')),
      );

      controller.setBusy(true);
      await _waitForPresence(socket, state: 'busy');
      await controller.dispose();
      expect(socket.closed, isTrue);
    },
  );

  test('start publishes the personal roster projection and dispose retracts '
      'it', () async {
    final requests = <http.Request>[];
    const device = NetworkDeviceCredentials(
      deviceId: 'device-1',
      deviceToken: 'device-secret',
      personalNetworkId: 'personal-1',
    );
    final store = MemoryNetworkStore()..device = device;
    final controller = NetworkPresenceController(
      device: device,
      dmKeyStore: store,
      baseUrl: 'https://relay.test',
      ticketProvider: () async => 'ticket-1',
      transport: _FakeTransport(_FakeSocket()),
      rosterClient: DeviceEnrollmentClient(
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(jsonEncode({'patched': 'device-1'}), 200);
        }),
      ),
      rosterDebounce: const Duration(milliseconds: 10),
      // Pacing (≤ 1 roster PATCH per 2 s) is the limiter's own unit
      // test; these projection tests disable it.
      rosterMinInterval: Duration.zero,
      idFactory: sequentialIds(),
    );

    await controller.startSession(
      const CliNetworkSession(
        sessionId: 'session-1',
        mailboxPrefix: 'mailbox-1',
      ),
    );
    await _waitForRosterPatches(requests, 1);

    expect(requests.single.method, 'PATCH');
    expect(requests.single.url.path, '/api/devices/device-1/roster');
    expect(requests.single.headers['authorization'], 'Bearer device-secret');
    expect(jsonDecode(requests.single.body), {
      'agents': [
        {
          'name': 'mailbox-1',
          'state': 'live',
          'exposed': true,
          'dmPub': isA<String>(),
        },
      ],
      'sessions': [
        {
          'id': 'session-1',
          'state': 'live',
          'networks': ['personal-1'],
        },
      ],
    });
    final livePatch = jsonDecode(requests.single.body) as Map;
    final liveDmPub = (livePatch['agents'] as List).single['dmPub'] as String;
    expect(base64Decode(liveDmPub), hasLength(32));
    expect(store.device?.dmPrivateKeys.keys, {'mailbox-1@device-1'});

    await controller.dispose();

    expect(requests, hasLength(2));
    expect(jsonDecode(requests.last.body), {
      'agents': [
        {
          'name': 'mailbox-1',
          'state': 'offline',
          'exposed': false,
          'dmPub': liveDmPub,
        },
      ],
      'sessions': [
        {
          'id': 'session-1',
          'state': 'offline',
          'networks': ['personal-1'],
        },
      ],
    });
  });

  test('controller restart restores the persisted agent DM key', () async {
    final requests = <http.Request>[];
    const device = NetworkDeviceCredentials(
      deviceId: 'device-1',
      deviceToken: 'device-secret',
      personalNetworkId: 'personal-1',
    );
    final store = MemoryNetworkStore()..device = device;
    final rosterClient = DeviceEnrollmentClient(
      httpClient: MockClient((request) async {
        requests.add(request);
        return http.Response(jsonEncode({'patched': 'device-1'}), 200);
      }),
    );

    NetworkPresenceController controller() => NetworkPresenceController(
      device: device,
      dmKeyStore: store,
      baseUrl: 'https://relay.test',
      ticketProvider: () async => 'ticket-1',
      transport: _FakeTransport(_FakeSocket()),
      rosterClient: rosterClient,
      rosterDebounce: Duration.zero,
      rosterMinInterval: Duration.zero,
      idFactory: sequentialIds(),
    );

    final first = controller();
    await first.startSession(
      const CliNetworkSession(
        sessionId: 'session-1',
        mailboxPrefix: 'mailbox-1',
      ),
    );
    await _waitForRosterPatches(requests, 1);
    final firstPatch = jsonDecode(requests.single.body) as Map;
    final firstPub = (firstPatch['agents'] as List).single['dmPub'];
    final storedKeys = store.device?.dmPrivateKeys;
    await first.dispose();

    final second = controller();
    await second.startSession(
      const CliNetworkSession(
        sessionId: 'session-1',
        mailboxPrefix: 'mailbox-1',
      ),
    );
    await _waitForRosterPatches(requests, 3);
    final restartedPatch = jsonDecode(requests[2].body) as Map;
    expect((restartedPatch['agents'] as List).single['dmPub'], firstPub);
    expect(store.device?.dmPrivateKeys, storedKeys);
    await second.dispose();
  });

  test(
    'session switch merges the new live session and retires the old one',
    () async {
      final requests = <http.Request>[];
      final socket = _FakeSocket();
      final controller = NetworkPresenceController(
        device: const NetworkDeviceCredentials(
          deviceId: 'device-1',
          deviceToken: 'device-secret',
          personalNetworkId: 'personal-1',
        ),
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket-1',
        transport: _FakeTransport(socket),
        rosterClient: DeviceEnrollmentClient(
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode({'patched': 'device-1'}), 200);
          }),
        ),
        rosterDebounce: const Duration(milliseconds: 10),
        rosterMinInterval: Duration.zero,
        idFactory: sequentialIds(),
      );

      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'session-1',
          mailboxPrefix: 'mailbox-1',
        ),
      );
      await _waitForRosterPatches(requests, 1);
      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'session-2',
          mailboxPrefix: 'mailbox-1',
        ),
      );
      await _waitForRosterPatches(requests, 2);

      expect(requests, hasLength(2));
      final first = jsonDecode(requests.first.body) as Map<String, Object?>;
      expect(first['agents'], [
        {
          'name': 'mailbox-1',
          'state': 'live',
          'exposed': true,
          'dmPub': isA<String>(),
        },
      ], reason: 'the agent row rides the first PATCH');
      final patch = jsonDecode(requests.last.body) as Map<String, Object?>;
      // gh-2592: an unchanged agent row is a no-op the limiter drops from
      // the second PATCH (the server already holds it); only the session
      // rows change. If present, it must be byte-identical to the first.
      expect(patch['agents'], anyOf(isEmpty, first['agents']));
      expect(patch['sessions'], [
        {
          'id': 'session-1',
          'state': 'offline',
          'networks': ['personal-1'],
        },
        {
          'id': 'session-2',
          'state': 'live',
          'networks': ['personal-1'],
        },
      ]);
      await controller.dispose();
    },
  );

  test(
    'roster PATCHes ride the shared limiter: a change burst is coalesced '
    'and never beats the per-device budget (eviction-storm hardening)',
    () async {
      final requests = <http.Request>[];
      final sentAt = <DateTime>[];
      final controller = NetworkPresenceController(
        device: const NetworkDeviceCredentials(
          deviceId: 'device-1',
          deviceToken: 'device-secret',
          personalNetworkId: 'personal-1',
        ),
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket-1',
        transport: _FakeTransport(_FakeSocket()),
        rosterClient: DeviceEnrollmentClient(
          httpClient: MockClient((request) async {
            requests.add(request);
            sentAt.add(DateTime.now());
            return http.Response(jsonEncode({'patched': 'device-1'}), 200);
          }),
        ),
        rosterDebounce: const Duration(milliseconds: 10),
        rosterMinInterval: const Duration(milliseconds: 300),
        idFactory: sequentialIds(),
      );
      addTearDown(controller.dispose);

      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'session-1',
          mailboxPrefix: 'mailbox-1',
        ),
      );
      await _waitForRosterPatches(requests, 1);
      // Five flips inside one debounce window → ONE merged PATCH, and that
      // PATCH waits for the budget slot after the first one.
      for (var i = 0; i < 5; i++) {
        controller.setBusy(i.isEven);
      }
      await _waitForRosterPatches(requests, 2);
      expect(requests, hasLength(2));
      expect(
        sentAt[1].difference(sentAt[0]),
        greaterThanOrEqualTo(const Duration(milliseconds: 250)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(requests, hasLength(2), reason: 'the burst coalesced');
      final agents = (jsonDecode(requests.last.body) as Map)['agents'] as List;
      // i = 0..4 → the last flip is setBusy(true).
      expect(agents.single['state'], 'busy', reason: 'latest flip wins');
    },
  );

  test('roster frames become a debug device list', () async {
    final socket = _FakeSocket(
      roster: NetworkEnvelope(
        kind: NetworkEnvelopeKind.roster,
        msgId: 'roster-1',
        ts: '2026-01-01T00:00:00Z',
        network: 'personal-1',
        payload: {
          'devices': [
            {
              'deviceId': 'device-2',
              'name': 'build-box',
              'friendlyName': 'Builder',
              'presence': 'online',
              'agents': [
                {'address': 'agent-1@device-2'},
              ],
              'sessions': [
                {'id': 'session-9'},
              ],
            },
          ],
        },
      ),
    );
    final controller = NetworkPresenceController(
      device: const NetworkDeviceCredentials(
        deviceId: 'device-1',
        deviceToken: 'device-secret',
        personalNetworkId: 'personal-1',
      ),
      baseUrl: 'https://relay.test',
      ticketProvider: () async => 'ticket-1',
      transport: _FakeTransport(socket),
      idFactory: sequentialIds(),
    );

    final rows = await readNetworkDeviceRoster(
      controller,
      timeout: const Duration(seconds: 1),
      settleTime: Duration.zero,
    );
    expect(rows, hasLength(1));
    expect(rows.single.deviceId, 'device-2');
    expect(rows.single.name, 'Builder');
    expect(rows.single.presence, 'online');
    expect(rows.single.networkIds, {'personal-1'});
    expect(rows.single.agentAddresses, {'agent-1@device-2'});
    expect(rows.single.sessionIds, {'session-9'});
    expect(
      rows.single.format(),
      'device-2  Builder  online  networks=personal-1 agents=1 sessions=1',
    );
  });

  test('roster parser tolerates nested, compact, and malformed variants', () {
    final rows = parseNetworkDeviceRoster([
      NetworkEnvelope(
        kind: NetworkEnvelopeKind.presence,
        msgId: 'ignored',
        ts: '2026-01-01T00:00:00Z',
      ),
      NetworkEnvelope(
        kind: NetworkEnvelopeKind.roster,
        msgId: 'roster-variants',
        ts: '2026-01-01T00:00:00Z',
        network: 'inherited',
        payload: {
          'devices': [
            'not-a-device',
            {'name': 'missing-id'},
          ],
          'device': {
            'id': 'single',
            'agents': 'not-a-list',
            'sessions': 'not-a-list',
          },
          'networks': [
            'not-a-network',
            {
              'id': 'nested-a',
              'device': {
                'deviceId': 'nested',
                'networkId': 'row-network',
                'agents': [
                  {'address': 'direct@nested'},
                  {'name': 'worker', 'deviceId': 'nested'},
                  {'name': 'missing-device'},
                  {'deviceId': 'missing-name'},
                  'raw-agent',
                  '',
                  42,
                ],
                'sessions': [
                  {'sessionId': 'fallback'},
                  'raw-session',
                ],
              },
            },
            {
              'networkId': 'nested-b',
              'devices': [
                {'deviceId': 'second'},
              ],
            },
            {
              'id': '',
              'device': {'deviceId': 'inherits-empty'},
            },
            {
              'device': {'deviceId': 'inherits-missing'},
            },
          ],
          'roster': {'deviceId': 'nested-roster', 'name': 'Roster'},
          'deviceId': 'compact',
        },
      ),
    ]);

    expect(rows.map((row) => row.deviceId), [
      'compact',
      'inherits-empty',
      'inherits-missing',
      'nested',
      'nested-roster',
      'second',
      'single',
    ]);
    final nested = rows.singleWhere((row) => row.deviceId == 'nested');
    expect(nested.networkIds, {'nested-a', 'row-network'});
    expect(nested.agentAddresses, {
      'direct@nested',
      'worker@nested',
      'raw-agent',
    });
    expect(nested.sessionIds, {'fallback', 'raw-session'});
    expect(rows.singleWhere((row) => row.deviceId == 'second').networkIds, {
      'nested-b',
    });
    expect(
      rows.singleWhere((row) => row.deviceId == 'inherits-empty').networkIds,
      {'inherited'},
    );
    expect(
      rows.singleWhere((row) => row.deviceId == 'inherits-missing').networkIds,
      {'inherited'},
    );
  });
}

Future<void> _waitForRosterPatches(
  List<http.Request> requests,
  int count,
) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (requests.length >= count) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('expected $count roster patches, got ${requests.length}');
}

Future<NetworkEnvelope> _waitForPresence(
  _FakeSocket socket, {
  required String state,
}) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    for (final frame in socket.sent) {
      if (frame.kind != NetworkEnvelopeKind.presence) continue;
      final agents = frame.payload['agents'];
      if (agents is List &&
          agents.any((agent) => agent is Map && agent['state'] == state)) {
        return frame;
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  throw StateError('no $state presence frame; sent=${socket.sent}');
}

final class _FakeTransport implements ConnectorTransport {
  _FakeTransport(this.socket);

  final _FakeSocket socket;
  final dials = <Uri>[];

  @override
  Future<ConnectorSocket> dial(Uri url, String ticket) async {
    dials.add(url);
    return socket;
  }
}

final class _FakeSocket implements ConnectorSocket {
  _FakeSocket({this.roster});

  final NetworkEnvelope? roster;
  final sent = <NetworkEnvelope>[];
  final _incoming = StreamController<NetworkEnvelope>.broadcast();
  bool closed = false;

  @override
  Stream<NetworkEnvelope> get frames => _incoming.stream;

  @override
  bool get isOpen => !closed;

  @override
  Future<void> send(NetworkEnvelope envelope) async {
    if (closed) throw StateError('closed');
    sent.add(envelope);
    if (envelope.kind == NetworkEnvelopeKind.hello) {
      scheduleMicrotask(() {
        if (closed) return;
        _incoming.add(
          NetworkEnvelope(
            kind: NetworkEnvelopeKind.helloOk,
            msgId: 'hello-ok-1',
            refId: envelope.msgId,
            ts: '2026-01-01T00:00:00Z',
          ),
        );
        final roster = this.roster;
        if (roster != null) _incoming.add(roster);
      });
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _incoming.close();
  }
}

String Function() sequentialIds() {
  var sequence = 0;
  return () => 'id-${++sequence}';
}
