// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2410: the daemon host's periodic session-catalog pass is single-flight
// and gated on the upstream link. Ticks are fired by hand through the
// host's timer seam; the store parks loads to stretch a pass past its
// interval — exactly the production overlap that burned CPU on large
// stores.

import 'dart:convert';

import 'package:flutter_agent_harness/src/cli/network_presence.dart';
import 'package:flutter_agent_harness/src/network/connector/multi_session_connector_host.dart';
import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:flutter_agent_harness/src/session/session_catalog.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:test/test.dart';

import 'fake_catalog_poll.dart';
import 'fake_device_server.dart';

const _device = NetworkDeviceCredentials(
  deviceId: 'dev-mac-1',
  deviceToken: 'tok-device-1',
  personalNetworkId: 'net-personal',
);

MultiSessionConnectorHost _build({
  required FakeDeviceServer server,
  required GatedCatalogStore store,
  required FakeTimers timers,
  String? traceSide,
  void Function(String line)? onLog,
}) => MultiSessionConnectorHost(
  device: _device,
  baseUrl: 'https://network.fa1.dev',
  ticketProvider: () async => 'ticket-1',
  transport: server.transport,
  catalogStore: store,
  catalogPollTimerFactory: timers.call,
  rosterDebounce: const Duration(milliseconds: 10),
  traceSide: traceSide,
  onLog: onLog,
);

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting');
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

void main() {
  test('[dm-trace] the host\'s traceSide reaches every line of the connector '
      'stack it builds (docs/dm-tracing.md)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(_device.deviceId, networks: const ['net-personal']);
    final store = GatedCatalogStore();
    final timers = FakeTimers();
    final logs = <String>[];
    final host = _build(
      server: server,
      store: store,
      timers: timers,
      traceSide: 'test-side',
      onLog: logs.add,
    );
    addTearDown(host.dispose);
    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    final traceLines = logs.where((line) => line.startsWith('[dm-trace] '));
    expect(traceLines, isNotEmpty);
    expect(
      traceLines.where((line) => !line.contains(' side=test-side ')),
      isEmpty,
      reason: 'no SDK trace line without the owning host\'s side tag',
    );
    expect(
      traceLines.any((line) => line.contains('hop=upstream_open ')),
      isTrue,
      reason: 'the upstream client is threaded',
    );
  });

  test('subagent sessions never reach the roster: no upserts, an '
      'authoritative retraction for previously published rows', () async {
    final patches = <Map<String, Object?>>[];
    final server = FakeDeviceServer()
      ..seedDevice(_device.deviceId, networks: const ['net-personal']);
    final store = GatedCatalogStore()..rows = _subagentCatalog;
    final timers = FakeTimers();
    final host = MultiSessionConnectorHost(
      device: _device,
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-1',
      transport: server.transport,
      catalogStore: store,
      catalogPollTimerFactory: timers.call,
      rosterDebounce: const Duration(milliseconds: 10),
      rosterClient: DeviceEnrollmentClient(
        httpClient: MockClient((request) async {
          if (request.method == 'PATCH') {
            patches.add(jsonDecode(request.body) as Map<String, Object?>);
          }
          return http.Response('{"patched":"dev-mac-1"}', 200);
        }),
      ),
    );
    addTearDown(host.dispose);

    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await _waitFor(() => patches.isNotEmpty);

    final upserted = <String>{};
    final retracted = <String>{};
    for (final patch in patches) {
      for (final row in (patch['sessions'] as List? ?? const [])) {
        final map = row as Map<String, Object?>;
        final id = map['id']! as String;
        final networks = (map['networks'] as List? ?? const []);
        if (map['state'] == 'offline' && networks.isEmpty) {
          retracted.add(id);
        } else {
          upserted.add(id);
        }
      }
    }
    expect(upserted, contains('main-session'));
    expect(
      upserted,
      isNot(contains('subagent-session')),
      reason:
          'owner 2026-12-07: subagent sessions must not appear in the '
          'phone session/agent list',
    );
    expect(
      retracted,
      contains('subagent-session'),
      reason:
          'rows published before the filter are authoritatively '
          'deleted server-side (offline + networks=[])',
    );
  });

  test('a registered live session takes the CATALOG title even when its '
      'IPC displayName is null (old binaries register nameless)', () async {
    final patches = <Map<String, Object?>>[];
    final server = FakeDeviceServer()
      ..seedDevice(_device.deviceId, networks: const ['net-personal']);
    final store = GatedCatalogStore()..rows = _subagentCatalog;
    final timers = FakeTimers();
    final host = MultiSessionConnectorHost(
      device: _device,
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-1',
      transport: server.transport,
      catalogStore: store,
      catalogPollTimerFactory: timers.call,
      rosterDebounce: const Duration(milliseconds: 10),
      rosterClient: DeviceEnrollmentClient(
        httpClient: MockClient((request) async {
          if (request.method == 'PATCH') {
            patches.add(jsonDecode(request.body) as Map<String, Object?>);
          }
          return http.Response('{"patched":"dev-mac-1"}', 200);
        }),
      ),
    );
    addTearDown(host.dispose);

    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await host.registerSession(
      const CliNetworkSession(sessionId: 'main-session', mailboxPrefix: 'cli'),
    );
    await _waitFor(
      () => patches.any((patch) {
        for (final row in (patch['sessions'] as List? ?? const [])) {
          final map = row as Map<String, Object?>;
          if (map['id'] == 'main-session' && map['state'] == 'live') {
            return true;
          }
        }
        return false;
      }),
    );

    final liveTitles = <String?>[
      for (final patch in patches)
        for (final row in (patch['sessions'] as List? ?? const []))
          if ((row as Map<String, Object?>)['id'] == 'main-session' &&
              row['state'] == 'live')
            row['title'] as String?,
    ];
    expect(
      liveTitles.last,
      'main session',
      reason:
          'the catalog owns the title; the IPC displayName is only a '
          'fallback for sessions the catalog has not discovered yet',
    );

    await host.registerSession(
      const CliNetworkSession(
        sessionId: 'uncatalogued-session',
        mailboxPrefix: 'cli',
        cwd: '/tmp/folder-fallback',
      ),
    );
    await _waitFor(
      () => patches.any(
        (patch) => (patch['sessions'] as List? ?? const []).any(
          (row) =>
              (row as Map<String, Object?>)['id'] == 'uncatalogued-session' &&
              row['state'] == 'live',
        ),
      ),
    );
    List<Map<String, Object?>> uncataloguedRows() => <Map<String, Object?>>[
      for (final patch in patches)
        for (final row in (patch['sessions'] as List? ?? const []))
          if ((row as Map<String, Object?>)['id'] == 'uncatalogued-session')
            row,
    ];
    expect(
      uncataloguedRows().last['title'],
      'folder-fallback',
      reason:
          'an absent catalog row still needs a human title, not CLI · '
          'folder in the app',
    );

    await host.stop();
    expect(
      uncataloguedRows().last['state'],
      'offline',
      reason:
          'a registered uncatalogued session must not remain live after '
          'the daemon stops',
    );
  });

  test('a tick landing during a running refresh starts no second load; the '
      'piled-up ticks re-run once; the schedule is one 30 s timer', () async {
    final server = FakeDeviceServer()
      ..seedDevice(_device.deviceId, networks: const ['net-personal']);
    final store = GatedCatalogStore();
    final timers = FakeTimers();
    final host = _build(server: server, store: store, timers: timers);
    addTearDown(host.dispose);

    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    expect(timers.created, hasLength(1));
    expect(timers.live.interval, const Duration(seconds: 30));
    expect(store.loads, 1, reason: 'the initial full refresh at start');

    // The pass outlasts its interval: ticks pile up while it runs.
    store.gate = true;
    timers.fire();
    await pumpEventQueue();
    expect(store.loads, 2);
    timers.fire(3);
    await pumpEventQueue();
    expect(store.loads, 2, reason: 'no overlapping loadSessions');

    store.gate = false;
    await store.release();
    expect(store.loads, 3, reason: 'the coalesced ticks re-run once');

    timers.fire();
    await pumpEventQueue();
    expect(store.loads, 4, reason: 'the cadence resumes');
  });

  test('ticks while the link is down never load the store; reconnect refreshes '
      'exactly once', () async {
    final server = FakeDeviceServer()
      ..seedDevice(_device.deviceId, networks: const ['net-personal']);
    final store = GatedCatalogStore();
    final timers = FakeTimers();
    final host = _build(server: server, store: store, timers: timers);
    addTearDown(host.dispose);

    await host.start();
    expect(store.loads, 1, reason: 'the initial full refresh at start');
    // Still dialing: ticks are no-ops.
    timers.fire(2);
    await pumpEventQueue();
    expect(store.loads, 1);

    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await pumpEventQueue();
    expect(store.loads, 1, reason: 'a clean first connect needs no refresh');
    timers.fire();
    await pumpEventQueue();
    expect(store.loads, 2);

    server.dropAll();
    await _waitFor(() => host.phase != ConnectorLinkState.connected);
    timers.fire(2);
    await pumpEventQueue();
    expect(store.loads, 2, reason: 'disconnected ticks are no-ops');

    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await pumpEventQueue();
    expect(store.loads, 3, reason: 'one refresh on reconnect');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(store.loads, 3);
  });
}

final _subagentCatalog = [
  SessionCatalogEntry(
    id: 'main-session',
    live: false,
    cwd: '/tmp/main',
    lastActiveAt: DateTime.utc(2026, 12, 7),
    title: 'main session',
  ),
  SessionCatalogEntry(
    id: 'subagent-session',
    live: false,
    cwd: '/tmp/main',
    lastActiveAt: DateTime.utc(2026, 12, 6),
    title: 'task child',
    isSubagent: true,
  ),
];
