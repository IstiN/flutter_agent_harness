// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/src/network/connector/dm_wake_target.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/session/session_catalog.dart';
import 'package:test/test.dart';

SessionCatalogEntry _row(
  String id, {
  String? sessionName,
  String? title,
  String? cwd,
  bool isSubagent = false,
}) => SessionCatalogEntry(
  id: id,
  live: false,
  title: title,
  sessionName: sessionName,
  cwd: cwd ?? '/work/$id',
  isSubagent: isSubagent,
  lastActiveAt: DateTime.utc(2026, 11, 24, 12),
);

void main() {
  group('resolveDmCatalogTarget', () {
    test('an explicit sessionId resolves by id, ignoring the alias', () {
      final target = resolveDmCatalogTarget(
        catalog: [
          _row('a', sessionName: 'x'),
          _row('b', sessionName: 'y'),
        ],
        sessionId: 'b',
        agentName: 'x',
      );
      expect(target?.id, 'b');
    });

    test('an unknown sessionId resolves to nobody, alias notwithstanding', () {
      final target = resolveDmCatalogTarget(
        catalog: [_row('a', sessionName: 'x')],
        sessionId: 'missing',
        agentName: 'x',
      );
      expect(target, isNull);
    });

    test('a name-only DM resolves by sessionName, title and folder', () {
      final rows = [
        _row('a', sessionName: 'office', cwd: '/work/a'),
        _row('b', title: 'Studio assistant', cwd: '/work/b'),
        _row('c', cwd: '/work/studio'),
      ];
      expect(
        resolveDmCatalogTarget(catalog: rows, agentName: 'office')?.id,
        'a',
      );
      expect(
        resolveDmCatalogTarget(
          catalog: rows,
          agentName: 'Studio assistant',
        )?.id,
        'b',
      );
      expect(
        resolveDmCatalogTarget(catalog: rows, agentName: 'studio')?.id,
        'c',
      );
    });

    test('an alias matching two rows wakes nobody', () {
      final target = resolveDmCatalogTarget(
        catalog: [
          _row('a', sessionName: 'dup'),
          _row('b', sessionName: 'dup'),
        ],
        agentName: 'dup',
      );
      expect(target, isNull);
    });

    test('a blank or missing agent name resolves to nobody', () {
      final rows = [_row('a', sessionName: 'office')];
      expect(resolveDmCatalogTarget(catalog: rows, agentName: ''), isNull);
      expect(resolveDmCatalogTarget(catalog: rows, agentName: '   '), isNull);
      expect(resolveDmCatalogTarget(catalog: rows), isNull);
    });

    test('matching is case-sensitive: Office is not office', () {
      final target = resolveDmCatalogTarget(
        catalog: [_row('a', sessionName: 'office')],
        agentName: 'Office',
      );
      expect(target, isNull);
    });

    test('subagent rows are never DM targets, by id or by alias', () {
      final rows = [_row('a', sessionName: 'office', isSubagent: true)];
      expect(
        resolveDmCatalogTarget(catalog: rows, agentName: 'office'),
        isNull,
      );
      expect(resolveDmCatalogTarget(catalog: rows, sessionId: 'a'), isNull);
    });
  });

  test('dmAddressedAgentName reads the agent from the DM channel id', () {
    const envelope = NetworkEnvelope(
      kind: NetworkEnvelopeKind.mail,
      msgId: 'm1',
      network: 'personal-1',
      channel: 'dm:user:u-1:office@device-1',
      from: 'user:u-1',
      to: 'office@device-1',
      ts: '2026-11-24T12:00:00.000Z',
    );
    expect(dmAddressedAgentName(envelope), 'office');
    expect(
      dmAddressedAgentName(
        const NetworkEnvelope(
          kind: NetworkEnvelopeKind.mail,
          msgId: 'm2',
          network: 'personal-1',
          channel: 'roster',
          from: 'user:u-1',
          ts: '2026-11-24T12:00:00.000Z',
        ),
      ),
      isNull,
    );
  });
}
