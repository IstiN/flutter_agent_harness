// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/src/cli/network_presence.dart';
import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:flutter_agent_harness/src/session/session_catalog.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../network/connector/fake_catalog_poll.dart';
import '../network/connector/fake_device_server.dart';

final class _FakeCatalogStore implements SessionCatalogStore {
  _FakeCatalogStore(this.rows);

  List<SessionCatalogEntry> rows;
  var loads = 0;

  @override
  Future<List<SessionCatalogEntry>> loadSessions({
    Set<String> liveSessionIds = const {},
  }) async {
    loads++;
    return [
      for (final row in rows)
        SessionCatalogEntry(
          id: row.id,
          live: liveSessionIds.contains(row.id),
          isSubagent: row.isSubagent,
          title: row.title,
          snippet: row.snippet,
          sessionName: row.sessionName,
          cwd: row.cwd,
          lastActiveAt: row.lastActiveAt,
        ),
    ];
  }
}

SessionCatalogEntry _row(
  String id, {
  String? title,
  String? snippet,
  DateTime? lastActiveAt,
  bool isSubagent = false,
}) => SessionCatalogEntry(
  id: id,
  live: false,
  isSubagent: isSubagent,
  title: title ?? 'Session $id',
  snippet: snippet,
  cwd: '/work/$id',
  lastActiveAt: lastActiveAt ?? DateTime.utc(2026, 11, 12, 12),
);

void main() {
  const device = NetworkDeviceCredentials(
    deviceId: 'device-1',
    deviceToken: 'device-secret',
    personalNetworkId: 'personal-1',
  );

  test('standalone connect publishes ONLY its own catalog row; refresh '
      'never writes peer rows or retractions', () async {
    final server = FakeDeviceServer()
      ..seedDevice(device.deviceId, networks: const ['personal-1']);
    final store = _FakeCatalogStore([
      for (var i = 0; i < 45; i++)
        _row(
          'session-$i',
          lastActiveAt: DateTime.utc(2026, 1, 1).add(Duration(minutes: i)),
        ),
    ]);
    final requests = <http.Request>[];
    final controller = NetworkPresenceController(
      device: device,
      baseUrl: 'https://relay.test',
      ticketProvider: () async => 'ticket',
      transport: server.transport,
      rosterClient: DeviceEnrollmentClient(
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(jsonEncode({'patched': 'device-1'}), 200);
        }),
      ),
      rosterDebounce: const Duration(milliseconds: 5),
      rosterMinInterval: Duration.zero,
      catalogStore: store,
      catalogPollInterval: Duration.zero,
    );
    addTearDown(controller.dispose);

    await controller.startSession(
      const CliNetworkSession(
        sessionId: 'session-44',
        mailboxPrefix: 'mailbox-1',
      ),
    );
    await _waitUntil(
      () => requests
          .expand((request) => _sessions(request))
          .any((row) => row['id'] == 'session-44'),
    );
    // Allow any incorrectly queued legacy full-catalog write to flush too.
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final published = {
      for (final row in requests.expand((request) => _sessions(request)))
        row['id']: row,
    };
    expect(published.keys, {'session-44'});
    expect(published['session-44']?['state'], 'live');
    expect(published['session-44']?['title'], 'Session session-44');
    expect(published['session-44']?['path'], '/work/session-44');
    expect(published['session-44']?['cwd'], 'session-44');
    expect(published['session-44']?['lastActivity'], isA<String>());

    await _waitUntil(
      () => server.received.any(
        (frame) =>
            frame.kind == NetworkEnvelopeKind.presence &&
            (frame.payload['sessions'] as List).any(
              (row) => row['id'] == 'session-44',
            ),
      ),
    );
    final presence = server.received.lastWhere(
      (frame) =>
          frame.kind == NetworkEnvelopeKind.presence &&
          (frame.payload['sessions'] as List).any(
            (row) => row['id'] == 'session-44',
          ),
    );
    final socketRows = (presence.payload['sessions'] as List).cast<Map>();
    expect(socketRows.map((row) => row['id']).toSet(), {'session-44'});
    expect(socketRows.single['state'], 'live');
    expect(socketRows.single['title'], 'Session session-44');

    final beforeDelta = requests.length;
    store.rows = [
      for (final row in store.rows)
        if (row.id != 'session-1')
          row.id == 'session-44'
              ? _row('session-44', title: 'Renamed own session')
              : row.id == 'session-2'
              ? _row('session-2', title: 'Daemon-owned peer rename')
              : row,
    ];
    controller.notifySessionCatalogChanged();
    controller.notifySessionCatalogChanged();
    await _waitUntil(() => requests.length > beforeDelta);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(requests.length, beforeDelta + 1);
    final delta = _sessions(requests.last);
    expect(delta, hasLength(1));
    expect(delta.single['id'], 'session-44');
    expect(delta.single['title'], 'Renamed own session');
    expect(store.loads, greaterThanOrEqualTo(2));
  });

  test(
    'unlisted named live session still publishes its friendly title/cwd',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(device.deviceId, networks: const ['personal-1']);
      // The persisted catalog has NO row for the live session (fresh start,
      // stale rediscovery) — the old code projected a bare UUID-only row.
      final store = _FakeCatalogStore([_row('session-old')]);
      final requests = <http.Request>[];
      final controller = NetworkPresenceController(
        device: device,
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket',
        transport: server.transport,
        rosterClient: DeviceEnrollmentClient(
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode({'patched': 'device-1'}), 200);
          }),
        ),
        rosterDebounce: const Duration(milliseconds: 5),
        rosterMinInterval: Duration.zero,
        catalogStore: store,
        catalogPollInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'session-live',
          mailboxPrefix: 'mailbox-1',
          displayName: 'mymac work',
          cwd: '/work/live',
        ),
      );

      await _waitUntil(
        () => requests
            .expand((request) => _sessions(request))
            .any((row) => row['id'] == 'session-live'),
      );
      final published = {
        for (final row in requests.expand((request) => _sessions(request)))
          row['id']: row,
      };
      expect(published['session-live']?['title'], 'mymac work');
      expect(published['session-live']?['path'], '/work/live');
      // The daemon owns every other catalog row; a standalone CLI must not
      // republish or clobber their metadata.
      expect(published.keys, {'session-live'});
      expect(published['session-old'], isNull);
    },
  );

  test(
    'standalone connect never retracts daemon-owned subagent rows',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(device.deviceId, networks: const ['personal-1']);
      final store = _FakeCatalogStore([
        _row('parent', title: 'Parent session'),
        _row('child', title: 'Active child', isSubagent: true),
        _row('orphan', title: 'Legacy orphan', isSubagent: true),
      ]);
      final requests = <http.Request>[];
      final controller = NetworkPresenceController(
        device: device,
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket',
        transport: server.transport,
        rosterClient: DeviceEnrollmentClient(
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(jsonEncode({'patched': 'device-1'}), 200);
          }),
        ),
        rosterDebounce: Duration.zero,
        rosterMinInterval: Duration.zero,
        catalogStore: store,
        catalogPollInterval: Duration.zero,
      );
      addTearDown(controller.dispose);

      await controller.startSession(
        const CliNetworkSession(
          sessionId: 'parent',
          mailboxPrefix: 'mailbox-1',
        ),
      );
      await _waitUntil(
        () => requests.expand(_sessions).any((row) => row['id'] == 'parent'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final rows = {
        for (final row in requests.expand(_sessions)) row['id'] as String: row,
      };
      expect(rows.keys, {'parent'});
      expect(rows['parent']?['state'], 'live');
      expect(rows['parent']?['networks'], ['personal-1']);
      expect(rows['child'], isNull);
      expect(rows['orphan'], isNull);
    },
  );
  group('periodic catalog poll (gh-2410)', () {
    test(
      'a tick landing during a running refresh starts no second load; '
      'the piled-up ticks re-run once; the schedule is one 30 s timer',
      () async {
        final server = FakeDeviceServer()
          ..seedDevice(device.deviceId, networks: const ['personal-1']);
        final store = GatedCatalogStore();
        final timers = FakeTimers();
        final controller = NetworkPresenceController(
          device: device,
          baseUrl: 'https://relay.test',
          ticketProvider: () async => 'ticket',
          transport: server.transport,
          catalogStore: store,
          catalogPollTimerFactory: timers.call,
        );
        addTearDown(controller.dispose);

        await controller.startSession(
          const CliNetworkSession(sessionId: 'session-live'),
        );
        await _waitUntil(
          () => controller.phase == ConnectorLinkState.connected,
        );
        expect(timers.created, hasLength(1));
        expect(timers.live.interval, const Duration(seconds: 30));
        expect(store.loads, 1, reason: 'the initial full refresh');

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
        await pumpEventQueue();
        expect(store.loads, 3, reason: 'the coalesced ticks re-run once');

        timers.fire();
        await pumpEventQueue();
        expect(store.loads, 4, reason: 'the cadence resumes');
      },
    );

    test('ticks while the link is down never load the store; reconnect '
        'refreshes exactly once', () async {
      final server = FakeDeviceServer()
        ..seedDevice(device.deviceId, networks: const ['personal-1']);
      final store = GatedCatalogStore();
      final timers = FakeTimers();
      final controller = NetworkPresenceController(
        device: device,
        baseUrl: 'https://relay.test',
        ticketProvider: () async => 'ticket',
        transport: server.transport,
        catalogStore: store,
        catalogPollTimerFactory: timers.call,
      );
      addTearDown(controller.dispose);

      await controller.startSession(
        const CliNetworkSession(sessionId: 'session-live'),
      );
      expect(store.loads, 1, reason: 'the initial full refresh');
      // Still disconnected: ticks are no-ops.
      timers.fire(2);
      await pumpEventQueue();
      expect(store.loads, 1);

      await _waitUntil(() => controller.phase == ConnectorLinkState.connected);
      await pumpEventQueue();
      expect(store.loads, 1, reason: 'a clean first connect needs no refresh');
      timers.fire();
      await pumpEventQueue();
      expect(store.loads, 2);

      server.dropAll();
      await _waitUntil(() => controller.phase != ConnectorLinkState.connected);
      timers.fire(2);
      await pumpEventQueue();
      expect(store.loads, 2, reason: 'disconnected ticks are no-ops');

      await _waitUntil(
        () => controller.phase == ConnectorLinkState.connected,
        attempts: 600,
      );
      await pumpEventQueue();
      expect(store.loads, 3, reason: 'one refresh on reconnect');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(store.loads, 3);
    });
  });
}

List<Map<String, Object?>> _sessions(http.Request request) =>
    ((jsonDecode(request.body) as Map<String, Object?>)['sessions'] as List)
        .map((row) => (row as Map).cast<String, Object?>())
        .toList();

Future<void> _waitUntil(bool Function() condition, {int attempts = 200}) async {
  for (var i = 0; i < attempts; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('catalog condition not met within 2s');
}
