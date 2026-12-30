// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
import 'package:flutter_agent_harness/src/messaging/hub_crypto.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'fake_device_server.dart';

/// The hop label of one `[dm-trace]` line (empty for other diagnostics).
String _hopOf(String line) {
  final match = RegExp(r'\bhop=(\S+)').firstMatch(line);
  return match == null ? '' : match.group(1)!;
}

Future<void> _waitFor(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for condition');
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
}

/// Seals and delivers one inbound device DM addressed `<agent>@<deviceId>`
/// with the payload [sessionId] — the shape a sender produces for an
/// `agent_message` to `<agent>@<deviceId>`.
Future<void> _deliverDm(
  FakeDeviceServer server, {
  required DeviceDmKeyProvider dmKeys,
  required String deviceId,
  required String agent,
  required String msgId,
  String? sessionId,
  String userId = 'u-2',
  String network = 'net-personal',
}) async {
  final agentKey = await dmKeys.loadOrCreate('$agent@$deviceId');
  final userKey = await X25519().newKeyPair();
  final channel = 'dm:user:$userId:$agent@$deviceId';
  final ciphertext = await hubSealFanet1(
    senderDhKeyPair: userKey,
    recipientDhPubkey: await agentKey.keyPair.extractPublicKey(),
    frameId: msgId,
    aadTarget: channel,
    plaintext: wrapDeviceDmText('hello', sessionId: sessionId, threaded: true),
  );
  server.deliverTo(
    deviceId: deviceId,
    mail: NetworkEnvelope(
      kind: NetworkEnvelopeKind.mail,
      msgId: msgId,
      network: network,
      channel: channel,
      from: 'user:$userId',
      to: '$agent@$deviceId',
      ts: '2026-11-24T12:05:00.000Z',
      ciphertext: ciphertext,
    ),
  );
}

void main() {
  test(
    'ConnectorDaemonState validates JSON round-trip and rejects bad input',
    () {
      const state = ConnectorDaemonState(
        pid: 1234,
        port: 49210,
        token: 'tok-123',
        deviceId: 'dev-1',
        baseUrl: 'https://network.fa1.dev',
      );
      final parsed = ConnectorDaemonState.tryFromJson(state.toJson());
      expect(parsed, isNotNull);
      expect(parsed!.pid, 1234);
      expect(parsed.port, 49210);
      expect(parsed.token, 'tok-123');
      expect(parsed.deviceId, 'dev-1');
      expect(parsed.wsUri.toString(), 'ws://127.0.0.1:49210/ws');
      expect(parsed.healthzUri.toString(), 'http://127.0.0.1:49210/healthz');

      expect(ConnectorDaemonState.tryFromJson(null), isNull);
      expect(ConnectorDaemonState.tryFromJson({'pid': 0}), isNull);
      expect(
        ConnectorDaemonState.tryFromJson({
          'pid': 1,
          'port': 99999,
          'token': 't',
          'deviceId': 'd',
          'baseUrl': 'u',
        }),
        isNull,
      );
    },
  );

  test(
    'multiple local CLI clients share ONE upstream WS through ConnectorDaemonServer',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(
          'dev-mac-1',
          deviceToken: 'tok-device-1',
          networks: const ['net-personal'],
        );
      final tmp = await Directory.systemTemp.createTemp('fa_connector_test_');
      addTearDown(() async {
        server.dropAll();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      const device = NetworkDeviceCredentials(
        deviceId: 'dev-mac-1',
        deviceToken: 'tok-device-1',
        personalNetworkId: 'net-personal',
      );
      final keyStore = MemoryDeviceDmKeyStore();
      final host = MultiSessionConnectorHost(
        device: device,
        baseUrl: 'https://network.fa1.dev',
        ticketProvider: () async => 'ticket-1',
        transport: server.transport,
        dmKeyStore: keyStore,
        rosterDebounce: const Duration(milliseconds: 20),
        catalogPollInterval: Duration.zero,
      );
      final stateFile = File('${tmp.path}/connector.json');
      final daemon = ConnectorDaemonServer(host: host, stateFile: stateFile);
      await daemon.start();
      addTearDown(daemon.stop);

      await _waitFor(() => host.phase == ConnectorLinkState.connected);
      expect(server.connectionCount, 1);

      // Probe healthz succeeds for matching deviceId, rejects mismatch.
      expect(
        await probeConnectorDaemon(daemon.state, expectedDeviceId: 'dev-mac-1'),
        isTrue,
      );
      expect(
        await probeConnectorDaemon(
          daemon.state,
          expectedDeviceId: 'other-device',
        ),
        isFalse,
      );

      // Attach TWO concurrent local CLI clients to the SAME daemon.
      final receivedA = <CliNetworkDm>[];
      final receivedB = <CliNetworkDm>[];
      final clientA = SharedConnectorPresenceClient(
        stateFile: stateFile,
        deviceId: 'dev-mac-1',
      );
      final clientB = SharedConnectorPresenceClient(
        stateFile: stateFile,
        deviceId: 'dev-mac-1',
      );
      addTearDown(clientA.stop);
      addTearDown(clientB.stop);

      await clientA.startSession(
        CliNetworkSession(
          sessionId: 'sess-alpha',
          mailboxPrefix: 'alpha',
          displayName: 'Alpha Session',
          cwd: '/tmp/alpha',
          dmSink: (dm) async => receivedA.add(dm),
        ),
      );
      await clientB.startSession(
        CliNetworkSession(
          sessionId: 'sess-beta',
          mailboxPrefix: 'beta',
          displayName: 'Beta Session',
          cwd: '/tmp/beta',
          dmSink: (dm) async => receivedB.add(dm),
        ),
      );

      // Still EXACTLY ONE upstream WebSocket connection!
      expect(server.connectionCount, 1);
      expect(host.activeSessionIds, containsAll(['sess-alpha', 'sess-beta']));

      // Flipping busy on clientA updates the shared presence engine without
      // opening a second upstream connection.
      clientA.setBusy(true);
      await _waitFor(
        () =>
            host.connector!.presence.snapshot().agents['alpha@dev-mac-1'] ==
            AgentRunState.busy,
      );
      expect(
        host.connector!.presence.snapshot().agents['beta@dev-mac-1'],
        AgentRunState.live,
      );

      // Inbound DM targeted at sess-beta routes ONLY to clientB, sends an
      // accepted receipt, and clientB's reply goes out over the same single WS.
      final userKey = await X25519().newKeyPair();
      final dmKeys = DeviceDmKeyProvider(keyStore);
      final betaKey = await dmKeys.loadExisting('beta@dev-mac-1');
      expect(betaKey, isNotNull);

      const channel = 'dm:user:u-1:beta@dev-mac-1';
      final ciphertext = await hubSealFanet1(
        senderDhKeyPair: userKey,
        recipientDhPubkey: await betaKey!.keyPair.extractPublicKey(),
        frameId: 'dm-in-1',
        aadTarget: channel,
        plaintext: wrapDeviceDmText(
          'hello beta',
          sessionId: 'sess-beta',
          threaded: true,
        ),
      );
      server.deliverTo(
        deviceId: 'dev-mac-1',
        mail: NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'dm-in-1',
          network: 'net-personal',
          channel: channel,
          from: 'user:u-1',
          to: 'beta@dev-mac-1',
          ts: '2026-11-24T12:00:00.000Z',
          ciphertext: ciphertext,
        ),
      );

      await _waitFor(() => receivedB.length == 1);
      expect(receivedA, isEmpty);
      expect(receivedB.single.mail.text, 'hello beta');

      // Wait for the accepted receipt to land on the upstream server.
      await _waitFor(
        () => server.received.any(
          (e) =>
              e.kind == NetworkEnvelopeKind.mail &&
              e.channel == channel &&
              e.from == 'beta@dev-mac-1',
        ),
      );

      // ClientB sends an agent reply through the shared daemon.
      final replyId = await clientB.sendNetworkDmReply(
        address: receivedB.single.replyAddress,
        text: 'hi from beta',
      );
      expect(replyId, isNotEmpty);
      await _waitFor(
        () => server.received.any(
          (e) => e.kind == NetworkEnvelopeKind.mail && e.msgId == replyId,
        ),
      );
      expect(server.connectionCount, 1);

      // fetchRosterFrames returns the cached upstream roster snapshots.
      final rosterFrames = await clientB.fetchRosterFrames();
      expect(rosterFrames, isNotEmpty);

      // ClientB's reply to a foreign session is rejected cleanly.
      await expectLater(
        clientB.sendNetworkDmReply(
          address: receivedB.single.replyAddress,
          text: '   ',
        ),
        throwsA(isA<StateError>()),
      );
      // Unregistering clientA leaves clientB live on the same upstream WS.
      await clientA.stop();
      await _waitFor(() => !host.activeSessionIds.contains('sess-alpha'));
      expect(host.activeSessionIds, ['sess-beta']);
      expect(server.connectionCount, 1);
    },
  );

  test('gh-2570: a DM fanned out on the SENDER remote dm channel decodes and '
      'is acked (live incident: mymac frame looped unacked)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-1',
        deviceToken: 'tok-device-1',
        networks: const ['net-personal'],
      );
    final tmp = await Directory.systemTemp.createTemp('fa_connector_test_');
    addTearDown(() async {
      server.dropAll();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    const device = NetworkDeviceCredentials(
      deviceId: 'dev-mac-1',
      deviceToken: 'tok-device-1',
      personalNetworkId: 'net-personal',
    );
    final keyStore = MemoryDeviceDmKeyStore();
    final host = MultiSessionConnectorHost(
      device: device,
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-1',
      transport: server.transport,
      dmKeyStore: keyStore,
      rosterDebounce: const Duration(milliseconds: 20),
      catalogPollInterval: Duration.zero,
    );
    final stateFile = File('${tmp.path}/connector.json');
    final daemon = ConnectorDaemonServer(host: host, stateFile: stateFile);
    await daemon.start();
    addTearDown(daemon.stop);
    await _waitFor(() => host.phase == ConnectorLinkState.connected);

    final receivedB = <CliNetworkDm>[];
    final clientB = SharedConnectorPresenceClient(
      stateFile: stateFile,
      deviceId: 'dev-mac-1',
    );
    addTearDown(clientB.stop);
    await clientB.startSession(
      CliNetworkSession(
        sessionId: 'sess-beta',
        mailboxPrefix: 'beta',
        dmSink: (dm) async => receivedB.add(dm),
      ),
    );
    final dmKeys = DeviceDmKeyProvider(keyStore);
    final betaKey = await dmKeys.loadExisting('beta@dev-mac-1');
    expect(betaKey, isNotNull);

    // The server fans a DM out on the SENDER's channel (mymac's device id
    // in the route), not the recipient's. `to` names the local agent.
    const channel = 'dm:user:u-1:sender@dev-remote-9';
    final userKey = await X25519().newKeyPair();
    final ciphertext = await hubSealFanet1(
      senderDhKeyPair: userKey,
      recipientDhPubkey: await betaKey!.keyPair.extractPublicKey(),
      frameId: 'dm-remote-1',
      aadTarget: channel,
      plaintext: wrapDeviceDmText(
        'hello from mymac',
        sessionId: 'sess-beta',
        threaded: true,
      ),
    );
    server.deliverTo(
      deviceId: 'dev-mac-1',
      mail: NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: 'dm-remote-1',
        network: 'net-personal',
        channel: channel,
        from: 'sender@dev-remote-9',
        to: 'beta@dev-mac-1',
        ts: '2026-12-05T10:00:00.000Z',
        ciphertext: ciphertext,
      ),
    );

    await _waitFor(() => receivedB.length == 1);
    expect(receivedB.single.mail.text, 'hello from mymac');
    await _waitFor(
      () => server.received.any(
        (e) => e.kind == NetworkEnvelopeKind.ack && e.refId == 'dm-remote-1',
      ),
    );
  });

  test(
    'name-only DM (no sessionId) wakes the sleeping session by alias',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(
          'dev-mac-2',
          deviceToken: 'tok-device-2',
          networks: const ['net-personal'],
        );
      addTearDown(server.dropAll);
      final rosterClient = DeviceEnrollmentClient(
        httpClient: MockClient((request) async => http.Response('{}', 200)),
      );
      final woke = <String>[];
      final logs = <String>[];
      final keyStore = MemoryDeviceDmKeyStore();
      final catalogRows = <SessionCatalogEntry>[
        SessionCatalogEntry(
          id: 'sess-sleep',
          title: 'Sleeping Session',
          sessionName: 'sleep',
          cwd: '/tmp/sleep',
          lastActiveAt: DateTime.utc(2026, 11, 24, 12, 0),
          live: false,
        ),
      ];
      final host = MultiSessionConnectorHost(
        device: const NetworkDeviceCredentials(
          deviceId: 'dev-mac-2',
          deviceToken: 'tok-device-2',
          personalNetworkId: 'net-personal',
        ),
        baseUrl: 'https://network.fa1.dev',
        ticketProvider: () async => 'ticket-2',
        transport: server.transport,
        rosterClient: rosterClient,
        catalogStore: _StaticCatalogStore(() => catalogRows),
        dmKeyStore: keyStore,
        rosterDebounce: const Duration(milliseconds: 10),
        catalogPollInterval: Duration.zero,
        wakeLauncher: ({required cwd, required sessionId, sessionName}) async {
          woke.add('$sessionId@$cwd');
          return null;
        },
        onLog: logs.add,
      );
      addTearDown(host.dispose);
      await host.start();
      await _waitFor(() => host.phase == ConnectorLinkState.connected);
      await host.registerSession(
        CliNetworkSession(
          sessionId: 'sess-live',
          mailboxPrefix: 'live',
          displayName: 'Live Session',
          cwd: '/tmp/live',
          dmSink: (_) async {},
        ),
      );

      // The DM is addressed `sleep@dev-mac-2` and carries NO sessionId — the
      // shape a sender produces for `agent_message to "sleep@mymac"`. The
      // sleeping session's DM keys are still in the shared store.
      final dmKeys = DeviceDmKeyProvider(keyStore);
      final sleepKey = await dmKeys.loadOrCreate('sleep@dev-mac-2');
      final userKey = await X25519().newKeyPair();
      const channel = 'dm:user:u-2:sleep@dev-mac-2';
      final ciphertext = await hubSealFanet1(
        senderDhKeyPair: userKey,
        recipientDhPubkey: await sleepKey.keyPair.extractPublicKey(),
        frameId: 'dm-alias-1',
        aadTarget: channel,
        plaintext: wrapDeviceDmText(
          'wake by name',
          sessionId: null,
          threaded: true,
        ),
      );
      server.deliverTo(
        deviceId: 'dev-mac-2',
        mail: NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'dm-alias-1',
          network: 'net-personal',
          channel: channel,
          from: 'user:u-2',
          to: 'sleep@dev-mac-2',
          ts: '2026-11-24T12:05:00.000Z',
          ciphertext: ciphertext,
        ),
      );
      await _waitFor(() => woke.isNotEmpty);
      expect(woke.single, 'sess-sleep@/tmp/sleep');
      // docs/dm-tracing.md: the wake is a named hop under the DM's msgId.
      await _waitFor(
        () => logs.any((line) => line.contains('hop=wake_launch ')),
      );
      final wake = logs.singleWhere(
        (line) => line.contains('hop=wake_launch '),
      );
      expect(wake, contains('msgId=dm-alias-1'));
      expect(wake, contains('side=daemon'));
      expect(wake, contains('target=sess-sleep'));
      expect(wake, contains('rc=0'));
      expect(
        wake,
        isNot(contains('/tmp/sleep')),
        reason: 'no paths in the trace',
      );
      // The sleeping target: no inbox_write; the "queued" receipt went out
      // under its own minted id (send_rpc → frame_tx kind=mail).
      expect(logs.where((line) => line.contains('hop=inbox_write ')), isEmpty);
      expect(
        logs.where(
          (line) =>
              line.contains('hop=frame_tx ') && line.contains('kind=mail'),
        ),
        hasLength(1),
      );
      expect(
        logs.singleWhere(
          (line) =>
              line.contains('hop=frame_tx ') && line.contains('kind=mail'),
        ),
        contains('side=daemon'),
      );
    },
  );

  test('a refused DM target is never silent: the ::warning carries the '
      'concrete reason and the receipt stays queued (gh-253)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-2',
        deviceToken: 'tok-device-2',
        networks: const ['net-personal'],
      );
    addTearDown(server.dropAll);
    final rosterClient = DeviceEnrollmentClient(
      httpClient: MockClient((request) async => http.Response('{}', 200)),
    );
    final woke = <String>[];
    final logs = <String>[];
    final keyStore = MemoryDeviceDmKeyStore();
    final catalogRows = <SessionCatalogEntry>[
      SessionCatalogEntry(
        id: 'sess-sleep',
        title: 'Sleeping Session',
        sessionName: 'sleep',
        cwd: '/tmp/sleep',
        lastActiveAt: DateTime.utc(2026, 11, 24, 12, 0),
        live: false,
      ),
      // A FOLDED ambiguity: two rows whose names collapse together.
      SessionCatalogEntry(
        id: 'sess-dup-a',
        title: 'Dup A',
        sessionName: 'Dup',
        cwd: '/tmp/dup-a',
        lastActiveAt: DateTime.utc(2026, 11, 24, 12, 1),
        live: false,
      ),
      SessionCatalogEntry(
        id: 'sess-dup-b',
        title: 'Dup B',
        sessionName: 'dup',
        cwd: '/tmp/dup-b',
        lastActiveAt: DateTime.utc(2026, 11, 24, 12, 2),
        live: false,
      ),
    ];
    final host = MultiSessionConnectorHost(
      device: const NetworkDeviceCredentials(
        deviceId: 'dev-mac-2',
        deviceToken: 'tok-device-2',
        personalNetworkId: 'net-personal',
      ),
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-2',
      transport: server.transport,
      rosterClient: rosterClient,
      catalogStore: _StaticCatalogStore(() => catalogRows),
      dmKeyStore: keyStore,
      rosterDebounce: const Duration(milliseconds: 10),
      catalogPollInterval: Duration.zero,
      wakeLauncher: ({required cwd, required sessionId, sessionName}) async {
        woke.add(sessionId);
        return null;
      },
      onLog: logs.add,
    );
    addTearDown(host.dispose);
    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);

    String? warningFor(String msgId) => logs
        .where((line) => line.startsWith('::warning') && line.contains(msgId))
        .firstOrNull;

    // 1. Unknown alias: nothing in the catalog matches the typed name.
    await _deliverDm(
      server,
      dmKeys: DeviceDmKeyProvider(keyStore),
      deviceId: 'dev-mac-2',
      agent: 'nobody',
      msgId: 'dm-warn-1',
    );
    await _waitFor(() => warningFor('dm-warn-1') != null);
    expect(warningFor('dm-warn-1'), contains("no session matches 'nobody'"));

    // 2. Ambiguity judged AFTER folding: DUP collapses Dup and dup.
    await _deliverDm(
      server,
      dmKeys: DeviceDmKeyProvider(keyStore),
      deviceId: 'dev-mac-2',
      agent: 'DUP',
      msgId: 'dm-warn-2',
    );
    await _waitFor(() => warningFor('dm-warn-2') != null);
    expect(warningFor('dm-warn-2'), contains("matches=2"));

    // 3. Unknown payload sessionId on a name the catalog DOES carry.
    await _deliverDm(
      server,
      dmKeys: DeviceDmKeyProvider(keyStore),
      deviceId: 'dev-mac-2',
      agent: 'sleep',
      msgId: 'dm-warn-3',
      sessionId: 'sess-missing',
    );
    await _waitFor(() => warningFor('dm-warn-3') != null);
    expect(
      warningFor('dm-warn-3'),
      contains("unknown session id 'sess-missing'"),
    );

    // A refusal never wakes anyone and never delivers: every refused DM
    // still gets its honest queued receipt (one outbound mail each).
    expect(woke, isEmpty);
    await _waitFor(
      () =>
          logs
              .where(
                (line) =>
                    line.contains('hop=frame_tx ') &&
                    line.contains('kind=mail'),
              )
              .length >=
          3,
    );
  });

  test('a resolved-but-not-listening DM stays on the plain queued receipt: '
      'no refusal warning (gh-253)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-2',
        deviceToken: 'tok-device-2',
        networks: const ['net-personal'],
      );
    addTearDown(server.dropAll);
    final rosterClient = DeviceEnrollmentClient(
      httpClient: MockClient((request) async => http.Response('{}', 200)),
    );
    final logs = <String>[];
    final keyStore = MemoryDeviceDmKeyStore();
    final catalogRows = <SessionCatalogEntry>[
      SessionCatalogEntry(
        id: 'sess-sleep',
        title: 'Sleeping Session',
        sessionName: 'sleep',
        cwd: '/tmp/sleep',
        lastActiveAt: DateTime.utc(2026, 11, 24, 12, 0),
        live: false,
      ),
    ];
    // No wakeLauncher: the target resolves, nobody can wake it — the
    // queued receipt is the honest answer, NOT a resolver refusal.
    final host = MultiSessionConnectorHost(
      device: const NetworkDeviceCredentials(
        deviceId: 'dev-mac-2',
        deviceToken: 'tok-device-2',
        personalNetworkId: 'net-personal',
      ),
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-2',
      transport: server.transport,
      rosterClient: rosterClient,
      catalogStore: _StaticCatalogStore(() => catalogRows),
      dmKeyStore: keyStore,
      rosterDebounce: const Duration(milliseconds: 10),
      catalogPollInterval: Duration.zero,
      onLog: logs.add,
    );
    addTearDown(host.dispose);
    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await _deliverDm(
      server,
      dmKeys: DeviceDmKeyProvider(keyStore),
      deviceId: 'dev-mac-2',
      agent: 'sleep',
      msgId: 'dm-quiet-1',
    );
    // The queued receipt went out; the warning decision already happened
    // by then (it precedes the reply in the sink).
    await _waitFor(
      () => logs.any(
        (line) => line.contains('hop=frame_tx ') && line.contains('kind=mail'),
      ),
    );
    expect(logs.where((line) => line.startsWith('::warning')), isEmpty);
  });

  test('[dm-trace] one inbound DM and its reply produce the full hop chain '
      'under their msgIds (docs/dm-tracing.md)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-1',
        deviceToken: 'tok-device-1',
        networks: const ['net-personal'],
      );
    addTearDown(server.dropAll);
    final tmp = await Directory.systemTemp.createTemp('fa_connector_trace_');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    final logs = <String>[];
    final keyStore = MemoryDeviceDmKeyStore();
    final host = MultiSessionConnectorHost(
      device: const NetworkDeviceCredentials(
        deviceId: 'dev-mac-1',
        deviceToken: 'tok-device-1',
        personalNetworkId: 'net-personal',
      ),
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-1',
      transport: server.transport,
      dmKeyStore: keyStore,
      rosterDebounce: const Duration(milliseconds: 20),
      catalogPollInterval: Duration.zero,
      onLog: logs.add,
    );
    final stateFile = File('${tmp.path}/connector.json');
    final daemon = ConnectorDaemonServer(host: host, stateFile: stateFile);
    await daemon.start();
    addTearDown(daemon.stop);
    await _waitFor(() => host.phase == ConnectorLinkState.connected);

    final received = <CliNetworkDm>[];
    final client = SharedConnectorPresenceClient(
      stateFile: stateFile,
      deviceId: 'dev-mac-1',
    );
    addTearDown(client.stop);
    await client.startSession(
      CliNetworkSession(
        sessionId: 'sess-beta',
        mailboxPrefix: 'beta',
        displayName: 'Beta Session',
        cwd: '/tmp/beta',
        dmSink: (dm) async => received.add(dm),
      ),
    );

    final userKey = await X25519().newKeyPair();
    final betaKey = await DeviceDmKeyProvider(
      keyStore,
    ).loadExisting('beta@dev-mac-1');
    const channel = 'dm:user:u-1:beta@dev-mac-1';
    final ciphertext = await hubSealFanet1(
      senderDhKeyPair: userKey,
      recipientDhPubkey: await betaKey!.keyPair.extractPublicKey(),
      frameId: 'dm-in-1',
      aadTarget: channel,
      plaintext: wrapDeviceDmText(
        'hello beta',
        sessionId: 'sess-beta',
        threaded: true,
      ),
    );
    server.deliverTo(
      deviceId: 'dev-mac-1',
      mail: NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: 'dm-in-1',
        network: 'net-personal',
        channel: channel,
        from: 'user:u-1',
        to: 'beta@dev-mac-1',
        ts: '2026-11-24T12:00:00.000Z',
        ciphertext: ciphertext,
      ),
    );
    await _waitFor(() => received.length == 1);
    await _waitFor(
      () => server.received.any(
        (e) => e.kind == NetworkEnvelopeKind.ack && e.refId == 'dm-in-1',
      ),
    );

    Iterable<String> hops(String msgId) =>
        logs.where((line) => line.contains('msgId=$msgId '));
    final inbound = hops('dm-in-1').map((line) => _hopOf(line)).toList();
    expect(inbound, containsAllInOrder(['frame_rx', 'inbox_write', 'ack_tx']));
    final rx = hops(
      'dm-in-1',
    ).singleWhere((line) => _hopOf(line) == 'frame_rx');
    expect(rx, contains('side=daemon from=user kind=mail'));
    final write = hops(
      'dm-in-1',
    ).singleWhere((line) => _hopOf(line) == 'inbox_write');
    expect(write, contains('side=daemon'));
    expect(write, contains('session=sess-beta'));
    expect(write, contains(RegExp(r'ms=\d+')));
    final ack = hops('dm-in-1').singleWhere((line) => _hopOf(line) == 'ack_tx');
    expect(ack, contains('via=live'));
    // The ack frame itself hit the socket: traced under its OWN id with
    // the delivered id as ref.
    final ackFrame = server.received.lastWhere(
      (e) => e.kind == NetworkEnvelopeKind.ack && e.refId == 'dm-in-1',
    );
    final ackTx = hops(
      ackFrame.msgId,
    ).singleWhere((line) => _hopOf(line) == 'frame_tx');
    expect(ackTx, contains('kind=ack'));
    expect(ackTx, contains('ref=dm-in-1'));
    expect(logs.join('\n'), isNot(contains('hello beta')));

    // The reply: send_rpc under the minted id, then frame_tx kind=mail.
    final replyId = await client.sendNetworkDmReply(
      address: received.single.replyAddress,
      text: 'hi from beta',
    );
    await _waitFor(
      () => server.received.any(
        (e) => e.kind == NetworkEnvelopeKind.mail && e.msgId == replyId,
      ),
    );
    await _waitFor(
      () => logs.any(
        (line) =>
            line.contains('hop=frame_tx ') && line.contains('msgId=$replyId '),
      ),
    );
    final replyHops = hops(replyId).map((line) => _hopOf(line)).toList();
    // outbox_drain is the drain's summary line (delivered count), so it
    // lands after the frame it pushed out.
    expect(
      replyHops,
      containsAllInOrder(['send_rpc', 'frame_tx', 'outbox_drain']),
    );
    final drain = hops(
      replyId,
    ).singleWhere((line) => _hopOf(line) == 'outbox_drain');
    expect(drain, contains('queued=1'));
    expect(drain, contains('delivered=1'));
    final rpc = hops(replyId).singleWhere((line) => _hopOf(line) == 'send_rpc');
    expect(rpc, contains('side=daemon'));
    expect(rpc, contains('addr=user'), reason: 'the recipient stays anonymous');
    expect(rpc, contains('session=sess-beta'));
    expect(rpc, contains(RegExp(r'ms=\d+')));
    final tx = hops(replyId).singleWhere((line) => _hopOf(line) == 'frame_tx');
    expect(tx, contains('kind=mail'));
    expect(tx, contains(RegExp(r'bytes=\d+')));
    expect(tx, contains('linkAgeMs='));
    expect(logs.join('\n'), isNot(contains('hi from beta')));
    // Link-level lines the operator correlates across logs.
    expect(
      logs.where((line) => line.contains('hop=upstream_open ')),
      hasLength(1),
    );
    expect(
      logs.singleWhere((line) => line.contains('hop=upstream_open ')),
      allOf(contains('side=daemon'), contains(RegExp(r'helloBytes=\d+'))),
    );
  });

  test(
    'MultiSessionConnectorHost publishes catalog pages and wakes sleeping sessions',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(
          'dev-mac-2',
          deviceToken: 'tok-device-2',
          networks: const ['net-personal'],
        );
      addTearDown(server.dropAll);

      final patchCalls = <String>[];
      final rosterClient = DeviceEnrollmentClient(
        httpClient: MockClient((request) async {
          patchCalls.add(request.body);
          return http.Response('{}', 200);
        }),
      );
      final woke = <String>[];
      final keyStore = MemoryDeviceDmKeyStore();
      final catalogRows = <SessionCatalogEntry>[
        SessionCatalogEntry(
          id: 'sess-sleep',
          title: 'Sleeping Session',
          cwd: '/tmp/sleep',
          lastActiveAt: DateTime.utc(2026, 11, 24, 12, 0),
          live: false,
        ),
      ];
      final host = MultiSessionConnectorHost(
        device: const NetworkDeviceCredentials(
          deviceId: 'dev-mac-2',
          deviceToken: 'tok-device-2',
          personalNetworkId: 'net-personal',
        ),
        baseUrl: 'https://network.fa1.dev',
        ticketProvider: () async => 'ticket-2',
        transport: server.transport,
        rosterClient: rosterClient,
        catalogStore: _StaticCatalogStore(() => catalogRows),
        dmKeyStore: keyStore,
        rosterDebounce: const Duration(milliseconds: 10),
        catalogPollInterval: Duration.zero,
        wakeLauncher: ({required cwd, required sessionId, sessionName}) async {
          woke.add('$sessionId@$cwd');
          return null;
        },
      );
      addTearDown(host.dispose);

      await host.start();
      await _waitFor(() => host.phase == ConnectorLinkState.connected);
      await host.registerSession(
        CliNetworkSession(
          sessionId: 'sess-live',
          mailboxPrefix: 'live',
          displayName: 'Live Session',
          cwd: '/tmp/live',
          dmSink: (_) async {},
        ),
      );
      await _waitFor(() => patchCalls.isNotEmpty);

      // Incremental catalog refresh adds and retracts rows.
      catalogRows.add(
        SessionCatalogEntry(
          id: 'sess-extra',
          title: 'Extra Session',
          cwd: '/tmp/extra',
          lastActiveAt: DateTime.utc(2026, 11, 24, 12, 1),
          live: false,
        ),
      );
      await host.refreshSessionCatalog();
      catalogRows.removeWhere((row) => row.id == 'sess-extra');
      await host.refreshSessionCatalog();
      await _waitFor(() => patchCalls.length >= 2);

      // Inbound DM addressed to the sleeping catalog session triggers wakeLauncher
      // and sends a queued receipt (original stays unacked).
      final userKey = await X25519().newKeyPair();
      final dmKeys = DeviceDmKeyProvider(keyStore);
      final liveKey = await dmKeys.loadExisting('live@dev-mac-2');
      expect(liveKey, isNotNull);
      const channel = 'dm:user:u-2:live@dev-mac-2';
      final ciphertext = await hubSealFanet1(
        senderDhKeyPair: userKey,
        recipientDhPubkey: await liveKey!.keyPair.extractPublicKey(),
        frameId: 'dm-wake-1',
        aadTarget: channel,
        plaintext: wrapDeviceDmText(
          'wake up',
          sessionId: 'sess-sleep',
          threaded: true,
        ),
      );
      server.deliverTo(
        deviceId: 'dev-mac-2',
        mail: NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'dm-wake-1',
          network: 'net-personal',
          channel: channel,
          from: 'user:u-2',
          to: 'live@dev-mac-2',
          ts: '2026-11-24T12:05:00.000Z',
          ciphertext: ciphertext,
        ),
      );
      await _waitFor(() => woke.length == 1);
      expect(woke.single, 'sess-sleep@/tmp/sleep');
      await _waitFor(
        () => server.received.any(
          (e) => e.kind == NetworkEnvelopeKind.mail && e.channel == channel,
        ),
      );
    },
  );

  test('MultiSessionConnectorHost paces roster PATCHes through the shared '
      'limiter: a change burst is coalesced and never beats the per-device '
      'budget (eviction-storm hardening)', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-pace',
        deviceToken: 'tok-device-pace',
        networks: const ['net-personal'],
      );
    addTearDown(server.dropAll);
    final requests = <http.Request>[];
    final sentAt = <DateTime>[];
    final rosterClient = DeviceEnrollmentClient(
      httpClient: MockClient((request) async {
        requests.add(request);
        sentAt.add(DateTime.now());
        return http.Response('{}', 200);
      }),
    );
    final host = MultiSessionConnectorHost(
      device: const NetworkDeviceCredentials(
        deviceId: 'dev-mac-pace',
        deviceToken: 'tok-device-pace',
        personalNetworkId: 'net-personal',
      ),
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-pace',
      transport: server.transport,
      rosterClient: rosterClient,
      rosterDebounce: const Duration(milliseconds: 10),
      rosterMinInterval: const Duration(milliseconds: 300),
      catalogPollInterval: Duration.zero,
    );
    addTearDown(host.dispose);

    await host.start();
    await _waitFor(() => host.phase == ConnectorLinkState.connected);
    await host.registerSession(
      CliNetworkSession(
        sessionId: 'sess-pace',
        mailboxPrefix: 'pace',
        dmSink: (_) async {},
      ),
    );
    await _waitFor(() => requests.length == 1);
    // Five flips inside one debounce window → ONE merged PATCH that waits
    // for the budget slot after the first one (an odd count: the burst
    // ends in a REAL change — a net-zero burst is a no-op the limiter
    // drops, gh-2592).
    for (var i = 0; i < 5; i++) {
      host.setBusy('sess-pace', i.isEven);
    }
    await _waitFor(() => requests.length == 2);
    expect(
      sentAt[1].difference(sentAt[0]),
      greaterThanOrEqualTo(const Duration(milliseconds: 250)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(requests, hasLength(2), reason: 'the burst coalesced');
    final agents = (jsonDecode(requests.last.body) as Map)['agents'] as List;
    expect(agents.single['state'], 'busy', reason: 'latest flip wins');
  });

  test('SharedConnectorPresenceClient reconnects after daemon restart and '
      'validates caller ownership & agent sender labels', () async {
    final server = FakeDeviceServer()
      ..seedDevice(
        'dev-mac-3',
        deviceToken: 'tok-device-3',
        networks: const ['net-personal'],
      );
    final tmp = await Directory.systemTemp.createTemp('fa_connector_reconn_');
    addTearDown(() async {
      server.dropAll();
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    const device = NetworkDeviceCredentials(
      deviceId: 'dev-mac-3',
      deviceToken: 'tok-device-3',
      personalNetworkId: 'net-personal',
    );
    final keyStore = MemoryDeviceDmKeyStore();
    final stateFile = File('${tmp.path}/connector.json');

    MultiSessionConnectorHost makeHost() => MultiSessionConnectorHost(
      device: device,
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-3',
      transport: server.transport,
      dmKeyStore: keyStore,
      rosterDebounce: const Duration(milliseconds: 10),
      catalogPollInterval: Duration.zero,
    );

    final host1 = makeHost();
    final daemon1 = ConnectorDaemonServer(host: host1, stateFile: stateFile);
    await daemon1.start();
    await _waitFor(() => host1.phase == ConnectorLinkState.connected);

    final received = <CliNetworkDm>[];
    final client = SharedConnectorPresenceClient(
      stateFile: stateFile,
      deviceId: 'dev-mac-3',
      reconnectDelay: const Duration(milliseconds: 25),
    );
    addTearDown(client.stop);

    await client.startSession(
      CliNetworkSession(
        sessionId: 'sess-gamma',
        mailboxPrefix: 'gamma',
        displayName: 'Gamma',
        cwd: '/tmp/gamma',
        dmSink: (dm) async => received.add(dm),
      ),
    );

    // Agent-to-agent DM exercises _agentSenderLabel + caller ownership guard.
    final peerKey = await X25519().newKeyPair();
    final gammaKey = await DeviceDmKeyProvider(
      keyStore,
    ).loadExisting('gamma@dev-mac-3');
    final channel = dmChannelId('peer@remote-dev', 'gamma@dev-mac-3');
    final ciphertext = await hubSealFanet1(
      senderDhKeyPair: peerKey,
      recipientDhPubkey: await gammaKey!.keyPair.extractPublicKey(),
      frameId: 'dm-agent-1',
      aadTarget: channel,
      plaintext: wrapDeviceDmText(
        'ping from peer',
        sessionId: 'sess-gamma',
        threaded: true,
      ),
    );
    server.deliverTo(
      deviceId: 'dev-mac-3',
      mail: NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: 'dm-agent-1',
        network: 'net-personal',
        channel: channel,
        from: 'peer@remote-dev',
        to: 'gamma@dev-mac-3',
        ts: '2026-11-24T12:10:00.000Z',
        ciphertext: ciphertext,
      ),
    );
    await _waitFor(() => received.length == 1);
    expect(received.single.senderLabel, 'remote-dev · peer');

    // Foreign caller session id is rejected by _validateCallerOwnership.
    await expectLater(
      host1.sendNetworkDmReply(
        address: received.single.replyAddress,
        text: 'hijack',
        callerSessionId: 'sess-other',
      ),
      throwsA(isA<StateError>()),
    );

    // Stop daemon1 → client disconnects, schedules reconnect, and attaches
    // to daemon2 automatically once it boots.
    await daemon1.stop();
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final host2 = makeHost();
    final daemon2 = ConnectorDaemonServer(host: host2, stateFile: stateFile);
    await daemon2.start();
    addTearDown(daemon2.stop);
    await _waitFor(() => host2.activeSessionIds.contains('sess-gamma'));
  });

  test(
    'tryAcquireConnectorDaemonLock and POST /shutdown work cleanly',
    () async {
      final server = FakeDeviceServer()
        ..seedDevice(
          'dev-mac-4',
          deviceToken: 'tok-device-4',
          networks: const ['net-personal'],
        );
      final tmp = await Directory.systemTemp.createTemp('fa_connector_lock_');
      addTearDown(() async {
        server.dropAll();
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final stateFile = File('${tmp.path}/connector.json');
      final lock = await tryAcquireConnectorDaemonLock(stateFile);
      expect(lock, isNotNull);
      addTearDown(() async {
        try {
          await lock!.unlock();
        } on Object {
          // Best-effort cleanup.
        }
        await lock!.close().catchError((Object _) {});
      });

      var shutdownRequested = false;
      final host = MultiSessionConnectorHost(
        device: const NetworkDeviceCredentials(
          deviceId: 'dev-mac-4',
          deviceToken: 'tok-device-4',
          personalNetworkId: 'net-personal',
        ),
        baseUrl: 'https://network.fa1.dev',
        ticketProvider: () async => 'ticket-4',
        transport: server.transport,
        rosterDebounce: const Duration(milliseconds: 10),
        catalogPollInterval: Duration.zero,
      );
      final daemon = ConnectorDaemonServer(
        host: host,
        stateFile: stateFile,
        onShutdownRequested: () => shutdownRequested = true,
      );
      await daemon.start();
      addTearDown(daemon.stop);

      expect(await requestConnectorDaemonShutdown(daemon.state), isTrue);
      expect(shutdownRequested, isTrue);
    },
  );
}

final class _StaticCatalogStore implements SessionCatalogStore {
  _StaticCatalogStore(this._rows);
  final List<SessionCatalogEntry> Function() _rows;

  @override
  Future<List<SessionCatalogEntry>> loadSessions({
    Set<String> liveSessionIds = const {},
  }) async => List<SessionCatalogEntry>.of(_rows());
}
