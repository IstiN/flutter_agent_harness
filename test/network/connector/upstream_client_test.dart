// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/rate_backoff.dart';
import 'package:flutter_agent_harness/src/network/connector/presence_engine.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:test/test.dart';

import 'fake_connector_time.dart';

/// In-memory socket pair: the fake transport's dial returns a socket whose
/// writes land in the test's hands and whose inbound frames come from the
/// test. No timers, NO read-timeouts anywhere (backend field note: a
/// cancelled read closes the connection).
final class FakeSocket implements ConnectorSocket {
  final controller = StreamController<NetworkEnvelope>.broadcast();
  final sent = <NetworkEnvelope>[];
  var closed = false;

  @override
  Stream<NetworkEnvelope> get frames => controller.stream;

  @override
  bool get isOpen => !closed;

  @override
  Future<void> send(NetworkEnvelope envelope) async {
    if (closed) throw StateError('socket closed');
    sent.add(envelope);
  }

  @override
  Future<void> close() async {
    closed = true;
    await controller.close();
  }

  void receive(NetworkEnvelope envelope) => controller.add(envelope);

  void drop() => controller.close();
}

/// A [FakeSocket] whose drop carries a peer close status — the
/// [ConnectorCloseInfo] seam the IO adapter implements over
/// `WebSocket.closeCode` (4001 = the server kept another socket of this
/// device and closed this dial).
final class FakeCloseCodeSocket extends FakeSocket
    implements ConnectorCloseInfo {
  FakeCloseCodeSocket(this.closeCode, [this.closeReason]);

  @override
  final int? closeCode;

  /// The peer's close reason text (`dart:io`'s `WebSocket.closeReason`).
  @override
  final String? closeReason;
}

final class FakeTransport implements ConnectorTransport {
  FakeSocket? next;
  final sockets = <FakeSocket>[];
  final dialTickets = <String>[];
  var failNextDial = false;

  /// The error the next failed dial throws (default: a plain StateError).
  Object? failNextDialWith;
  final dials = <Uri>[];

  FakeSocket? get lastSocket => sockets.isEmpty ? null : sockets.last;

  @override
  Future<ConnectorSocket> dial(Uri url, String ticket) async {
    dials.add(url);
    dialTickets.add(ticket);
    if (failNextDial) {
      failNextDial = false;
      throw failNextDialWith ?? StateError('server unreachable');
    }
    if (next == null) throw StateError('no socket scripted');
    final socket = next!;
    next = null;
    sockets.add(socket);
    return socket;
  }
}

/// Manually-fired timers mirroring the presence test fakes.
final class FakeTimer implements ConnectorTimer {
  FakeTimer({required this.fire});
  final void Function() fire;
  bool cancelled = false;

  @override
  void cancel() => cancelled = true;
}

final class FakeTimers implements ConnectorTimers {
  final periodicTimers = <FakeTimer>[];
  final delayedTimers = <FakeTimer>[];

  @override
  ConnectorTimer periodic(Duration interval, void Function() onTick) {
    final timer = FakeTimer(fire: onTick);
    periodicTimers.add(timer);
    return timer;
  }

  @override
  ConnectorTimer delayed(Duration duration, void Function() onFire) {
    final timer = FakeTimer(fire: onFire);
    delayedTimers.add(timer);
    return timer;
  }

  void fireDelayed() {
    for (final timer in List.of(delayedTimers)) {
      if (!timer.cancelled) timer.fire();
    }
  }

  void firePings([int count = 1]) {
    for (var i = 0; i < count; i++) {
      for (final timer in List.of(periodicTimers)) {
        if (!timer.cancelled) timer.fire();
      }
    }
  }
}

Future<void> pump() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

NetworkEnvelope helloOk(String refId) => NetworkEnvelope(
  kind: NetworkEnvelopeKind.helloOk,
  msgId: 'ok-1',
  refId: refId,
  ts: '2026-11-12T10:00:00.000Z',
);

NetworkEnvelope roster({String msgId = 'roster-1'}) => NetworkEnvelope(
  kind: NetworkEnvelopeKind.roster,
  msgId: msgId,
  ts: '2026-11-12T10:00:00.000Z',
  payload: {
    'networks': [
      {'id': 'personal-x', 'agents': []},
    ],
  },
);

void main() {
  test('backoff schedule: 1s doubling capped at 30s (contract §4)', () {
    expect(upstreamBackoff(1), const Duration(seconds: 1));
    expect(upstreamBackoff(2), const Duration(seconds: 2));
    expect(upstreamBackoff(3), const Duration(seconds: 4));
    expect(upstreamBackoff(4), const Duration(seconds: 8));
    expect(upstreamBackoff(5), const Duration(seconds: 16));
    expect(upstreamBackoff(6), const Duration(seconds: 30));
    expect(upstreamBackoff(50), const Duration(seconds: 30));
    expect(upstreamBackoff(0), const Duration(seconds: 1));
  });

  test(
    'handshake: dial with fresh ticket, hello, hello_ok → connected',
    () async {
      final transport = FakeTransport();
      final socket = FakeSocket();
      transport.next = socket;
      final tickets = 0;
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 'ticket-$tickets',
        deviceId: 'macbook',
        deviceToken: 'tok-1',
        rosterDigest: () => 'digest-1',
        timers: FakeTimers(),
      );
      final states = <ConnectorLinkState>[];
      final sub = client.stateChanges.listen(states.add);
      await client.start();
      await pump();

      expect(states, [
        ConnectorLinkState.connecting,
        ConnectorLinkState.handshaking,
      ]);
      expect(transport.dialTickets.single, 'ticket-0');
      expect(transport.dials.single.queryParameters['ticket'], 'ticket-0');
      final hello = socket.sent.single;
      expect(hello.kind, NetworkEnvelopeKind.hello);
      expect(hello.payload['deviceId'], 'macbook');
      expect(hello.payload['deviceToken'], 'tok-1');
      expect(hello.payload['rosterDigest'], 'digest-1');
      expect(client.isReady, isFalse);

      socket.receive(helloOk(hello.msgId));
      socket.receive(roster());
      await pump();
      expect(states, [
        ConnectorLinkState.connecting,
        ConnectorLinkState.handshaking,
        ConnectorLinkState.connected,
      ]);
      expect(client.isReady, isTrue);
      expect(client.lastRoster, isNotNull);
      await sub.cancel();
      await client.stop();
      client.dispose();
    },
  );

  test('wrong hello_ok refId fails the handshake and retries', () async {
    final transport = FakeTransport();
    final socket = FakeSocket();
    transport.next = socket;
    final timers = FakeTimers();
    final logs = <String>[];
    final client = ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: transport,
      ticketProvider: () async => 't',
      deviceId: 'macbook',
      backoff: (attempt) => const Duration(milliseconds: 1),
      timers: timers,
      onLog: logs.add,
    );
    await client.start();
    await pump();
    expect(client.attempts, 0);
    socket.receive(helloOk('mismatched-ref'));
    await pump();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(logs.join(' '), contains('unexpected handshake reply'));
    expect(client.state, ConnectorLinkState.disconnected);
    // The retry needs a scripted socket this time.
    transport.next = FakeSocket();
    timers.fireDelayed();
    await pump();
    expect(client.attempts, 1);
    await client.stop();
    client.dispose();
  });

  test(
    'mail + roster frames surface on inbound; ping answers with pong',
    () async {
      final transport = FakeTransport();
      final socket = FakeSocket();
      transport.next = socket;
      final timers = FakeTimers();
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 't',
        deviceId: 'macbook',
        timers: timers,
      );
      final inbound = <NetworkEnvelope>[];
      final sub = client.inbound.listen(inbound.add);
      await client.start();
      await pump();
      socket.receive(helloOk(socket.sent.single.msgId));
      socket.receive(roster());
      await pump();

      // Server ping → automatic application-level pong (no read timeouts).
      socket.receive(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.ping,
          msgId: 'srv-ping',
          ts: '2026-11-12T10:00:00.000Z',
        ),
      );
      await pump();
      final pongs = socket.sent
          .where((frame) => frame.kind == NetworkEnvelopeKind.pong)
          .toList();
      expect(pongs, hasLength(1));
      expect(pongs.single.refId, 'srv-ping');

      // Client ping timer fires every 20s (contract §4).
      timers.firePings(2);
      expect(
        socket.sent.where((frame) => frame.kind == NetworkEnvelopeKind.ping),
        hasLength(2),
      );

      final mail = NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: 'm-1',
        network: 'personal-x',
        channel: 'chan-1',
        from: 'user:u1',
        to: 'goal_builder@macbook',
        ts: '2026-11-12T10:00:00.000Z',
        seq: 3,
        ciphertext: 'c',
      );
      socket.receive(mail);
      await pump();
      expect(
        inbound.map((frame) => frame.kind),
        containsAll([NetworkEnvelopeKind.mail, NetworkEnvelopeKind.roster]),
      );
      await sub.cancel();
      await client.stop();
      client.dispose();
    },
  );

  test(
    'socket drop → backoff → resume hello carries the same identity',
    () async {
      final transport = FakeTransport();
      final socket = FakeSocket();
      transport.next = socket;
      final timers = FakeTimers();
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 't-2',
        deviceId: 'macbook',
        deviceToken: 'tok-1',
        backoff: (attempt) => const Duration(seconds: 2),
        timers: timers,
      );
      final states = <ConnectorLinkState>[];
      final sub = client.stateChanges.listen(states.add);
      await client.start();
      await pump();
      socket.receive(helloOk(socket.sent.single.msgId));
      await pump();
      expect(client.isReady, isTrue);

      socket.drop();
      await pump();
      expect(client.state, ConnectorLinkState.disconnected);
      expect(client.attempts, 1);
      // Backoff timer armed; firing it redials (resume by same pair).
      final secondSocket = FakeSocket();
      transport.next = secondSocket;
      timers.fireDelayed();
      await pump();
      expect(transport.dials, hasLength(2));
      expect(transport.dialTickets.last, 't-2');
      final resumedHello = transport.lastSocket!.sent.firstWhere(
        (frame) => frame.kind == NetworkEnvelopeKind.hello,
      );
      expect(resumedHello.payload['deviceId'], 'macbook');
      expect(resumedHello.payload['deviceToken'], 'tok-1');
      expect(states.last, ConnectorLinkState.handshaking);
      transport.lastSocket!.receive(helloOk(resumedHello.msgId));
      await pump();
      expect(
        client.attempts,
        1,
        reason:
            'a welcome is NOT a stable link: the counter resets only '
            'after the stable window (see the backoff tests below)',
      );
      expect(client.isReady, isTrue);
      await sub.cancel();
      await client.stop();
      client.dispose();
    },
  );

  test('dial failure retries with backoff (server down)', () async {
    final transport = FakeTransport()..failNextDial = true;
    final timers = FakeTimers();
    final logs = <String>[];
    final client = ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: transport,
      ticketProvider: () async => 't',
      deviceId: 'macbook',
      backoff: (attempt) => const Duration(seconds: 1),
      timers: timers,
      onLog: logs.add,
    );
    await client.start();
    await pump();
    expect(logs.join(' '), contains('dial failed'));
    expect(client.state, ConnectorLinkState.disconnected);
    expect(client.attempts, 1);
    timers.fireDelayed();
    await pump();
    expect(client.attempts, 2);
    await client.stop();
    client.dispose();
  });

  test('ticket provider failure also retries', () async {
    var calls = 0;
    final timers = FakeTimers();
    final client = ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: FakeTransport(),
      ticketProvider: () async {
        calls++;
        throw StateError('401');
      },
      deviceId: 'macbook',
      backoff: (attempt) => const Duration(seconds: 1),
      timers: timers,
    );
    await client.start();
    await pump();
    expect(calls, 1);
    expect(client.attempts, 1);
    timers.fireDelayed();
    await pump();
    expect(calls, 2);
    await client.stop();
    client.dispose();
  });

  test('handshake timeout drops the silent socket and retries', () async {
    final transport = FakeTransport();
    final socket = FakeSocket();
    transport.next = socket;
    final timers = FakeTimers();
    final client = ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: transport,
      ticketProvider: () async => 't',
      deviceId: 'macbook',
      handshakeTimeout: const Duration(seconds: 10),
      backoff: (attempt) => const Duration(seconds: 1),
      timers: timers,
    );
    await client.start();
    await pump();
    expect(client.state, ConnectorLinkState.handshaking);
    timers.fireDelayed();
    await pump();
    expect(socket.closed, isTrue, reason: 'silent server socket dropped');
    expect(client.attempts, 1);
    await client.stop();
    client.dispose();
  });

  test(
    'send works when ready and throws ConnectorOfflineException otherwise',
    () async {
      final transport = FakeTransport();
      final socket = FakeSocket();
      transport.next = socket;
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 't',
        deviceId: 'macbook',
        timers: FakeTimers(),
      );
      final mail = NetworkEnvelope(
        kind: NetworkEnvelopeKind.mail,
        msgId: 'm-1',
        network: 'n',
        channel: 'c',
        from: 'a',
        to: 'b',
        ts: '2026-11-12T10:00:00.000Z',
        ciphertext: 'c',
      );
      await client.start();
      await pump();
      expect(
        () => client.send(mail),
        throwsA(isA<ConnectorOfflineException>()),
      );
      socket.receive(helloOk(socket.sent.single.msgId));
      await pump();
      await client.send(mail);
      expect(socket.sent.last.msgId, 'm-1');
      await client.stop();
      expect(
        () => client.send(mail),
        throwsA(isA<ConnectorOfflineException>()),
      );
      client.dispose();
    },
  );

  test(
    'acknowledge: refId ack written when ready, deferred when offline',
    () async {
      final transport = FakeTransport();
      final socket = FakeSocket();
      transport.next = socket;
      final logs = <String>[];
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 't',
        deviceId: 'macbook',
        timers: FakeTimers(),
        onLog: logs.add,
      );
      client.acknowledge('m-early');
      expect(logs.join(' '), contains('ack deferred'));
      await client.start();
      await pump();
      socket.receive(helloOk(socket.sent.single.msgId));
      await pump();
      client.acknowledge('m-1');
      await pump();
      final ack = socket.sent.lastWhere(
        (frame) => frame.kind == NetworkEnvelopeKind.ack,
      );
      expect(ack.refId, 'm-1');
      expect(ack.isValid, isTrue);
      await client.stop();
      client.dispose();
    },
  );

  test('stop is clean: no reconnect fires afterwards', () async {
    final transport = FakeTransport();
    final socket = FakeSocket();
    transport.next = socket;
    final timers = FakeTimers();
    final client = ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: transport,
      ticketProvider: () async => 't',
      deviceId: 'macbook',
      timers: timers,
    );
    await client.start();
    await pump();
    socket.receive(helloOk(socket.sent.single.msgId));
    await pump();
    await client.stop();
    expect(client.state, ConnectorLinkState.disconnected);
    expect(timers.periodicTimers.every((timer) => timer.cancelled), isTrue);
    expect(timers.delayedTimers.every((timer) => timer.cancelled), isTrue);
    final dialsBefore = transport.dials.length;
    timers.fireDelayed();
    timers.firePings(2);
    await pump();
    expect(
      transport.dials.length,
      dialsBefore,
      reason: 'stopped stays stopped',
    );
  });

  test(
    'second dial displaces the first socket (AC1 server behavior)',
    () async {
      final transport = FakeTransport();
      final first = FakeSocket();
      transport.next = first;
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: () async => 't',
        deviceId: 'macbook',
        timers: FakeTimers(),
      );
      await client.start();
      await pump();
      first.receive(helloOk(first.sent.single.msgId));
      await pump();
      // The fake server closes the old socket when a new dial displaces it —
      // the client sees exactly a dropped link and reconnects.
      first.drop();
      await pump();
      expect(client.state, ConnectorLinkState.disconnected);
      await client.stop();
      client.dispose();
    },
  );
  group('reconnect backoff hardening (eviction-storm decay)', () {
    /// A client whose link state is driven on a virtual clock.
    ({ConnectorUpstreamClient client, FakeSocket socket}) connect(
      FakeTransport transport,
      FakeConnectorTimers timers, {
      required Duration stableWindow,
      double Function()? jitter,
      Future<String> Function()? tickets,
      FakeSocket? socket,
      void Function(String)? onLog,
    }) {
      final live = socket ?? FakeSocket();
      transport.next = live;
      final client = ConnectorUpstreamClient(
        url: Uri.parse('wss://network.fa1.dev/ws'),
        transport: transport,
        ticketProvider: tickets ?? () async => 't',
        deviceId: 'macbook',
        stableWindow: stableWindow,
        jitterFraction: jitter,
        clock: timers.clock,
        timers: timers,
        onLog: onLog,
      );
      return (client: client, socket: live);
    }

    Future<void> stopAndDispose(ConnectorUpstreamClient client) async {
      await client.stop();
      client.dispose();
    }

    Future<void> welcome(
      ConnectorUpstreamClient client,
      FakeSocket socket,
    ) async {
      await client.start();
      await pump();
      socket.receive(helloOk(socket.sent.single.msgId));
      await pump();
      expect(client.isReady, isTrue);
    }

    /// Arms the next socket so the reconnect succeeds, fires the pending
    /// reconnect timer, answers its hello, and returns the NEW live socket.
    Future<FakeSocket> reconnect(
      FakeTransport transport,
      FakeConnectorTimers timers,
      ConnectorUpstreamClient client, {
      FakeSocket? socket,
    }) async {
      final next = socket ?? FakeSocket();
      transport.next = next;
      await timers.elapse(timers.pendingDelayed.single.delay);
      await pump();
      expect(next.sent.single.kind, NetworkEnvelopeKind.hello);
      next.receive(helloOk(next.sent.single.msgId));
      await pump();
      expect(client.isReady, isTrue);
      return next;
    }

    test('a short-lived link keeps the attempt counter: 1s, 2s, 4s … 30s '
        'with jitter; only a stable link resets it', () async {
      final transport = FakeTransport();
      final clock = FakeConnectorClock();
      final timers = FakeConnectorTimers(clock);
      final first = connect(
        transport,
        timers,
        stableWindow: const Duration(seconds: 30),
        jitter: () => 1, // nominal ladder, no shrink
      );
      await welcome(first.client, first.socket);

      // Evicted after 5 s (well inside the stable window).
      await timers.elapse(const Duration(seconds: 5));
      first.socket.drop();
      await pump();
      expect(first.client.attempts, 1);
      expect(timers.pendingDelayed.single.delay, const Duration(seconds: 1));
      await reconnect(transport, timers, first.client);
      expect(first.client.attempts, 1, reason: 'welcome keeps the counter');

      var live = transport.lastSocket!;
      for (final expected in const [
        Duration(seconds: 2),
        Duration(seconds: 4),
        Duration(seconds: 8),
        Duration(seconds: 16),
        Duration(seconds: 30),
        Duration(seconds: 30),
      ]) {
        await timers.elapse(const Duration(seconds: 5));
        live.drop();
        await pump();
        expect(timers.pendingDelayed.single.delay, expected);
        await reconnect(transport, timers, first.client);
        live = transport.lastSocket!;
      }
      expect(first.client.attempts, 7);

      // Stable for the whole window → counter (and ladder) reset.
      await timers.elapse(const Duration(seconds: 30));
      expect(first.client.attempts, 0);
      live.drop();
      await pump();
      expect(timers.pendingDelayed.single.delay, const Duration(seconds: 1));
      await first.client.stop();
      first.client.dispose();
    });

    test(
      'jitter keeps the delay inside [50 %, 100 %) of the ladder step',
      () async {
        for (final (jitter, expected) in const [
          (0.0, Duration(milliseconds: 500)),
          (0.5, Duration(milliseconds: 750)),
          (1.0, Duration(seconds: 1)),
        ]) {
          final transport = FakeTransport()..failNextDial = true;
          final timers = FakeConnectorTimers(FakeConnectorClock());
          final client = ConnectorUpstreamClient(
            url: Uri.parse('wss://network.fa1.dev/ws'),
            transport: transport,
            ticketProvider: () async => 't',
            deviceId: 'macbook',
            jitterFraction: () => jitter,
            clock: timers.clock,
            timers: timers,
          );
          await client.start();
          await pump();
          expect(client.attempts, 1);
          expect(timers.pendingDelayed.single.delay, expected);
          await client.stop();
          client.dispose();
        }
      },
    );

    test('a throttled ticket mint (429) counts as an attempt and honours '
        'Retry-After over the ladder', () async {
      final transport = FakeTransport();
      final timers = FakeConnectorTimers(FakeConnectorClock());
      final throttled = connect(
        transport,
        timers,
        stableWindow: const Duration(seconds: 30),
        jitter: () => 1,
        tickets: () async => throw const DeviceEnrollmentThrottledException(
          'too many ticket requests',
          statusCode: 429,
          retryAfter: Duration(seconds: 12),
        ),
      );
      await throttled.client.start();
      await pump();
      expect(throttled.client.attempts, 1);
      expect(
        timers.pendingDelayed.single.delay,
        const Duration(seconds: 12),
        reason: 'Retry-After beats the 1 s ladder step',
      );
      await stopAndDispose(throttled.client);

      // Without a hint the jittered ladder applies (4 s at attempt 3).
      final ladder = connect(
        transport,
        timers,
        stableWindow: const Duration(seconds: 30),
        jitter: () => 1,
        tickets: () async => throw StateError('x'),
      );
      await ladder.client.start();
      await pump();
      await timers.elapse(const Duration(seconds: 1));
      await timers.elapse(const Duration(seconds: 2));
      expect(ladder.client.attempts, 3);
      expect(timers.pendingDelayed.single.delay, const Duration(seconds: 4));
      await ladder.client.stop();
      ladder.client.dispose();
    });

    test(
      'a throttled upgrade (429 on /ws) retries after Retry-After',
      () async {
        final transport = FakeTransport()
          ..failNextDial = true
          ..failNextDialWith = const ConnectorUpgradeThrottledException(
            statusCode: 429,
          );
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final logs = <String>[];
        final client = ConnectorUpstreamClient(
          url: Uri.parse('wss://network.fa1.dev/ws'),
          transport: transport,
          ticketProvider: () async => 't',
          deviceId: 'macbook',
          jitterFraction: () => 0.5,
          clock: timers.clock,
          timers: timers,
          onLog: logs.add,
        );
        await client.start();
        await pump();
        expect(client.attempts, 1);
        expect(
          timers.pendingDelayed.single.delay,
          const Duration(milliseconds: 750),
          reason: 'no Retry-After → jittered ladder step',
        );
        expect(logs.join(' '), contains('throttled'));
        await client.stop();
        client.dispose();
      },
    );

    group('duplicate device connection (close code 4001)', () {
      const stable = Duration(seconds: 30);

      test('a drop with 4001 waits 5 s: no dial before the floor, the dial '
          'lands on the 5 s mark', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final logs = <String>[];
        final link = connect(
          transport,
          timers,
          stableWindow: stable,
          jitter: () => 1,
          socket: FakeCloseCodeSocket(duplicateDialCloseCode),
          onLog: logs.add,
        );
        await welcome(link.client, link.socket);
        final dialsBefore = transport.dials.length;

        link.socket.drop();
        await pump();
        expect(link.client.attempts, 1);
        expect(
          timers.pendingDelayed.single.delay,
          duplicateDialBackoff,
          reason: 'max(ladder 1 s, floor 5 s): 4001 is not the ladder',
        );
        expect(
          logs.join(' '),
          contains(
            'duplicate device connection (4001): the established socket '
            'keeps the device; retry in ≥5 s',
          ),
        );

        await timers.elapse(
          duplicateDialBackoff - const Duration(milliseconds: 1),
        );
        expect(
          transport.dials,
          hasLength(dialsBefore),
          reason: 'no dial a millisecond before the floor',
        );

        transport.next = FakeSocket();
        await timers.elapse(const Duration(milliseconds: 1));
        await pump();
        expect(transport.dials, hasLength(dialsBefore + 1));
        expect(
          transport.lastSocket!.sent.single.kind,
          NetworkEnvelopeKind.hello,
        );
        await stopAndDispose(link.client);
      });

      test('every further 4001 waits ≥ 5 s again — the ladder keeps climbing '
          'behind the floor (a short-lived link never resets it)', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final link = connect(
          transport,
          timers,
          stableWindow: stable,
          jitter: () => 0, // smallest jitter: steps 0.5, 1, 2, 4, 8 s
          socket: FakeCloseCodeSocket(duplicateDialCloseCode),
        );
        await welcome(link.client, link.socket);
        var live = link.socket;

        // Attempts 1–4: the jittered ladder stays under the 5 s floor.
        for (var attempt = 1; attempt <= 4; attempt++) {
          live.drop();
          await pump();
          expect(link.client.attempts, attempt);
          expect(timers.pendingDelayed.single.delay, duplicateDialBackoff);
          live = await reconnect(
            transport,
            timers,
            link.client,
            socket: FakeCloseCodeSocket(duplicateDialCloseCode),
          );
        }
        // Attempt 5: the ladder (8 s) outgrows the floor → max(ladder, 5 s).
        live.drop();
        await pump();
        expect(timers.pendingDelayed.single.delay, const Duration(seconds: 8));
        live = await reconnect(
          transport,
          timers,
          link.client,
          socket: FakeCloseCodeSocket(duplicateDialCloseCode),
        );

        // A stable link resets the ladder; the floor still holds for the
        // next 4001.
        await timers.elapse(stable);
        expect(link.client.attempts, 0);
        live.drop();
        await pump();
        expect(link.client.attempts, 1);
        expect(timers.pendingDelayed.single.delay, duplicateDialBackoff);
        await stopAndDispose(link.client);
      });

      test(
        "control: a code-less close (or dart:io's 1005 'no status') keeps "
        'the plain ladder — the 1 s first step — so the two paths differ',
        () async {
          for (final socket in [FakeSocket(), FakeCloseCodeSocket(1005)]) {
            final transport = FakeTransport();
            final timers = FakeConnectorTimers(FakeConnectorClock());
            final logs = <String>[];
            final link = connect(
              transport,
              timers,
              stableWindow: stable,
              jitter: () => 1,
              socket: socket,
              onLog: logs.add,
            );
            await welcome(link.client, link.socket);
            link.socket.drop();
            await pump();
            expect(link.client.attempts, 1);
            expect(
              timers.pendingDelayed.single.delay,
              const Duration(seconds: 1),
            );
            expect(logs.join(' '), contains('link lost'));
            expect(
              logs.join(' '),
              isNot(contains('duplicate device connection')),
            );
            await stopAndDispose(link.client);
          }
        },
      );

      test(
        'a 4001 before hello_ok (the duplicate dial is closed mid-handshake) '
        'waits 5 s too',
        () async {
          final transport = FakeTransport();
          final timers = FakeConnectorTimers(FakeConnectorClock());
          final logs = <String>[];
          final link = connect(
            transport,
            timers,
            stableWindow: stable,
            jitter: () => 1,
            socket: FakeCloseCodeSocket(duplicateDialCloseCode),
            onLog: logs.add,
          );
          await link.client.start();
          await pump();
          expect(link.client.state, ConnectorLinkState.handshaking);

          link.socket.drop();
          await pump();
          expect(link.client.state, ConnectorLinkState.disconnected);
          expect(link.client.attempts, 1);
          expect(
            timers.pendingDelayed.single.delay,
            duplicateDialBackoff,
            reason: 'not the 1 s ladder step',
          );
          expect(
            logs.join(' '),
            contains('duplicate device connection (4001)'),
          );
          expect(link.socket.closed, isTrue);
          await stopAndDispose(link.client);
        },
      );
    });

    group('device identity conflict (4001 streak → diagnosis)', () {
      const stable = Duration(seconds: 30);
      const summaryStart =
          'device identity conflict: another machine holds '
          'device macbook';

      /// One dial the relay refuses with 4001 before hello_ok — the
      /// incident shape (dial → hello → close), one streak step. Fires the
      /// pending reconnect timer exactly when it is due (never past the
      /// 10 s handshake timeout), then drops the fresh socket.
      Future<void> refuseDial(
        FakeTransport transport,
        FakeConnectorTimers timers,
        ConnectorUpstreamClient client,
      ) async {
        transport.next = FakeCloseCodeSocket(duplicateDialCloseCode);
        final reconnect = timers.pendingDelayed.single;
        await timers.elapse(reconnect.due.difference(timers.clock.now()));
        await pump();
        expect(client.state, ConnectorLinkState.handshaking);
        transport.lastSocket!.drop();
        await pump();
        expect(client.state, ConnectorLinkState.disconnected);
      }

      /// A client whose first dial is refused with 4001 too (jitter 0: the
      /// smallest ladder — 0.5, 1, 2, 4, 8, 15, 15 … s — so the conflict
      /// floor decides every delay up to the 60 s cap).
      Future<
        ({ConnectorUpstreamClient client, FakeSocket socket, List<String> logs})
      >
      refused(FakeTransport transport, FakeConnectorTimers timers) async {
        final logs = <String>[];
        final link = connect(
          transport,
          timers,
          stableWindow: stable,
          jitter: () => 0,
          socket: FakeCloseCodeSocket(duplicateDialCloseCode),
          onLog: logs.add,
        );
        await link.client.start();
        await pump();
        expect(link.client.state, ConnectorLinkState.handshaking);
        link.socket.drop();
        await pump();
        return (client: link.client, socket: link.socket, logs: logs);
      }

      Iterable<String> summaries(List<String> logs) =>
          logs.where((line) => line.startsWith('device identity conflict'));

      test('identityConflictBackoff: 0 below the diagnosis, then 5 → 10 → '
          '20 → 40 → 60 s cap; one escalation per step', () {
        expect(identityConflictBackoff(0), Duration.zero);
        expect(
          identityConflictBackoff(duplicateDialConflictStreak - 1),
          Duration.zero,
        );
        expect(identityConflictBackoff(4), const Duration(seconds: 5));
        expect(identityConflictBackoff(5), const Duration(seconds: 10));
        expect(identityConflictBackoff(6), const Duration(seconds: 20));
        expect(identityConflictBackoff(7), const Duration(seconds: 40));
        expect(identityConflictBackoff(8), const Duration(seconds: 60));
        expect(identityConflictBackoff(400), const Duration(seconds: 60));
        final fourth = ConnectorIdentityConflict(
          deviceId: 'macbook',
          streak: 4,
          since: DateTime.utc(2026, 12, 3),
        );
        final ninth = ConnectorIdentityConflict(
          deviceId: 'macbook',
          streak: 9,
          since: DateTime.utc(2026, 12, 3),
        );
        expect(fourth.escalatesOver(null), isTrue);
        expect(fourth.escalatesOver(fourth), isFalse);
        expect(ninth.escalatesOver(fourth), isTrue);
        expect(
          ConnectorIdentityConflict(
            deviceId: 'macbook',
            streak: 10,
            since: DateTime.utc(2026, 12, 3),
          ).escalatesOver(ninth),
          isFalse,
          reason: 'the cap holds: no line per dial once the delay is 60 s',
        );
      });

      test('four 4001 within 60 s diagnose the conflict (deviceId, streak, '
          'since) and log ONE summary line at the escalation', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final run = await refused(transport, timers);
        expect(run.client.duplicateDialStreak, 1);
        expect(run.client.identityConflict, isNull);

        await refuseDial(transport, timers, run.client);
        await refuseDial(transport, timers, run.client);
        await refuseDial(transport, timers, run.client);
        expect(run.client.duplicateDialStreak, 4);
        expect(
          run.logs.where(
            (line) => line.contains(
              'duplicate device '
              'connection (4001)',
            ),
          ),
          hasLength(3),
          reason: 'the per-dial line covers the three undiagnosed closes',
        );
        final conflict = run.client.identityConflict;
        expect(conflict, isNotNull);
        expect(conflict!.deviceId, 'macbook');
        expect(conflict.streak, 4);
        expect(conflict.since, DateTime.utc(2026, 11, 24, 12));
        expect(
          summaries(run.logs).single,
          '$summaryStart (4 consecutive 4001 since '
          '2026-11-24T12:00:00.000Z) — on the machine that must NOT keep '
          'this identity run: fa network logout && fa network login',
        );
        expect(
          conflict.summary,
          summaries(run.logs).single,
          reason: 'healthz/status print exactly the logged sentence',
        );
        expect(
          timers.pendingDelayed.single.delay,
          const Duration(seconds: 5),
          reason: 'max(ladder 8 s × 0.5 = 4 s, conflict step 5 s)',
        );
        expect(
          run.client.identityConflict!.backoff,
          const Duration(seconds: 5),
        );
        await stopAndDispose(run.client);
      });

      test('while diagnosed the retry floor climbs 5 → 10 → 20 → 40 → 60 s '
          'cap with ONE line per escalation (never per dial)', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final run = await refused(transport, timers);
        for (var i = 0; i < 3; i++) {
          await refuseDial(transport, timers, run.client);
        }
        expect(summaries(run.logs), hasLength(1));

        // Streaks 5–8: one escalation each; 9 and 10 stay at the cap.
        const expected = [
          Duration(seconds: 10),
          Duration(seconds: 20),
          Duration(seconds: 40),
          Duration(seconds: 60),
          Duration(seconds: 60),
          Duration(seconds: 60),
        ];
        var streak = 4;
        for (final delay in expected) {
          await refuseDial(transport, timers, run.client);
          streak++;
          expect(run.client.duplicateDialStreak, streak);
          expect(timers.pendingDelayed.single.delay, delay);
          expect(run.client.identityConflict!.backoff, delay);
        }
        final lines = summaries(run.logs).toList();
        expect(lines, hasLength(5));
        for (var n = 4; n <= 8; n++) {
          expect(lines[n - 4], contains('($n consecutive 4001 since'));
        }
        expect(
          transport.dials,
          hasLength(10),
          reason: 'every dial still happens — paced, not given up',
        );
        await stopAndDispose(run.client);
      });

      test('a hello_ok clears the diagnosis and the streak: the next 4001 '
          'is a fresh streak with the plain 5 s floor', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final run = await refused(transport, timers);
        for (var i = 0; i < 3; i++) {
          await refuseDial(transport, timers, run.client);
        }
        expect(run.client.identityConflict, isNotNull);

        final live = await reconnect(transport, timers, run.client);
        expect(run.client.identityConflict, isNull);
        expect(run.client.duplicateDialStreak, 0);
        expect(summaries(run.logs), hasLength(1));

        live.drop(); // a plain close, not a 4001
        await pump();
        expect(run.client.duplicateDialStreak, 0);
        expect(run.client.identityConflict, isNull);
        expect(
          timers.pendingDelayed.single.delay,
          const Duration(seconds: 8),
          reason:
              'the ordinary ladder again (attempt 5: 16 s × 0.5) — the '
              'floor and the diagnosis left with the streak',
        );
        await stopAndDispose(run.client);
      });

      test('a non-4001 close ends the streak: 3 × 4001, one plain close, '
          '3 × 4001 again → still no diagnosis', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final run = await refused(transport, timers);
        await refuseDial(transport, timers, run.client);
        await refuseDial(transport, timers, run.client);
        expect(run.client.duplicateDialStreak, 3);

        transport.next = FakeCloseCodeSocket(1005); // dart:io's "no status"
        await timers.elapse(timers.pendingDelayed.single.delay);
        await pump();
        transport.lastSocket!.drop();
        await pump();
        expect(run.client.duplicateDialStreak, 0);
        expect(run.client.identityConflict, isNull);
        expect(
          timers.pendingDelayed.single.delay,
          const Duration(seconds: 4),
          reason: 'plain ladder: attempt 4 (8 s × 0.5), no 4001 floor',
        );

        for (var i = 0; i < 3; i++) {
          await refuseDial(transport, timers, run.client);
        }
        expect(run.client.duplicateDialStreak, 3);
        expect(run.client.identityConflict, isNull);
        await stopAndDispose(run.client);
      });

      test("the 60 s window: a 4001 more than a minute after the streak's "
          'first starts a NEW streak — spread-out closes are swept zombies, '
          'and dial failures in between never count', () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        final run = await refused(transport, timers);

        // 61 s of unreachable relay: every dial fails before any socket
        // exists (no close → no streak step, no reset either).
        transport.next = null;
        await timers.elapse(const Duration(seconds: 61));
        await pump();
        expect(run.client.duplicateDialStreak, 1);
        expect(transport.dials.length, greaterThan(3));
        await refuseDial(transport, timers, run.client);
        expect(
          run.client.duplicateDialStreak,
          1,
          reason: 'the 4001 at +65 s opens a new streak',
        );
        expect(run.client.identityConflict, isNull);
        for (var i = 0; i < 2; i++) {
          await refuseDial(transport, timers, run.client);
        }
        expect(run.client.identityConflict, isNull);
        await refuseDial(transport, timers, run.client);
        final conflict = run.client.identityConflict!;
        expect(conflict.streak, 4);
        expect(conflict.since, DateTime.utc(2026, 11, 24, 12, 1, 5));
        expect(
          summaries(run.logs).single,
          contains('(4 consecutive 4001 since 2026-11-24T12:01:05.000Z)'),
        );
        await stopAndDispose(run.client);
      });

      test('Retry-After stays a floor while diagnosed (a throttled ticket '
          "mint waits the server's hint over the conflict step)", () async {
        final transport = FakeTransport();
        final timers = FakeConnectorTimers(FakeConnectorClock());
        var throttled = false;
        final logs = <String>[];
        final link = connect(
          transport,
          timers,
          stableWindow: stable,
          jitter: () => 0,
          tickets: () async {
            if (throttled) {
              throw const DeviceEnrollmentThrottledException(
                'throttled',
                statusCode: 429,
                retryAfter: Duration(seconds: 120),
              );
            }
            return 't';
          },
          socket: FakeCloseCodeSocket(duplicateDialCloseCode),
          onLog: logs.add,
        );
        await link.client.start();
        await pump();
        link.socket.drop();
        await pump();
        for (var i = 0; i < 3; i++) {
          await refuseDial(transport, timers, link.client);
        }
        expect(link.client.identityConflict, isNotNull);

        throttled = true;
        await timers.elapse(timers.pendingDelayed.single.delay);
        await pump();
        expect(
          timers.pendingDelayed.single.delay,
          const Duration(seconds: 120),
        );
        expect(logs.join(' '), contains('ticket provider failed (throttled)'));
        await stopAndDispose(link.client);
      });
    });
  });

  group('[dm-trace] link + frame lines (docs/dm-tracing.md)', () {
    late FakeConnectorClock clock;
    late FakeConnectorTimers timers;
    late List<String> logs;

    setUp(() {
      clock = FakeConnectorClock();
      timers = FakeConnectorTimers(clock);
      logs = <String>[];
    });

    ConnectorUpstreamClient build(
      FakeTransport transport, {
      String? dialReason,
      String? traceSide,
    }) => ConnectorUpstreamClient(
      url: Uri.parse('wss://network.fa1.dev/ws'),
      transport: transport,
      ticketProvider: () async => 't-1',
      deviceId: 'macbook',
      deviceToken: 'tok-1',
      backoff: (attempt) => const Duration(seconds: 4),
      jitterFraction: () => 0.0,
      clock: clock,
      timers: timers,
      dialReason: dialReason,
      traceSide: traceSide,
      onLog: logs.add,
    );

    /// Dials, answers the hello, returns the live socket.
    Future<FakeSocket> connect(
      FakeTransport transport,
      ConnectorUpstreamClient client, {
      FakeSocket? socket,
    }) async {
      final live = socket ?? FakeSocket();
      transport.next = live;
      await client.start();
      await pump();
      live.receive(helloOk(live.sent.single.msgId));
      await pump();
      return live;
    }

    NetworkEnvelope mail(String id) => NetworkEnvelope(
      kind: NetworkEnvelopeKind.mail,
      msgId: id,
      network: 'net-personal',
      channel: 'dm:user:u-1:beta@dev-1',
      from: 'beta@dev-1',
      to: 'user:u-1',
      ts: '2026-11-24T12:00:00.000Z',
      ciphertext: 'c-$id',
    );

    Iterable<String> hop(String name, [String? msgId]) => logs.where(
      (line) =>
          line.contains('hop=$name ') &&
          (msgId == null || line.contains('msgId=$msgId ')),
    );

    test('upstream_open carries the hello size and the ladder position; '
        'frame_tx names mail (bytes, linkAgeMs) and the ack (ref); ack_rx '
        'carries the RTT', () async {
      final transport = FakeTransport();
      final client = build(transport);
      await connect(transport, client);
      final socket = transport.lastSocket!;

      final hello = socket.sent.single;
      final helloBytes = utf8.encode(jsonEncode(hello.toJson())).length;
      final open = hop('upstream_open').single;
      expect(
        open,
        startsWith('[dm-trace] 2026-11-24T12:00:00.000Z hop=upstream_open '),
      );
      expect(open, contains('side=daemon'));
      expect(open, contains('attempt=0'));
      expect(open, contains('afterMs=0'));
      expect(open, contains('helloBytes=$helloBytes'));
      expect(open, isNot(contains('backoffMs=')));
      expect(open, isNot(contains('reason=')));
      // The hello itself was traced at write time — the relay's read-limit
      // post-mortem needs the size even when the handshake never completes.
      final helloTx = hop('frame_tx', hello.msgId).single;
      expect(helloTx, contains('kind=hello'));
      expect(helloTx, contains('bytes=$helloBytes'));
      expect(helloTx, isNot(contains('linkAgeMs=')));

      await timers.elapse(const Duration(milliseconds: 120));
      await client.send(mail('m-1'));
      final tx = hop('frame_tx', 'm-1').single;
      expect(tx, contains('side=daemon'));
      expect(tx, contains('kind=mail'));
      expect(
        tx,
        contains(
          'bytes=${utf8.encode(jsonEncode(socket.sent.last.toJson())).length}',
        ),
      );
      expect(tx, contains('linkAgeMs=120'));
      expect(tx, isNot(contains('ref=')));
      expect(tx, isNot(contains('c-m-1')), reason: 'never the payload');

      client.acknowledge('dm-in-1');
      await pump();
      final ackFrame = socket.sent.last;
      expect(ackFrame.kind, NetworkEnvelopeKind.ack);
      final ackTx = hop('frame_tx', ackFrame.msgId).single;
      expect(ackTx, contains('kind=ack'));
      expect(ackTx, contains('ref=dm-in-1'));

      // The relay acks m-1 7 ms after it left.
      await timers.elapse(const Duration(milliseconds: 7));
      socket.receive(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.ack,
          msgId: 'relay-ack-1',
          refId: 'm-1',
          ts: '2026-11-24T12:00:00.000Z',
        ),
      );
      await pump();
      expect(hop('ack_rx', 'm-1').single, contains('rttMs=7'));
      expect(hop('ack_rx', 'relay-ack-1'), isEmpty);

      await client.stop();
      client.dispose();
      final stop = hop('upstream_close').single;
      expect(stop, contains('who=client'));
      expect(stop, contains('reason=stop'));
      expect(stop, contains('durationMs=127'));
    });

    test('a first presence frame per link is traced with its session count; '
        'the heartbeat repeat is silent', () async {
      final transport = FakeTransport();
      final client = build(transport);
      await connect(transport, client);
      NetworkEnvelope presence(String id, int sessions) => NetworkEnvelope(
        kind: NetworkEnvelopeKind.presence,
        msgId: id,
        ts: '2026-11-24T12:00:00.000Z',
        payload: {
          'machine': 'online',
          'sessions': [
            for (var i = 0; i < sessions; i++) {'id': 's-$i'},
          ],
        },
      );
      await client.send(presence('p-1', 12));
      await client.send(presence('p-2', 12));
      final presenceLines = logs.where(
        (line) =>
            line.contains('hop=frame_tx ') && line.contains('kind=presence'),
      );
      expect(presenceLines, hasLength(1));
      expect(presenceLines.single, contains('msgId=p-1'));
      expect(presenceLines.single, contains('sessions=12'));
      expect(presenceLines.single, contains(RegExp(r'bytes=\d+')));
      // Non-DM control frames stay out of the trace.
      await client.send(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.ping,
          msgId: 'ping-1',
          ts: '2026-11-24T12:00:00.000Z',
        ),
      );
      expect(hop('frame_tx', 'ping-1'), isEmpty);
      await client.stop();
      client.dispose();
    });

    test(
      'server drop: upstream_close who=server with the close code + reason '
      'text and durationMs; the reopen names attempt/afterMs/backoffMs',
      () async {
        final transport = FakeTransport();
        final client = build(transport);
        final socket = FakeCloseCodeSocket(
          duplicateDialCloseCode,
          'duplicate device connection',
        );
        await connect(transport, client, socket: socket);
        await timers.elapse(const Duration(seconds: 30));
        socket.drop();
        await pump();
        final close = hop('upstream_close').single;
        expect(close, contains('who=server'));
        expect(close, contains('code=$duplicateDialCloseCode'));
        expect(
          close,
          contains('reason=duplicate_device_connection'),
          reason: "the peer's close reason text, whitespace-flattened",
        );
        expect(close, contains('durationMs=300'));

        // The duplicate-dial floor (5 s) beats the 2 s ladder step.
        transport.next = FakeSocket();
        await timers.elapse(const Duration(seconds: 5));
        await pump();
        final resumed = transport.lastSocket!;
        final hello = resumed.sent.firstWhere(
          (frame) => frame.kind == NetworkEnvelopeKind.hello,
        );
        resumed.receive(helloOk(hello.msgId));
        await pump();
        final reopen = hop('upstream_open').last;
        expect(reopen, contains('attempt=1'));
        expect(reopen, contains('afterMs=500'));
        expect(reopen, contains('backoffMs=500'));
        expect(hop('upstream_open'), hasLength(2));
        await client.stop();
        client.dispose();
      },
    );

    test('the relay closing under our hello is who=server handshake_dropped; '
        'a one-shot roster read names its link reason=one_shot_fallback and '
        'its side', () async {
      final transport = FakeTransport();
      final client = build(
        transport,
        dialReason: 'one_shot_fallback',
        traceSide: 'cli',
      );
      final socket = FakeCloseCodeSocket(1009, 'message too big');
      transport.next = socket;
      await client.start();
      await pump();
      expect(socket.sent.single.kind, NetworkEnvelopeKind.hello);
      socket.drop();
      await pump();
      final close = hop('upstream_close').single;
      expect(close, contains('who=server'));
      expect(close, contains('reason=message_too_big'));
      expect(close, contains('code=1009'));
      expect(close, isNot(contains('durationMs=')));
      expect(hop('upstream_open'), isEmpty, reason: 'never connected');

      // The retry (the 4 s ladder step, zero jitter) reconnects and names
      // the throwaway link.
      transport.next = FakeSocket();
      await timers.elapse(const Duration(seconds: 4));
      await pump();
      final resumed = transport.lastSocket!;
      final hello = resumed.sent.single;
      resumed.receive(helloOk(hello.msgId));
      await pump();
      final open = hop('upstream_open').single;
      expect(open, contains('reason=one_shot_fallback'));
      expect(open, contains('side=cli'));
      expect(open, contains('attempt=1'));
      expect(open, contains('backoffMs=200'));
      expect(open, contains('afterMs=4000'));
      await client.stop();
      client.dispose();
      expect(hop('upstream_close').last, contains('side=cli'));
    });
  });
}
