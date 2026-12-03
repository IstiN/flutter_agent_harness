// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// `fa connector status` / `fa network status` read the shared daemon's
// live /healthz through readConnectorDaemonHealth. A daemon whose device
// id another machine holds stays up and keeps answering (paced on the
// conflict ladder) — the readout must say RUNNING with the diagnosis, never
// "stopped". A loopback stub answers the payload; no real network.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/network/connector/connector_daemon_protocol.dart';
import 'package:test/test.dart';

const _sentence =
    'device identity conflict: another machine holds device dev-1 '
    '(4 consecutive 4001 since 2026-12-03T10:00:00.000Z) — on the machine '
    'that must NOT keep this identity run: fa network logout && fa network '
    'login';

void main() {
  late HttpServer stub;
  late Directory tmp;
  late File stateFile;

  setUp(() async {
    stub = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    tmp = await Directory.systemTemp.createTemp('fa_daemon_health_');
    stateFile = File('${tmp.path}/connector.json');
  });

  tearDown(() async {
    await stub.close(force: true);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// Makes the stub answer `/healthz` with [payload] to the state's bearer.
  ConnectorDaemonState serve(Map<String, Object?> payload) {
    final state = ConnectorDaemonState(
      pid: pid,
      port: stub.port,
      token: 'tok-123',
      deviceId: 'dev-1',
      baseUrl: 'https://network.fa1.dev',
    );
    stub.listen((request) async {
      if (request.headers.value('authorization') != 'Bearer ${state.token}' ||
          request.uri.path != '/healthz') {
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..write('unauthorized');
        await request.response.close();
        return;
      }
      request.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(payload));
      await request.response.close();
    });
    return state;
  }

  test('a daemon in conflict is reported RUNNING with link=conflict and the '
      'sentence (never stopped)', () async {
    final state = serve({
      'ok': true,
      'pid': pid,
      'port': stub.port,
      'deviceId': 'dev-1',
      'phase': 'disconnected',
      'sessions': 0,
      'link': 'conflict',
      'conflict': _sentence,
    });
    await writeConnectorDaemonState(stateFile, state);

    final health = await readConnectorDaemonHealth(stateFile);
    expect(health, isNotNull);
    expect(health!.inConflict, isTrue);
    expect(health.pid, pid);
    expect(health.port, stub.port);
    expect(health.linkLabel, 'conflict');
    expect(health.conflict, _sentence);
    expect(await probeConnectorDaemon(state), isTrue);
    expect(connectorDaemonStatusLines(state, health), [
      'fa connector: running (pid=$pid port=${stub.port} device=dev-1)',
      'link: conflict',
      _sentence,
    ]);
    expect(networkStatusConnectorLines(health), [
      'connector: running (pid=$pid port=${stub.port}) link=conflict',
      _sentence,
    ]);
  });

  test(
    'a connected daemon reads link=up; another device\'s daemon is null',
    () async {
      final state = serve({
        'ok': true,
        'pid': pid,
        'deviceId': 'dev-1',
        'phase': 'connected',
        'sessions': 2,
        'link': 'up',
      });
      await writeConnectorDaemonState(stateFile, state);
      final health = (await readConnectorDaemonHealth(stateFile))!;
      expect(health.link, ConnectorDaemonLink.up);
      expect(health.sessions, 2);
      expect(
        health.port,
        stub.port,
        reason: 'an older payload: the state port',
      );
      expect(connectorDaemonStatusLines(state, health).last, 'link: up');
      expect(
        await readConnectorDaemonHealth(stateFile, expectedDeviceId: 'other'),
        isNull,
      );
    },
  );

  test('no state file, a dead pid or a silent port → null (stopped)', () async {
    expect(await readConnectorDaemonHealth(stateFile), isNull);
    final live = serve({
      'ok': true,
      'pid': pid,
      'deviceId': 'dev-1',
      'phase': 'down',
    });
    final dead = ConnectorDaemonState(
      pid: 0x7FFFFFFF,
      port: live.port,
      token: live.token,
      deviceId: 'dev-1',
      baseUrl: live.baseUrl,
    );
    expect(await probeConnectorDaemonHealth(dead), isNull);
    final silent = ConnectorDaemonState(
      pid: pid,
      port: 1,
      token: live.token,
      deviceId: 'dev-1',
      baseUrl: live.baseUrl,
    );
    expect(
      await probeConnectorDaemonHealth(
        silent,
        timeout: const Duration(milliseconds: 300),
      ),
      isNull,
    );
    expect(networkStatusConnectorLines(null), ['connector: stopped']);
  });
}
