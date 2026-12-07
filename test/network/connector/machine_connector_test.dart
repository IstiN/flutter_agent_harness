// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter_agent_harness/src/network/connector/connector_mux.dart';
import 'package:flutter_agent_harness/src/network/connector/device_registry.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/exposure_acl.dart';
import 'package:flutter_agent_harness/src/network/connector/machine_connector.dart';
import 'package:flutter_agent_harness/src/network/connector/presence_engine.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:test/test.dart';

import 'fake_device_server.dart';

/// Contract-level suite for the machine connector composition root
/// (issue #2062): AC1 single upstream, AC2 isolation/dedup/order, AC5
/// offline queue, AC6 viewer-only writes — all local halves over the
/// in-memory FakeDeviceServer (§12, no real network).
void main() {
  late FakeDeviceServer server;
  late DeviceRegistry registry;
  late List<String> logs;
  var frameCounter = 0;

  MachineConnector buildConnector({
    SessionLeaseDelegate? leases,
    PresenceEngine? presence,
    MailDecoder? decodeMail,
  }) {
    final upstream = ConnectorUpstreamClient(
      url: Uri.parse('wss://fake/ws'),
      transport: server.transport,
      ticketProvider: () async => 'ticket-1',
      deviceId: 'macbook',
      deviceToken: 'tok-1',
      backoff: (attempt) => const Duration(milliseconds: 20),
      timers: const SystemTimers(),
      idFactory: () => 'client-${frameCounter++}',
    );
    return MachineConnector(
      registry: registry,
      upstream: upstream,
      leases: leases,
      decodeMail: decodeMail ?? plainCiphertextDecoder,
      idFactory: () => 'mail-${frameCounter++}',
      onLog: logs.add,
      presence: presence,
    );
  }

  setUp(() {
    frameCounter = 0;
    server = FakeDeviceServer();
    registry = DeviceRegistry()
      ..configureNetwork('personal-x', NetworkKind.personal)
      ..registerAgent('goal_builder', 'macbook')
      ..registerAgent('scout', 'macbook')
      ..registerSession(
        const SessionRegistration(
          id: 'sess-1',
          agentAddressOf: 'goal_builder@macbook',
        ),
      );
    logs = <String>[];
  });

  tearDown(() {
    registry.dispose();
  });

  test(
    'AC1: N local agents registered share ONE upstream transport dial',
    () async {
      final connector = buildConnector()
        ..registerLocalSink(
          network: 'personal-x',
          channel: 'chan-1',
          sink: (_) async {},
        )
        ..registerLocalSink(
          network: 'personal-x',
          channel: 'chan-2',
          sink: (_) async {},
        );
      await connector.start();
      await _waitUntil(() => server.activeConnections == 1);
      await _waitUntil(() => connector.isConnected);
      // Mail from BOTH agents flows through the single socket.
      await connector.sendMail(
        network: 'personal-x',
        channel: 'chan-1',
        from: 'goal_builder@macbook',
        ciphertext: 'c1',
      );
      await connector.sendMail(
        network: 'personal-x',
        channel: 'chan-2',
        from: 'scout@macbook',
        ciphertext: 'c2',
      );
      await _waitUntil(() => server.received.length >= 2);
      expect(
        server.connectionCount,
        1,
        reason: '§3: one device socket carries every exposed local agent',
      );
      expect(server.activeConnections, 1);
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'AC2: two networks isolated per member routing, msgId dedup, per-sender order across forced reconnect',
    () async {
      final deliveredNetA = <String>[];
      final deliveredNetB = <String>[];
      final connector = buildConnector();
      connector
        ..registerLocalSink(
          network: 'net-a',
          channel: 'chan-1',
          sink: (mail) async => deliveredNetA.add(mail.envelope.msgId),
        )
        ..registerLocalSink(
          network: 'net-b',
          channel: 'chan-1',
          sink: (mail) async => deliveredNetB.add(mail.envelope.msgId),
        );
      await connector.start();
      await _waitUntil(() => connector.isConnected);

      // Server pushes mail into the two networks (same channel id, same
      // recipient — only the network differs).
      NetworkEnvelope mail(String id, String network) => NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: id,
        network: network,
        channel: 'chan-1',
        from: 'user:u1',
        to: 'goal_builder@macbook',
        ts: '2026-11-12T10:00:00.000Z',
        ciphertext: 'c-$id',
      );
      server.deliverTo(deviceId: 'macbook', mail: mail('a-1', 'net-a'));
      server.deliverTo(deviceId: 'macbook', mail: mail('b-1', 'net-b'));
      server.deliverTo(deviceId: 'macbook', mail: mail('a-2', 'net-a'));
      await _waitUntil(
        () => deliveredNetA.length >= 2 && deliveredNetB.isNotEmpty,
      );
      expect(deliveredNetA, ['a-1', 'a-2'], reason: 'network isolation (AC2)');
      expect(deliveredNetB, ['b-1']);

      // Forced reconnect: the dedup window survives, so a redelivered id
      // collapses; per-sender order is preserved through the drop.
      server.deliverTo(deviceId: 'macbook', mail: mail('a-3', 'net-a'));
      await _waitUntil(() => deliveredNetA.length >= 3);
      server.dropAll();
      server.deliverTo(deviceId: 'macbook', mail: mail('a-3', 'net-a'));
      await _waitUntil(() => server.deliveries.length >= 4);
      // After the drop the client reconnects (fake server redelivers the
      // unacked a-3); the mux dedups it.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(deliveredNetA, [
        'a-1',
        'a-2',
        'a-3',
      ], reason: 'msgId dedup across reconnect (§3)');
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'AC5: upstream down → outbox, restore → drain in order, original msgIds, no duplicates',
    () async {
      server.seedDevice('macbook', networks: ['personal-x']);
      final connector = buildConnector();
      await connector.start();
      await _waitUntil(() => connector.isConnected);

      // Kill upstream. The client will retry with backoff; sends now fail.
      // The outage stays pinned (dial quota 1000) until we restore below.
      server.dropAll();
      server.failNextDials = 1000;
      await _waitUntil(() => !connector.isConnected);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final id1 = await connector.sendMail(
        network: 'personal-x',
        channel: 'chan-1',
        from: 'goal_builder@macbook',
        ciphertext: 'queued-1',
      );
      final id2 = await connector.sendMail(
        network: 'personal-x',
        channel: 'chan-1',
        from: 'goal_builder@macbook',
        ciphertext: 'queued-2',
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        await connector.pendingMailCount(),
        2,
        reason: 'frames minted while disconnected queue locally (AC5)',
      );

      // Restore: the client reconnects and the drain fires in order.
      server.failNextDials = 0;
      await _waitUntil(() => connector.isConnected);
      await _waitUntil(() => server.persistedMail.length >= 2);
      final ids = server.persistedMail.map((frame) => frame.msgId).toList();
      expect(
        ids,
        containsAllInOrder([id1, id2]),
        reason: 'drain-in-order, ids byte-for-byte (contract v1.1 §7)',
      );
      expect(
        ids.where((id) => id == id1),
        hasLength(1),
        reason: 'no duplicate sends',
      );
      expect(await connector.pendingMailCount(), 0);
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'AC6 local half: slash-commands and approval payloads are rejected and reported; clean text is acked after sink write',
    () async {
      final written = <InboundMail>[];
      final acked = <String>[];
      final connector = buildConnector(leases: () async => {'sess-1'});
      connector.registerLocalSink(
        network: 'personal-x',
        channel: dmChannelId('u1', 'goal_builder@macbook'),
        sink: (mail) async {
          written.add(mail);
          acked.add(mail.msgId);
        },
      );
      final rejected = <RejectedMail>[];
      final sub = connector.rejections.listen(rejected.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);

      Future<void> push(String msgId, String ciphertext) async {
        server.deliverTo(
          deviceId: 'macbook',
          mail: NetworkEnvelope(
            kind: NetworkEnvelopeKind.mail,
            msgId: msgId,
            network: 'personal-x',
            channel: dmChannelId('u1', 'goal_builder@macbook'),
            from: 'user:u1',
            to: 'goal_builder@macbook',
            ts: '2026-11-12T10:00:00.000Z',
            ciphertext: ciphertext,
          ),
        );
      }

      await push('rm-1', '/approval yes');
      await push('rm-2', '{"approval":{"id":"a-1"}}');
      await push('rm-3', 'please fix the flaky test');
      await _waitUntil(() => written.isNotEmpty && rejected.length >= 2);
      expect(written.single.text, 'please fix the flaky test');
      expect(rejected.map((mail) => mail.envelope.msgId), ['rm-1', 'rm-2']);
      expect(rejected.first.reason, contains('slash-commands'));
      expect(rejected.last.reason, contains('approval'));
      // Rejected mail IS acked (no redelivery loop), accepted mail is
      // acked only after the sink write completed.
      await _waitUntil(
        () =>
            server.received
                .whereType<NetworkEnvelope>()
                .where((frame) => frame.kind == NetworkEnvelopeKind.ack)
                .length >=
            2,
      );
      expect(acked, ['rm-3'], reason: 'sink saw only the clean text');
      await sub.cancel();
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'sink write failure is NOT acked — the server redelivers (§3)',
    () async {
      var attempts = 0;
      final connector = buildConnector();
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (_) async {
          attempts++;
          throw StateError('mailbox unavailable');
        },
      );
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(deviceId: 'macbook', mail: _mailFor('lose-1', 'chan-1'));
      await _waitUntil(() => attempts >= 1);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final acks = server.received
          .where((frame) => frame.kind == NetworkEnvelopeKind.ack)
          .toList();
      expect(acks, isEmpty, reason: 'failed sink write → no ack → redelivery');
      expect(
        server.received.any((frame) => frame.kind == NetworkEnvelopeKind.error),
        isFalse,
      );
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'presence frame carries the registry dmPub for every keyed agent '
    '(the no-roster-dmPub phone failure, 2026-12-07)',
    () async {
      final connector = buildConnector();
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      connector.registry.registerAgent(
        'goal_builder',
        'macbook',
        dmPub: 'PUBKEY-GB',
      );
      // A live lease is what puts the agent into the presence frame.
      connector.presence.setAgentState(
        'goal_builder@macbook',
        AgentRunState.live,
      );
      final envelope = connector.presence.snapshot().toEnvelope();
      final agents = (envelope.payload['agents']! as List)
          .cast<Map<String, Object?>>();
      final gb = agents.singleWhere(
        (a) => a['address'] == 'goal_builder@macbook',
      );
      expect(gb['dmPub'], 'PUBKEY-GB');
      await connector.stop();
      connector.dispose();
    },
  );


  test('gh-2570: redelivery after a transient sink failure is reprocessed '
      'and acked (dedup must not swallow the retry)', () async {
    var attempts = 0;
    final connector = buildConnector();
    connector.registerLocalSink(
      network: 'personal-x',
      channel: 'chan-1',
      sink: (_) async {
        attempts++;
        if (attempts == 1) throw StateError('mailbox unavailable');
      },
    );
    await connector.start();
    await _waitUntil(() => connector.isConnected);
    server.deliverTo(deviceId: 'macbook', mail: _mailFor('retry-1', 'chan-1'));
    await _waitUntil(() => attempts >= 1);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      server.received.where((f) => f.kind == NetworkEnvelopeKind.ack),
      isEmpty,
      reason: 'the first, failed attempt stays unacked',
    );
    // The server redelivers the same frame: the second attempt succeeds.
    server.deliverTo(deviceId: 'macbook', mail: _mailFor('retry-1', 'chan-1'));
    await _waitUntil(() => attempts >= 2);
    await _waitUntil(
      () => server.received.any((f) => f.kind == NetworkEnvelopeKind.ack),
    );
    await connector.stop();
    connector.dispose();
  });

  test(
    'unrouted mail is answered with an error frame referencing the mail',
    () async {
      final connector = buildConnector();
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('orphan-1', 'chan-nobody'),
      );
      await _waitUntil(
        () => server.received.any(
          (frame) => frame.kind == NetworkEnvelopeKind.error,
        ),
      );
      final error = server.received.firstWhere(
        (frame) => frame.kind == NetworkEnvelopeKind.error,
      );
      expect(error.refId, 'orphan-1');
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'presence publisher: registry + lease delegates ride the frames',
    () async {
      final connector = buildConnector(leases: () async => {'sess-1'});
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      await _waitUntil(
        () => server.received.any(
          (frame) => frame.kind == NetworkEnvelopeKind.presence,
        ),
      );
      final presenceFrame = server.received.lastWhere(
        (frame) => frame.kind == NetworkEnvelopeKind.presence,
      );
      final frame = PresenceFrame.fromEnvelope(presenceFrame);
      expect(frame, isNotNull);
      expect(frame!.machine, MachinePresence.online);
      expect(
        frame.sessions['sess-1'],
        ConnectorSessionPresence.live,
        reason: 'lease delegate says live',
      );
      final wire = presenceFrame.toJson();
      expect(wire.containsKey('payload'), isFalse);
      expect(wire['machine'], 'online');
      expect(wire['sessions'], [
        {'id': 'sess-1', 'state': 'live'},
      ]);

      // Exposure toggle propagates within one heartbeat (§6): hide the
      // session, the next published frame drops it.
      registry.setSessionExposed('personal-x', 'sess-1', exposed: false);
      final before = server.received
          .where((frame) => frame.kind == NetworkEnvelopeKind.presence)
          .length;
      await _waitUntil(
        () =>
            server.received
                .where((frame) => frame.kind == NetworkEnvelopeKind.presence)
                .length >
            before,
      );
      final after = PresenceFrame.fromEnvelope(
        server.received.lastWhere(
          (frame) => frame.kind == NetworkEnvelopeKind.presence,
        ),
      );
      expect(
        after!.sessions.containsKey('sess-1'),
        isFalse,
        reason: 'unpublished within one heartbeat (§6)',
      );
      await connector.stop();
      connector.dispose();
    },
  );

  test('roster + presence + wake hints surface on dedicated streams', () async {
    server.seedDevice('macbook', networks: ['personal-x']);
    final connector = buildConnector();
    final rosters = <NetworkEnvelope>[];
    final presences = <NetworkEnvelope>[];
    final sub1 = connector.rosterFrames.listen(rosters.add);
    final sub2 = connector.presenceFrames.listen(presences.add);
    await connector.start();
    await _waitUntil(() => rosters.isNotEmpty);
    expect(rosters.single.network, 'personal-x');
    await connector.stop();
    await sub1.cancel();
    await sub2.cancel();
    connector.dispose();
  });

  test(
    'DecodedMail metadata crosses the ACL; dmMail observes after sink and before ack',
    () async {
      final sinkEntered = Completer<void>();
      final releaseSink = Completer<void>();
      final written = <InboundMail>[];
      final observed = <InboundMail>[];
      final connector = buildConnector(
        decodeMail: (envelope) => DecodedMail(
          payload: envelope.ciphertext ?? '',
          sessionId: 'session-1',
          senderPubkey: 'c2VuZGVyLXB1Yg==',
          threaded: true,
        ),
      );
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (mail) async {
          written.add(mail);
          sinkEntered.complete();
          await releaseSink.future;
        },
      );
      final sub = connector.dmMail.listen(observed.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor(
          'metadata-1',
          'chan-1',
          ciphertext: '{"text":"clean steering","sessionId":"session-1"}',
        ),
      );
      await sinkEntered.future;
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(observed, isEmpty, reason: 'sink has not completed');
      expect(
        server.received.where((frame) => frame.kind == NetworkEnvelopeKind.ack),
        isEmpty,
        reason: 'ack cannot precede the mailbox write',
      );

      releaseSink.complete();
      await _waitUntil(
        () =>
            observed.isNotEmpty &&
            server.received.any(
              (frame) =>
                  frame.kind == NetworkEnvelopeKind.ack &&
                  frame.refId == 'metadata-1',
            ),
      );
      expect(written.single.text, 'clean steering');
      expect(observed.single.text, 'clean steering');
      expect(observed.single.sessionId, 'session-1');
      expect(observed.single.senderPubkey, 'c2VuZGVyLXB1Yg==');
      expect(observed.single.threaded, isTrue);
      await sub.cancel();
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'permanent MailDecodeException is rejected and acked without a loop',
    () async {
      final rejected = <RejectedMail>[];
      final connector = buildConnector(
        decodeMail: (_) =>
            throw const MailDecodeException('fanet1 authentication failed'),
      );
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (_) async => fail('undecryptable mail reached the sink'),
      );
      final sub = connector.rejections.listen(rejected.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor(
          'permanent-1',
          'chan-1',
          ciphertext: 'ciphertext-secret',
        ),
      );
      await _waitUntil(
        () =>
            rejected.isNotEmpty &&
            server.received.any(
              (frame) =>
                  frame.kind == NetworkEnvelopeKind.ack &&
                  frame.refId == 'permanent-1',
            ),
      );
      expect(rejected.single.reason, 'fanet1 authentication failed');
      expect(logs.join('\n'), isNot(contains('ciphertext-secret')));
      server.dropAll();
      await _waitUntil(() => connector.isConnected);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        server.deliveries.where((delivery) => delivery.msgId == 'permanent-1'),
        hasLength(1),
        reason: 'acked permanent failures never redeliver',
      );
      await sub.cancel();
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'transient decoder failure stays unacked and is not a rejection',
    () async {
      final rejected = <RejectedMail>[];
      final connector = buildConnector(
        decodeMail: (_) =>
            throw StateError('secure store temporarily unavailable'),
      );
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (_) async => fail('transient decode failure reached the sink'),
      );
      final sub = connector.rejections.listen(rejected.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('transient-1', 'chan-1'),
      );
      await _waitUntil(
        () => logs.any((line) => line.contains('mail decode failed')),
      );
      expect(rejected, isEmpty);
      expect(
        server.received.where((frame) => frame.kind == NetworkEnvelopeKind.ack),
        isEmpty,
      );
      await sub.cancel();
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'gh-2570: redelivery after a transient decode failure is decoded again '
    '(live incident 2026-12-05: mymac frame looped in the server backlog)',
    () async {
      var decodeAttempts = 0;
      final written = <String>[];
      final connector = buildConnector(
        decodeMail: (envelope) {
          decodeAttempts++;
          if (decodeAttempts == 1) {
            throw StateError('secure store temporarily unavailable');
          }
          return DecodedMail(payload: 'RECOVERED');
        },
      );
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (mail) async => written.add(mail.text),
      );
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('transient-2', 'chan-1'),
      );
      await _waitUntil(
        () => logs.any((line) => line.contains('mail decode failed')),
      );
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('transient-2', 'chan-1'),
      );
      await _waitUntil(() => decodeAttempts >= 2);
      await _waitUntil(() => written.isNotEmpty);
      expect(written, ['RECOVERED']);
      await _waitUntil(
        () => server.received.any((f) => f.kind == NetworkEnvelopeKind.ack),
      );
      await connector.stop();
      connector.dispose();
    },
  );

  test('MailDecoder seam: inbound ciphertext decodes before the ACL', () async {
    final written = <String>[];
    // Build a connector with a decoder to prove the seam.
    final upstream = ConnectorUpstreamClient(
      url: Uri.parse('wss://fake/ws'),
      transport: server.transport,
      ticketProvider: () async => 'ticket-2',
      deviceId: 'macbook',
      backoff: (attempt) => const Duration(milliseconds: 20),
      timers: const SystemTimers(),
    );
    final decoded = MachineConnector(
      registry: registry,
      upstream: upstream,
      decodeMail: (envelope) =>
          DecodedMail(payload: 'DECODED(${envelope.ciphertext})'),
      onLog: logs.add,
    );
    decoded.registerLocalSink(
      network: 'personal-x',
      channel: 'chan-1',
      sink: (mail) async => written.add(mail.text),
    );
    await decoded.start();
    await _waitUntil(() => decoded.isConnected);
    server.deliverTo(
      deviceId: 'macbook',
      mail: _mailFor('dec-1', 'chan-1', ciphertext: 'cipher-blob'),
    );
    await _waitUntil(() => written.contains('DECODED(cipher-blob)'));
    expect(written.single, 'DECODED(cipher-blob)');
    await decoded.stop();
    decoded.dispose();
  });

  test('ACL types are re-exported through the connector API surface', () {
    final decision = sanitizeRemoteWrite('/config');
    expect(decision, isA<AclReject>());
    expect(plainCiphertextDecoder(_mailFor('x', 'c')).payload, 'c');
    expect(
      const MailRoute(network: 'n', channel: 'c'),
      const MailRoute(network: 'n', channel: 'c'),
    );
  });

  test(
    '§8: inbound frames fan into dedicated streams; no-op kinds are ignored',
    () async {
      final connector = buildConnector();
      final roster = <NetworkEnvelope>[];
      final presence = <NetworkEnvelope>[];
      final wake = <NetworkEnvelope>[];
      connector.rosterFrames.listen(roster.add);
      connector.presenceFrames.listen(presence.add);
      connector.wakeHints.listen(wake.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      NetworkEnvelope frame(NetworkEnvelopeKind kind, {String? refId}) =>
          NetworkEnvelope(
            kind: kind,
            msgId: 'srv-${frameCounter++}',
            ts: '2026-11-12T10:00:00.000Z',
            refId: refId,
          );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.roster),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.presence),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.wakeHint),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.ack, refId: 'x'),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.hello),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.helloOk),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.ping),
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.pong),
      );
      await _waitUntil(
        () => roster.length + presence.length + wake.length == 3,
      );
      server.pushRawTo(
        deviceId: 'macbook',
        frame: frame(NetworkEnvelopeKind.error, refId: 'm0'),
      );
      await _waitUntil(
        () => logs.any((l) => l.contains('server error for m0')),
      );
      expect(roster, hasLength(1));
      expect(presence, hasLength(1));
      expect(wake, hasLength(1));
      expect(
        logs.last.contains('server error for m0'),
        isTrue,
        reason: '§4: server error frames surface through onLog',
      );
      await connector.stop();
      connector.dispose();
    },
  );

  test(
    'sealed send encrypts with the exact minted msgId before queueing',
    () async {
      server.seedDevice('macbook', networks: ['personal-x']);
      final connector = buildConnector();
      await connector.start();
      await _waitUntil(() => connector.isConnected);

      final id = await connector.sendMail(
        network: 'personal-x',
        channel: 'dm:user:u1:goal_builder@macbook',
        from: 'goal_builder@macbook',
        to: 'user:u1',
        ciphertextFor: (frameId) async => 'sealed-$frameId',
      );

      await _waitUntil(() => server.persistedMail.isNotEmpty);
      final sent = server.persistedMail.single;
      expect(sent.msgId, id);
      expect(sent.ciphertext, 'sealed-$id');
      await connector.stop();
      connector.dispose();
    },
  );

  test('async MailDecoder resolves before ACL and sink delivery', () async {
    final written = <String>[];
    final upstream = ConnectorUpstreamClient(
      url: Uri.parse('wss://fake/ws'),
      transport: server.transport,
      ticketProvider: () async => 'ticket-2',
      deviceId: 'macbook',
      deviceToken: 'tok-1',
      backoff: (attempt) => const Duration(milliseconds: 20),
      timers: const SystemTimers(),
    );
    final decoded =
        MachineConnector(
          registry: registry,
          upstream: upstream,
          decodeMail: (envelope) async {
            await Future<void>.delayed(Duration.zero);
            return DecodedMail(payload: 'DECODED(${envelope.ciphertext})');
          },
          onLog: logs.add,
        )..registerLocalSink(
          network: 'personal-x',
          channel: 'chan-1',
          sink: (mail) async => written.add(mail.text),
        );
    await decoded.start();
    await _waitUntil(() => decoded.isConnected);
    server.deliverTo(
      deviceId: 'macbook',
      mail: _mailFor('async-dec-1', 'chan-1', ciphertext: 'cipher-blob'),
    );
    await _waitUntil(() => written.isNotEmpty);
    expect(written.single, 'DECODED(cipher-blob)');
    await decoded.stop();
    decoded.dispose();
  });

  group('own-echo belt (incident 8ff48b96)', () {
    // The connector's decode seam classifies own-reply-echo-shaped frames
    // (DecodedMail.ownEcho + empty payload). The belt splits them by the
    // ONLY honest local signal — the frame id: an id this connector minted
    // is our echoed reply (quiet ack/drop); anything else with a rewritten
    // sender is a malformed inbound that must never disappear silently.
    test('own reply echo (id this connector minted) acks quietly', () async {
      final connector = buildConnector(
        decodeMail: (envelope) => const DecodedMail(payload: '', ownEcho: true),
      );
      final written = <InboundMail>[];
      final rejections = <RejectedMail>[];
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (mail) async => written.add(mail),
      );
      connector.rejections.listen(rejections.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      final sentId = await connector.sendMail(
        network: 'personal-x',
        channel: 'chan-1',
        from: 'goal_builder@macbook',
        to: 'user:u1',
        ciphertext: 'c1',
      );
      await _waitUntil(
        () => server.persistedMail.any((frame) => frame.msgId == sentId),
      );
      // The server fans our own frame back to the sending device — the
      // own-reply echo shape (from == addressed agent, to elsewhere).
      final echo = server.persistedMail
          .where((frame) => frame.msgId == sentId)
          .first;
      server.deliverTo(deviceId: 'macbook', mail: echo);
      await _waitUntil(
        () => server.received.any(
          (frame) =>
              frame.kind == NetworkEnvelopeKind.ack && frame.refId == sentId,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(written, isEmpty);
      expect(rejections, isEmpty);
      expect(logs, anyElement(contains('own reply echo')));
      expect(
        logs.where((line) => line.contains('non-echo')),
        isEmpty,
        reason: 'a frame we minted must never raise the rewrite alarm',
      );
      await connector.stop();
      connector.dispose();
    });

    test(
      'minted DM echo is suppressed by id before user-side decoding',
      () async {
        var decodeCalls = 0;
        final connector = buildConnector(
          decodeMail: (envelope) {
            decodeCalls++;
            return const DecodedMail(payload: 'must not reach the sink');
          },
        );
        final written = <InboundMail>[];
        final rejections = <RejectedMail>[];
        const channel = 'dm:user:u1:goal@macbook';
        connector.registerLocalSink(
          network: 'personal-x',
          channel: channel,
          sink: (mail) async => written.add(mail),
        );
        connector.rejections.listen(rejections.add);
        await connector.start();
        await _waitUntil(() => connector.isConnected);
        final sentId = await connector.sendMail(
          network: 'personal-x',
          channel: channel,
          from: 'user:u1',
          to: 'goal@macbook',
          ciphertext: 'sealed-request',
        );
        await _waitUntil(
          () => server.persistedMail.any((frame) => frame.msgId == sentId),
        );
        final echo = server.persistedMail.singleWhere(
          (frame) => frame.msgId == sentId,
        );
        server.deliverTo(deviceId: 'macbook', mail: echo);
        await _waitUntil(
          () => server.received.any(
            (frame) =>
                frame.kind == NetworkEnvelopeKind.ack && frame.refId == sentId,
          ),
        );

        expect(written, isEmpty);
        expect(rejections, isEmpty);
        expect(decodeCalls, 0);
        expect(logs, anyElement(contains('own DM echo')));
        await connector.stop();
        connector.dispose();
      },
    );

    test(
      'non-echo own-echo-shaped frame (rewritten sender) acks loudly',
      () async {
        final connector = buildConnector(
          decodeMail: (envelope) =>
              const DecodedMail(payload: '', ownEcho: true),
        );
        final written = <InboundMail>[];
        final rejections = <RejectedMail>[];
        connector.registerLocalSink(
          network: 'personal-x',
          channel: 'chan-1',
          sink: (mail) async => written.add(mail),
        );
        connector.rejections.listen(rejections.add);
        await connector.start();
        await _waitUntil(() => connector.isConnected);

        // msgId 8ff48b96-… shape: an id the connector NEVER minted, with
        // the sender rewritten to the addressed agent. The wire ciphertext
        // stays INTACT (validation requires it); the DECODED payload is
        // empty because the decoder short-circuited on the rewritten
        // sender — exactly how the live frame behaved.
        server.deliverTo(
          deviceId: 'macbook',
          mail: _mailFor('8ff48b96', 'chan-1', ciphertext: 'frame-ciphertext'),
        );
        await _waitUntil(
          () => server.received.any(
            (frame) =>
                frame.kind == NetworkEnvelopeKind.ack &&
                frame.refId == '8ff48b96',
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(written, isEmpty);
        expect(rejections, hasLength(1));
        expect(
          rejections.single.reason,
          'non-echo frame with rewritten sender: sender id equals the '
          'addressed agent and the payload is empty',
        );
        expect(
          logs,
          anyElement(
            allOf(
              contains('::warning'),
              contains('non-echo frame with rewritten sender'),
              contains('8ff48b96'),
            ),
          ),
          reason: 'the field-visible regression tripwire',
        );
        await connector.stop();
        connector.dispose();
      },
    );

    test('empty payload WITHOUT the own-echo flag still takes the ACL reject '
        'path (belt never swallows plain empty writes)', () async {
      final connector = buildConnector(
        decodeMail: (envelope) => const DecodedMail(payload: ''),
      );
      final rejections = <RejectedMail>[];
      connector.registerLocalSink(
        network: 'personal-x',
        channel: 'chan-1',
        sink: (_) async {},
      );
      connector.rejections.listen(rejections.add);
      await connector.start();
      await _waitUntil(() => connector.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('empty-plain', 'chan-1', ciphertext: 'opaque'),
      );
      await _waitUntil(() => rejections.isNotEmpty);
      expect(
        rejections.single.reason,
        'empty remote write carries nothing to deliver',
      );
      await connector.stop();
      connector.dispose();
    });
  });

  group('[dm-trace] hop lines (docs/dm-tracing.md)', () {
    const channel = 'dm:user:u1:goal_builder@macbook';
    late List<String> written;
    late MachineConnector connector;

    setUp(() async {
      server.seedDevice('macbook', networks: ['personal-x']);
      written = <String>[];
      connector = buildConnector();
      connector.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (mail) async => written.add(mail.msgId),
      );
      await connector.start();
      await _waitUntil(() => connector.isConnected);
    });

    tearDown(() async {
      await connector.stop();
      connector.dispose();
    });

    Iterable<String> hop(String name, [String? msgId]) => logs.where(
      (line) =>
          line.contains('hop=$name ') &&
          (msgId == null || line.contains('msgId=$msgId ')),
    );

    bool acked(String msgId) => server.received.any(
      (frame) => frame.kind == NetworkEnvelopeKind.ack && frame.refId == msgId,
    );

    test('ack while the link is down: ack_tx via=deferred (the server '
        'redelivers; the offline branch of the ack trace is pinned)', () async {
      // A dedicated connector with ONE gated sink: the group's connector
      // already holds the device socket, so it steps aside first.
      await connector.stop();
      final entered = Completer<void>();
      final gate = Completer<void>();
      final offline = buildConnector();
      addTearDown(offline.dispose);
      offline.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (_) async {
          if (!entered.isCompleted) entered.complete();
          await gate.future;
        },
      );
      await offline.start();
      await _waitUntil(() => offline.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-off', channel, ciphertext: 'ciphertext-off'),
      );
      await entered.future;
      server.failNextDials = 1000; // set first: the redial must not win
      server.dropAll();
      await _waitUntil(() => !offline.isConnected);
      gate.complete();
      await _waitUntil(() => hop('ack_tx', 'dm-off').isNotEmpty);
      expect(
        hop('ack_tx', 'dm-off').single,
        allOf(contains('via=deferred'), contains('side=daemon')),
      );
      server.failNextDials = 0;
      await offline.stop();
    });

    test('accepted DM: frame_rx (from/kind) → ack_tx via=live, side=daemon on '
        'every line, never the payload', () async {
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-1', channel, ciphertext: 'secret-ciphertext-1'),
      );
      await _waitUntil(() => written.contains('dm-1'));
      await _waitUntil(() => acked('dm-1'));
      final rx = hop('frame_rx', 'dm-1').single;
      expect(
        rx,
        matches(
          RegExp(
            r'^\[dm-trace\] \d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z '
            r'hop=frame_rx ',
          ),
        ),
      );
      expect(rx, contains('side=daemon'));
      expect(rx, contains('from=user'), reason: 'user senders stay anonymous');
      expect(rx, contains('kind=mail'));
      expect(
        hop('ack_tx', 'dm-1').single,
        allOf(contains('via=live'), contains('side=daemon')),
      );
      expect(hop('echo_drop', 'dm-1'), isEmpty);
      expect(hop('dedup_drop', 'dm-1'), isEmpty);
      expect(logs.join('\n'), isNot(contains('secret-ciphertext-1')));
    });

    test('redelivery after a successful write: dedup_drop with firstSeen, '
        'replacement ack — no second sink write (gh-2570 AC1)', () async {
      server.deliverTo(deviceId: 'macbook', mail: _mailFor('dm-2', channel));
      await _waitUntil(() => written.contains('dm-2'));
      await _waitUntil(() => acked('dm-2'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      server.deliverTo(deviceId: 'macbook', mail: _mailFor('dm-2', channel));
      await _waitUntil(() => hop('dedup_drop', 'dm-2').isNotEmpty);
      expect(hop('frame_rx', 'dm-2'), hasLength(2));
      final drop = hop('dedup_drop', 'dm-2').single;
      expect(
        drop,
        contains(
          RegExp(r'firstSeen=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z'),
        ),
      );
      expect(
        drop,
        contains('state=ackable'),
        reason:
            'the original '
            'completed its ack-worthy terminal path; the duplicate may '
            'repair a lost first ack',
      );
      expect(drop, contains('side=daemon'));
      expect(written.where((id) => id == 'dm-2'), hasLength(1));
      await _waitUntil(() => acked('dm-2'));
      expect(
        hop('ack_tx', 'dm-2'),
        hasLength(2),
        reason:
            'gh-2570: the terminal duplicate re-acks — relay acks are '
            'idempotent, so the replacement repairs a lost first ack',
      );
    });

    test('ACL reject: acl_drop reason + ack_tx via=live; an agent sender is '
        'traced by its DEVICE prefix', () async {
      server.deliverTo(
        deviceId: 'macbook',
        mail: NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'rm-9',
          network: 'personal-x',
          channel: channel,
          from: 'scout@device-other-1',
          to: 'goal_builder@macbook',
          ts: '2026-11-12T10:00:00.000Z',
          ciphertext: '/approval secret-marker-xyz',
        ),
      );
      await _waitUntil(() => hop('acl_drop', 'rm-9').isNotEmpty);
      await _waitUntil(() => acked('rm-9'));
      final drop = hop('acl_drop', 'rm-9').single;
      expect(drop, contains('reason='));
      expect(drop, contains('side=daemon'));
      expect(drop, isNot(contains('secret-marker-xyz')));
      expect(
        logs,
        anyElement(contains('ACL rejected mail rm-9: ')),
        reason: 'the existing diagnostic stays',
      );
      expect(hop('frame_rx', 'rm-9').single, contains('from=device-o'));
      expect(hop('ack_tx', 'rm-9').single, contains('via=live'));
      expect(written, isEmpty);
    });

    test(
      'own echo: echo_drop reason=own_echo, ack_tx via=live, no sink write',
      () async {
        final sentId = await connector.sendMail(
          network: 'personal-x',
          channel: channel,
          from: 'goal_builder@macbook',
          to: 'user:u1',
          ciphertext: 'c-own',
        );
        await _waitUntil(
          () => server.persistedMail.any((frame) => frame.msgId == sentId),
        );
        final echo = server.persistedMail
            .where((frame) => frame.msgId == sentId)
            .first;
        server.deliverTo(deviceId: 'macbook', mail: echo);
        await _waitUntil(() => hop('echo_drop', sentId).isNotEmpty);
        await _waitUntil(() => acked(sentId));
        final drop = hop('echo_drop', sentId).single;
        expect(drop, contains('reason=own_echo'));
        expect(drop, contains('side=daemon'));
        expect(hop('ack_tx', sentId).single, contains('via=live'));
        expect(written, isEmpty);
      },
    );

    test('own echo redelivery: terminal duplicate re-acks, no repeated '
        'echo_drop side effect (gh-2570 AC4)', () async {
      final sentId = await connector.sendMail(
        network: 'personal-x',
        channel: channel,
        from: 'goal_builder@macbook',
        to: 'user:u1',
        ciphertext: 'c-own2',
      );
      await _waitUntil(
        () => server.persistedMail.any((frame) => frame.msgId == sentId),
      );
      final echo = server.persistedMail
          .where((frame) => frame.msgId == sentId)
          .first;
      server.deliverTo(deviceId: 'macbook', mail: echo);
      await _waitUntil(() => acked(sentId));
      expect(hop('echo_drop', sentId), hasLength(1));
      // The echo's ack is lost / the relay redelivers the echo frame.
      server.deliverTo(deviceId: 'macbook', mail: echo);
      await _waitUntil(() => hop('dedup_drop', sentId).isNotEmpty);
      expect(
        hop('echo_drop', sentId),
        hasLength(1),
        reason: 'the collapsed echo duplicate repeats nothing',
      );
      expect(hop('dedup_drop', sentId).single, contains('state=ackable'));
      await _waitUntil(() => hop('ack_tx', sentId).length == 2);
      expect(hop('ack_tx', sentId), hasLength(2));
      expect(written, isEmpty);
    });

    test('outbox: outbox_enqueue reason=upstream_down while the link is down; '
        'outbox_drain queued/ageMs/delivered on resume', () async {
      server.dropAll();
      server.failNextDials = 1000;
      await _waitUntil(() => !connector.isConnected);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final id1 = await connector.sendMail(
        network: 'personal-x',
        channel: channel,
        from: 'goal_builder@macbook',
        to: 'user:u1',
        ciphertext: 'q-1',
      );
      final id2 = await connector.sendMail(
        network: 'personal-x',
        channel: channel,
        from: 'goal_builder@macbook',
        to: 'user:u1',
        ciphertext: 'q-2',
      );
      expect(
        hop('outbox_enqueue', id1).single,
        allOf(contains('reason=upstream_down'), contains('side=daemon')),
      );
      expect(hop('outbox_enqueue', id2), hasLength(1));
      expect(hop('outbox_drain'), isEmpty, reason: 'nothing drains offline');

      server.failNextDials = 0;
      await _waitUntil(() => connector.isConnected);
      await _waitUntil(() => server.persistedMail.length >= 2);
      final drain = hop('outbox_drain').single;
      expect(drain, contains('msgId=$id1'));
      expect(drain, contains('queued=2'));
      expect(drain, contains('delivered=2'));
      expect(drain, contains(RegExp(r'ageMs=\d+')));
      expect(drain, isNot(contains('reason=')));
      expect(logs.join('\n'), isNot(contains('q-1')));
    });
  });

  group('terminal-duplicate replacement ack (gh-2570 IT-1)', () {
    const channel = 'dm:user:u1:goal_builder@macbook';
    late List<String> written;
    var decodes = 0;
    late MachineConnector connector;

    setUp(() async {
      server.seedDevice('macbook', networks: ['personal-x']);
      written = <String>[];
      decodes = 0;
      connector = buildConnector(
        decodeMail: (envelope) {
          decodes++;
          return plainCiphertextDecoder(envelope);
        },
      );
      connector.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (mail) async => written.add(mail.msgId),
      );
      await connector.start();
      await _waitUntil(() => connector.isConnected);
    });

    tearDown(() async {
      await connector.stop();
      connector.dispose();
    });

    Iterable<String> hop(String name, [String? msgId]) => logs.where(
      (line) =>
          line.contains('hop=$name ') &&
          (msgId == null || line.contains('msgId=$msgId ')),
    );

    List<NetworkEnvelope> acksFor(String msgId) => server.received
        .where(
          (frame) =>
              frame.kind == NetworkEnvelopeKind.ack && frame.refId == msgId,
        )
        .toList();

    test('lost first ack: one redelivery re-acks without a second '
        'decode/ACL/sink run (AC1/E1)', () async {
      server.ignoreNextAcks = 1;
      final frame = _mailFor('dm-lost', channel, ciphertext: 'c-lost');
      server.deliverTo(deviceId: 'macbook', mail: frame);
      await _waitUntil(() => written.contains('dm-lost'));
      await _waitUntil(() => acksFor('dm-lost').length == 1);
      expect(
        acksFor('dm-lost'),
        hasLength(1),
        reason:
            'the first ack was SENT but the relay ignored it — the '
            'mailbox write is done and the frame stays pending',
      );
      expect(hop('ack_tx', 'dm-lost'), hasLength(1));
      // Relay redelivery: the byte-identical frame comes back.
      server.deliverTo(deviceId: 'macbook', mail: frame);
      await _waitUntil(() => acksFor('dm-lost').length == 2);
      expect(decodes, 1, reason: 'a terminal duplicate must not re-decode');
      expect(written.where((id) => id == 'dm-lost'), hasLength(1));
      expect(hop('dedup_drop', 'dm-lost'), hasLength(1));
      expect(hop('dedup_drop', 'dm-lost').single, contains('state=ackable'));
      expect(
        hop('ack_tx', 'dm-lost').every((line) => line.contains('via=live')),
        isTrue,
      );
    });

    test('duplicate while the original sink is gated: no early ack, FIFO '
        'held; completing the sink acks once (AC2/E2)', () async {
      final entered = Completer<void>();
      final gate = Completer<void>();
      final ordered = <String>[];
      await connector.stop();
      connector.dispose();
      final gated = buildConnector();
      addTearDown(gated.dispose);
      gated.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (mail) async {
          if (mail.msgId == 'dm-g') {
            entered.complete();
            await gate.future;
          }
          ordered.add(mail.msgId);
        },
      );
      await gated.start();
      await _waitUntil(() => gated.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-g', channel, ciphertext: 'c-g'),
      );
      await entered.future;
      // The duplicate arrives while the original sink is parked in the
      // gate: coalesced, unacked.
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-g', channel, ciphertext: 'c-g'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        acksFor('dm-g'),
        isEmpty,
        reason:
            'the in-flight duplicate must not ack from a terminal '
            'state that has not completed',
      );
      expect(hop('dedup_drop', 'dm-g').single, contains('state=in_flight'));
      // A later same-route mail: the duplicate must not release or bypass
      // the FIFO — dm-h runs only after dm-g completes.
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-h', channel, ciphertext: 'c-h'),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        ordered,
        isEmpty,
        reason:
            'dm-h is parked behind the gated dm-g — the duplicate '
            'released nothing',
      );
      gate.complete();
      await _waitUntil(() => acksFor('dm-g').isNotEmpty);
      await _waitUntil(() => ordered.length == 2);
      expect(ordered, ['dm-g', 'dm-h'], reason: 'per-route FIFO held');
      expect(
        acksFor('dm-g'),
        hasLength(1),
        reason:
            'only the original completion acks — the earlier '
            'in-flight duplicate stays collapsed and unacked',
      );
      await gated.stop();
    });

    test(
      'transient sink failure after redeliveries: no duplicate-induced '
      'ack; release permits full reprocess to one success (AC3/E3)',
      () async {
        var attempts = 0;
        await connector.stop();
        connector.dispose();
        final flaky = buildConnector(
          decodeMail: (envelope) {
            decodes++;
            return plainCiphertextDecoder(envelope);
          },
        );
        addTearDown(flaky.dispose);
        flaky.registerLocalSink(
          network: 'personal-x',
          channel: channel,
          sink: (mail) async {
            attempts++;
            if (attempts <= 2) {
              throw StateError('transient sink outage $attempts');
            }
            written.add(mail.msgId);
          },
        );
        await flaky.start();
        await _waitUntil(() => flaky.isConnected);
        final frame = _mailFor('dm-t', channel, ciphertext: 'c-t');
        // Attempt 1 fails transiently: released, unacked.
        server.deliverTo(deviceId: 'macbook', mail: frame);
        await _waitUntil(() => attempts == 1);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(acksFor('dm-t'), isEmpty);
        expect(decodes, 1);
        // Attempt 2 (relay redelivery) fails again — still unacked.
        server.deliverTo(deviceId: 'macbook', mail: frame);
        await _waitUntil(() => attempts == 2);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(acksFor('dm-t'), isEmpty);
        expect(
          decodes,
          2,
          reason:
              'a released retry re-decodes — dedup must never bypass the '
              'decode/ACL path for a retrying frame',
        );
        // Attempt 3 succeeds → exactly one ack, exactly one success.
        server.deliverTo(deviceId: 'macbook', mail: frame);
        await _waitUntil(() => acksFor('dm-t').isNotEmpty);
        expect(attempts, 3);
        expect(written.where((id) => id == 'dm-t'), hasLength(1));
        expect(hop('ack_tx', 'dm-t'), hasLength(1));
        await flaky.stop();
      },
    );

    test('permanent decode rejection: duplicate re-acks without repeating '
        'the rejection side effect (AC4)', () async {
      var rejectionEvents = 0;
      var rejects = 0;
      await connector.stop();
      connector.dispose();
      final rejecting = buildConnector(
        decodeMail: (envelope) {
          rejects++;
          throw const MailDecodeException('undecryptable-for-test');
        },
      );
      addTearDown(rejecting.dispose);
      rejecting.rejections.listen((_) => rejectionEvents++);
      rejecting.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (mail) async => written.add(mail.msgId),
      );
      await rejecting.start();
      await _waitUntil(() => rejecting.isConnected);
      final frame = _mailFor('rm-perm', channel, ciphertext: 'c-perm');
      server.deliverTo(deviceId: 'macbook', mail: frame);
      await _waitUntil(() => acksFor('rm-perm').isNotEmpty);
      expect(rejects, 1);
      expect(rejectionEvents, 1);
      // Redelivery: terminal duplicate — replacement ack, NO second
      // rejection event, NO second decode.
      server.deliverTo(deviceId: 'macbook', mail: frame);
      await _waitUntil(() => acksFor('rm-perm').length == 2);
      expect(
        rejects,
        1,
        reason: 'the collapsed duplicate must not re-decode or re-reject',
      );
      expect(rejectionEvents, 1);
      expect(hop('dedup_drop', 'rm-perm').single, contains('state=ackable'));
      await rejecting.stop();
    });

    test('offline ack stays intent-only; a later online terminal duplicate '
        'repairs the ack without a second write (AC5/E4)', () async {
      final entered = Completer<void>();
      final gate = Completer<void>();
      await connector.stop();
      connector.dispose();
      final offline = buildConnector();
      addTearDown(offline.dispose);
      offline.registerLocalSink(
        network: 'personal-x',
        channel: channel,
        sink: (mail) async {
          if (mail.msgId == 'dm-rep') {
            entered.complete();
            await gate.future;
          }
          written.add(mail.msgId);
        },
      );
      await offline.start();
      await _waitUntil(() => offline.isConnected);
      server.deliverTo(
        deviceId: 'macbook',
        mail: _mailFor('dm-rep', channel, ciphertext: 'c-rep'),
      );
      await entered.future;
      server.failNextDials = 100; // set first: the redial must not win
      server.dropAll();
      await _waitUntil(() => !offline.isConnected);
      gate.complete();
      await _waitUntil(
        () => hop(
          'ack_tx',
          'dm-rep',
        ).any((line) => line.contains('via=deferred')),
      );
      expect(
        acksFor('dm-rep'),
        isEmpty,
        reason:
            'the deferred ack never reached the relay — intent/trace '
            'only, never reported as relay success',
      );
      expect(written, ['dm-rep']);
      // Resume: the relay redelivers the still-pending frame; the
      // terminal duplicate repairs the ack live without a second
      // mailbox write and without touching the envelope bytes/id.
      server.failNextDials = 0;
      await _waitUntil(() => offline.isConnected);
      await _waitUntil(() => acksFor('dm-rep').isNotEmpty);
      expect(written.where((id) => id == 'dm-rep'), hasLength(1));
      expect(hop('dedup_drop', 'dm-rep').single, contains('state=ackable'));
      expect(
        hop('ack_tx', 'dm-rep').last.contains('via=live'),
        isTrue,
        reason: 'the repair ack rides the live link',
      );
      await offline.stop();
    });

    test(
      'conflicting same-id content: never acked from the original '
      'state; credential-free warning passes the byte-scan (AC7/E6)',
      () async {
        server.deliverTo(
          deviceId: 'macbook',
          mail: _mailFor('dm-c', channel, ciphertext: 'c-c'),
        );
        await _waitUntil(() => written.contains('dm-c'));
        await _waitUntil(() => acksFor('dm-c').isNotEmpty);
        final attacker = NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'dm-c',
          network: 'personal-x',
          channel: channel,
          from: 'user:attacker',
          to: 'goal_builder@macbook',
          ts: '2026-11-12T10:00:00.000Z',
          ciphertext: 'INJECTED-ATTACKER-PAYLOAD',
        );
        server.deliverTo(deviceId: 'macbook', mail: attacker);
        await _waitUntil(() => hop('dedup_drop', 'dm-c').isNotEmpty);
        expect(
          hop('dedup_drop', 'dm-c').single,
          contains('reason=id_conflict'),
        );
        expect(
          logs.any(
            (line) => line.contains('::warning') && line.contains('dm-c'),
          ),
          isTrue,
          reason: 'a credential-free protocol warning names the diagnosis',
        );
        expect(
          acksFor('dm-c'),
          hasLength(1),
          reason:
              'the conflicting frame is never acked from the original '
              'id state',
        );
        expect(written.where((id) => id == 'dm-c'), hasLength(1));
        expect(decodes, 1);
        // AC7 byte-scan: attacker ciphertext never reaches the logs.
        expect(logs.join('\n'), isNot(contains('INJECTED-ATTACKER-PAYLOAD')));
      },
    );
  });
}

NetworkEnvelope _mailFor(
  String msgId,
  String channel, {
  String ciphertext = 'c',
}) => NetworkEnvelope(
  kind: NetworkEnvelopeKind.mail,
  msgId: msgId,
  network: 'personal-x',
  channel: channel,
  from: 'user:u1',
  to: 'goal_builder@macbook',
  ts: '2026-11-12T10:00:00.000Z',
  ciphertext: ciphertext,
);

Future<void> _waitUntil(bool Function() condition) async {
  for (var i = 0; i < 200; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('condition not met within 2s');
}
