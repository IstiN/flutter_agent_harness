// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The CLI session's half of `[dm-trace]` (docs/dm-tracing.md): the idle
/// inbox probe names a pending network DM (`inbox_pickup`), the drain into
/// the run names it again (`run_deliver`), and a network DM reply names the
/// id the connector minted (`send_rpc`) — all `side=cli` lines in fa.log,
/// keyed by the wire msgId the relay and the daemon log already carry.
@TestOn('vm')
library;

import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// A presence that answers DM replies like the daemon client does: the
/// connector mints the msgId, the session only sees it come back.
final class _FakePresence
    implements CliNetworkPresence, CliNetworkDmReplySender {
  final replies = <(String address, String text)>[];

  @override
  Future<String> sendNetworkDmReply({
    required String address,
    required String text,
  }) async {
    replies.add((address, text));
    return 'reply-cli-1';
  }

  @override
  Future<void> startSession(CliNetworkSession session) async {}

  @override
  void setBusy(bool busy) {}

  @override
  Future<void> stop() async {}
}

/// Async-condition wait (the inbox-wake rig's shape).
Future<void> waitForTrue(Future<bool> Function() condition) async {
  for (var i = 0; i < 5000; i++) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting: async condition');
}

void main() {
  group('networkDmMsgIdOfSender', () {
    final pubkey = base64Encode(List<int>.filled(32, 7));
    String route({String? replyTo}) => DeviceDmReplyRoute(
      network: 'net-personal',
      channel: 'dm:user:u-1:main@dev-1',
      replyRecipient: 'user:u-1',
      agentAddress: 'main@dev-1',
      sessionId: 'sess-1',
      senderPubkey: pubkey,
      threaded: true,
      replyTo: replyTo,
    ).toAddress();

    test('the wire msgId rides the opaque reply route (replyTo)', () {
      expect(networkDmMsgIdOfSender(route(replyTo: 'dm-cli-1')), 'dm-cli-1');
      expect(
        networkDmMsgIdOfSender(route()),
        isNull,
        reason: 'a legacy route without replyTo names nothing',
      );
    });

    test('any other sender is not a network DM', () {
      expect(networkDmMsgIdOfSender('peer-session/main'), isNull);
      expect(networkDmMsgIdOfSender(''), isNull);
      expect(
        networkDmMsgIdOfSender('${deviceDmReplyAddressPrefix}not-a-route'),
        isNull,
      );
    });
  });

  group('fa.log hop lines', () {
    late MemoryExecutionEnv env;
    late FakeCliIO io;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      io = FakeCliIO();
    });

    tearDown(() => io.close());

    Future<String> faLog() async =>
        (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ?? '';

    /// Boots a CLI whose presence answers replies with `reply-cli-1`; the
    /// 20 ms inbox tick keeps "mail lands → probe sees it" short.
    Future<(AgentCli, String)> boot(FakeStreamFunction fake) async {
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          homeDir: '/home',
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          networkPresence: _FakePresence(),
          inboxTickInterval: const Duration(milliseconds: 20),
          redactionPipeline: RedactionPipeline(registeredSecrets: const []),
        ),
        io: io,
        streamFunction: fake.call,
      );
      final running = cli.run();
      addTearDown(() async {
        io.sendLine('/exit');
        await running;
      });
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      await waitForTrue(() async => (await repo.list(cwd: '/work')).isNotEmpty);
      return (cli, (await repo.list(cwd: '/work')).first.id);
    }

    test('inbox_pickup once at the idle probe, run_deliver at the drain, both '
        'side=cli with the age since the wire ts', () async {
      final fake = FakeStreamFunction([
        textTurn('woken by the network DM'),
        textTurn('done'),
      ]);
      final (cli, sessionId) = await boot(fake);
      final route = DeviceDmReplyRoute(
        network: 'net-personal',
        channel: 'dm:user:u-1:main@dev-1',
        replyRecipient: 'user:u-1',
        agentAddress: 'main@dev-1',
        sessionId: sessionId,
        senderPubkey: base64Encode(List<int>.filled(32, 7)),
        threaded: true,
        replyTo: 'dm-cli-1',
      ).toAddress();
      // The daemon's dmSink (agent_cli_network.dart) writes exactly this
      // shape: the opaque route as the sender, the wire ts as sentAt.
      await FileMessagingRepository(
        env: env,
        root: '/sessions/--work--/messages',
      ).send(
        AgentMessage(
          id: 'network-dm_s00000000000000000001_dmcli1',
          fromId: route,
          toId: '$sessionId/main',
          text: 'a network DM from the phone',
          sentAt: DateTime.now()
              .subtract(const Duration(seconds: 5))
              .toUtc()
              .toIso8601String(),
          kind: AgentMessageKind.user,
          fromName: 'network DM · user',
        ),
      );

      // The idle probe (the 2 s tick's test seam) sees it: ONE pickup line.
      await cli.inboxWakeTickForTest();
      await waitForTrue(
        () async => (await faLog()).contains('hop=inbox_pickup '),
      );
      // The wake run drains it into the steering flow.
      await waitForTrue(
        () async => (await faLog()).contains('hop=run_deliver '),
      );
      var log = await faLog();
      final pickup = log
          .split('\n')
          .singleWhere((line) => line.contains('hop=inbox_pickup '));
      expect(pickup, matches(RegExp(r' info \[dm-trace\] ')));
      expect(pickup, contains('hop=inbox_pickup msgId=dm-cli-1'));
      expect(pickup, contains('side=cli'));
      expect(pickup, contains('session=${sessionId.substring(0, 8)}'));
      expect(
        pickup,
        contains(RegExp(r'ageMs=[1-9]\d*')),
        reason: 'aged by the 5 s-old wire ts',
      );
      final deliver = log
          .split('\n')
          .singleWhere((line) => line.contains('hop=run_deliver '));
      expect(deliver, contains('msgId=dm-cli-1'));
      expect(deliver, contains('side=cli'));
      expect(deliver, contains(RegExp(r'ageMs=\d+')));

      // Further ticks over the (now drained) mail add nothing.
      await cli.inboxWakeTickForTest();
      await cli.inboxWakeTickForTest();
      log = await faLog();
      expect('inbox_pickup'.allMatches(log).length, 1);
      expect('run_deliver'.allMatches(log).length, 1);
      expect(log, isNot(contains('a network DM from the phone')));
    });

    test(
      'a network DM reply names the connector-minted id (send_rpc)',
      () async {
        final fake = FakeStreamFunction([textTurn('done')]);
        final (cli, sessionId) = await boot(fake);
        final manager = cli.subagentManager;
        final route = DeviceDmReplyRoute(
          network: 'net-personal',
          channel: 'dm:user:u-1:main@dev-1',
          replyRecipient: 'user:u-1',
          agentAddress: 'main@dev-1',
          sessionId: sessionId,
          senderPubkey: base64Encode(List<int>.filled(32, 7)),
          threaded: true,
          replyTo: 'dm-cli-2',
        ).toAddress();
        manager.registerNetworkDmPeer(name: 'network user u-1', address: route);
        await manager.enqueueMessage(
          route,
          SubagentMessage(
            fromId: manager.mailboxOf(manager.selfId),
            text: 'the agent answer',
            sentAt: DateTime.now().toUtc().toIso8601String(),
          ),
        );
        await waitForTrue(
          () async => (await faLog()).contains('hop=send_rpc '),
        );
        final line = (await faLog())
            .split('\n')
            .singleWhere((line) => line.contains('hop=send_rpc '));
        expect(line, contains('hop=send_rpc msgId=reply-cli-1'));
        expect(line, contains('side=cli'));
        expect(line, contains('session=${sessionId.substring(0, 8)}'));
        expect(line, contains(RegExp(r'ms=\d+')));
        expect(line, isNot(contains('the agent answer')));
        expect(line, isNot(contains(route)), reason: 'never the opaque route');
      },
    );
  });
}
