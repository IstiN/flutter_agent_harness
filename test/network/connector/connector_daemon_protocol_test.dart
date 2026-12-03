// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter_agent_harness/src/network/connector/connector_daemon_protocol.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:test/test.dart';

const _conflictSentence =
    'device identity conflict: another machine holds device 750f324b46ea '
    '(4 consecutive 4001 since 2026-12-03T10:00:00.000Z) — on the machine '
    'that must NOT keep this identity run: fa network logout && fa network '
    'login';

void main() {
  group('ConnectorDaemonState optional link/conflict (non-breaking)', () {
    const base = {
      'pid': 1234,
      'port': 49210,
      'token': 'tok-123',
      'deviceId': 'dev-1',
      'baseUrl': 'https://network.fa1.dev',
    };

    test('a file written before the fields existed parses with both null', () {
      final parsed = ConnectorDaemonState.tryFromJson(base);
      expect(parsed, isNotNull);
      expect(parsed!.link, isNull);
      expect(parsed.conflict, isNull);
      expect(parsed.toJson(), isNot(contains('link')));
      expect(
        parsed.toJson(),
        isNot(contains('conflict')),
        reason: 'an old daemon reading the new file sees no new keys',
      );
    });

    test(
      'round-trip: conflict link + sentence survive, unknown labels do not',
      () {
        final state = ConnectorDaemonState.tryFromJson({
          ...base,
          'link': 'conflict',
          'conflict': _conflictSentence,
        })!;
        expect(state.link, ConnectorDaemonLink.conflict);
        expect(state.conflict, _conflictSentence);
        final again = ConnectorDaemonState.tryFromJson(state.toJson())!;
        expect(again.link, ConnectorDaemonLink.conflict);
        expect(again.conflict, _conflictSentence);

        final down = ConnectorDaemonState.tryFromJson({
          ...base,
          'link': 'down',
        })!;
        expect(down.link, ConnectorDaemonLink.down);
        expect(
          ConnectorDaemonState.tryFromJson({...base, 'link': 'sideways'})!.link,
          isNull,
        );
        expect(
          ConnectorDaemonState.tryFromJson({...base, 'conflict': ''})!.conflict,
          isNull,
        );
      },
    );
  });

  group('ConnectorDaemonHealth (the /healthz payload)', () {
    test('round-trips the live payload including the diagnosis', () {
      const health = ConnectorDaemonHealth(
        ok: true,
        pid: 77,
        port: 49321,
        deviceId: 'dev-1',
        phase: 'disconnected',
        sessions: 3,
        link: ConnectorDaemonLink.conflict,
        conflict: _conflictSentence,
      );
      final json = health.toJson();
      expect(json['link'], 'conflict');
      expect(json['conflict'], _conflictSentence);
      final parsed = ConnectorDaemonHealth.tryFromJson(
        jsonDecode(jsonEncode(json)),
      )!;
      expect(parsed.pid, 77);
      expect(parsed.port, 49321);
      expect(parsed.phase, 'disconnected');
      expect(parsed.sessions, 3);
      expect(parsed.link, ConnectorDaemonLink.conflict);
      expect(parsed.conflict, _conflictSentence);
      expect(parsed.inConflict, isTrue);
      expect(parsed.linkLabel, 'conflict');
    });

    test('an older daemon\'s payload (no link/conflict/port) parses', () {
      final parsed = ConnectorDaemonHealth.tryFromJson({
        'ok': true,
        'pid': 77,
        'deviceId': 'dev-1',
        'phase': 'connected',
        'sessions': 0,
      })!;
      expect(parsed.link, isNull);
      expect(parsed.conflict, isNull);
      expect(parsed.port, isNull);
      expect(parsed.inConflict, isFalse);
      expect(
        parsed.linkLabel,
        'connected',
        reason: 'the raw phase stands in for the missing diagnosis',
      );
      expect(ConnectorDaemonHealth.tryFromJson({'ok': true}), isNull);
      expect(ConnectorDaemonHealth.tryFromJson('nope'), isNull);
      expect(
        ConnectorDaemonHealth.tryFromJson({
          'pid': 77,
          'deviceId': 'dev-1',
          'phase': 'up',
          'link': 'conflict',
        })!.inConflict,
        isFalse,
        reason: 'link=conflict without the sentence is not a diagnosis',
      );
    });

    test('ConnectorDaemonLink.tryParse: the three labels, nothing else', () {
      expect(ConnectorDaemonLink.tryParse('up'), ConnectorDaemonLink.up);
      expect(ConnectorDaemonLink.tryParse('down'), ConnectorDaemonLink.down);
      expect(
        ConnectorDaemonLink.tryParse('conflict'),
        ConnectorDaemonLink.conflict,
      );
      expect(ConnectorDaemonLink.tryParse(null), isNull);
      expect(ConnectorDaemonLink.tryParse(4001), isNull);
      expect(ConnectorDaemonLink.values.map((l) => l.wireLabel), [
        'up',
        'down',
        'conflict',
      ]);
    });
  });

  group('connectorDaemonLinkFor', () {
    final conflict = ConnectorIdentityConflict(
      deviceId: 'dev-1',
      streak: 4,
      since: DateTime.utc(2026, 12, 3, 10),
    );

    test('connected wins; a diagnosis makes it conflict, else down', () {
      expect(
        connectorDaemonLinkFor(phase: ConnectorLinkState.connected),
        ConnectorDaemonLink.up,
      );
      expect(
        connectorDaemonLinkFor(
          phase: ConnectorLinkState.connected,
          conflict: conflict,
        ),
        ConnectorDaemonLink.up,
        reason: 'a hello_ok clears the diagnosis — never both',
      );
      for (final phase in [
        ConnectorLinkState.disconnected,
        ConnectorLinkState.connecting,
        ConnectorLinkState.handshaking,
      ]) {
        expect(connectorDaemonLinkFor(phase: phase), ConnectorDaemonLink.down);
        expect(
          connectorDaemonLinkFor(phase: phase, conflict: conflict),
          ConnectorDaemonLink.conflict,
        );
      }
    });
  });

  group('status printers', () {
    const state = ConnectorDaemonState(
      pid: 1234,
      port: 49210,
      token: 'tok-123',
      deviceId: 'dev-1',
      baseUrl: 'https://network.fa1.dev',
    );
    const conflictHealth = ConnectorDaemonHealth(
      pid: 1234,
      port: 49210,
      deviceId: 'dev-1',
      phase: 'disconnected',
      link: ConnectorDaemonLink.conflict,
      conflict: _conflictSentence,
    );

    test(
      'fa connector status: a daemon in conflict is RUNNING + the sentence',
      () {
        final lines = connectorDaemonStatusLines(state, conflictHealth);
        expect(lines, [
          'fa connector: running (pid=1234 port=49210 device=dev-1)',
          'link: conflict',
          _conflictSentence,
        ]);
      },
    );

    test('fa connector status: up/down/older-daemon link lines', () {
      expect(
        connectorDaemonStatusLines(
          state,
          const ConnectorDaemonHealth(
            pid: 1234,
            deviceId: 'dev-1',
            phase: 'connected',
            link: ConnectorDaemonLink.up,
          ),
        ),
        [
          'fa connector: running (pid=1234 port=49210 device=dev-1)',
          'link: up',
        ],
      );
      expect(
        connectorDaemonStatusLines(
          state,
          const ConnectorDaemonHealth(
            pid: 1234,
            deviceId: 'dev-1',
            phase: 'handshaking',
            link: ConnectorDaemonLink.down,
          ),
        ).last,
        'link: down',
      );
      expect(
        connectorDaemonStatusLines(
          state,
          const ConnectorDaemonHealth(
            pid: 1234,
            deviceId: 'dev-1',
            phase: 'connected',
          ),
        ).last,
        'link: connected',
        reason: 'an older daemon: its raw phase is the honest link label',
      );
    });

    test(
      'fa network status: running (pid port link) + sentence, or stopped',
      () {
        expect(networkStatusConnectorLines(conflictHealth), [
          'connector: running (pid=1234 port=49210) link=conflict',
          _conflictSentence,
        ]);
        expect(
          networkStatusConnectorLines(
            const ConnectorDaemonHealth(
              pid: 7,
              deviceId: 'dev-1',
              phase: 'connected',
              link: ConnectorDaemonLink.up,
            ),
          ),
          ['connector: running (pid=7) link=up'],
        );
        expect(networkStatusConnectorLines(null), ['connector: stopped']);
      },
    );
  });
}
