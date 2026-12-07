// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2668 T1 — stable host identity on [FaChatMessage]: an optional host
/// `id` becomes the projected flutter_chat row id; hosts without one keep
/// the positional `msg-<index>` contract.
library;

import 'package:fa_ui/fa_ui.dart';
import 'package:fa_ui/src/chat/chat_message_projection.dart'
    show faChatRowId, projectFaChatMessage, projectFaChatMessages;
import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('faChatRowId', () {
    test('a host id wins over the positional fallback', () {
      expect(
        faChatRowId(
          FaChatMessage(id: 'assistant-42', role: 'assistant', content: 'x'),
          7,
        ),
        'assistant-42',
      );
    });

    test('a null id keeps the positional msg-<index> contract', () {
      expect(
        faChatRowId(FaChatMessage(role: 'assistant', content: ''), 3),
        'msg-3',
      );
    });
  });

  group('projectFaChatMessages host ids', () {
    test('rows carry the host id of their message', () {
      final rows = projectFaChatMessages([
        FaChatMessage(id: 'u1', role: 'user', content: 'hi'),
        FaChatMessage(id: 'a1', role: 'assistant', content: 'hello'),
        FaChatMessage(role: 'thinking', content: 'hm'),
      ]);
      expect(rows.map((m) => m.id).toList(), ['u1', 'a1', 'msg-2']);
    });

    test('a mixed transcript keeps order and per-row ids stable', () {
      final rows = projectFaChatMessages([
        FaChatMessage(id: 'u-0', role: 'user', content: 'run it'),
        FaChatMessage(id: 't-1', role: 'tool', toolName: 'bash', content: '{}'),
        FaChatMessage(id: 'a-2', role: 'assistant', content: 'done'),
      ]);
      expect(rows, hasLength(3));
      expect([for (final row in rows) row.id], ['u-0', 't-1', 'a-2']);
      final tool = rows[1] as CustomMessage;
      expect(tool.metadata?['role'], 'tool');
      expect(tool.metadata?['toolName'], 'bash');
    });

    test('the same host id in two rows projects two distinct rows', () {
      // A host bug (duplicate ids) must not crash the projection; the
      // synchronizer treats it as malformed input and recovers.
      final rows = projectFaChatMessages([
        FaChatMessage(id: 'dup', role: 'user', content: 'one'),
        FaChatMessage(id: 'dup', role: 'user', content: 'two'),
      ]);
      expect(rows.map((m) => m.id), everyElement('dup'));
    });
  });

  group('projectFaChatMessage (single row)', () {
    test('projects one row with the same content as the whole-list pass', () {
      final source = [
        FaChatMessage(id: 'u1', role: 'user', content: 'hi'),
        FaChatMessage(id: 'a1', role: 'assistant', content: 'hello **world**'),
      ];
      final single = projectFaChatMessage(source, 1);
      final whole = projectFaChatMessages(source)[1];
      expect(single.id, whole.id);
      expect((single as TextMessage).text, (whole as TextMessage).text);
    });

    test('a notice head projects its group over empty assistant gaps', () {
      final source = [
        FaChatMessage(role: 'assistant', content: '  '),
        FaChatMessage(
          role: 'user',
          content: '<system-notice>alpha</system-notice>',
        ),
        FaChatMessage(
          role: 'user',
          content: '<system-notice>beta</system-notice>',
        ),
      ];
      final head = projectFaChatMessage(source, 1) as CustomMessage;
      final notices = head.metadata?['data'] as Map<String, dynamic>;
      expect(notices['systemNotices'], hasLength(2));
    });
  });
}
