// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2865 AC5: the persisted `'Voice call'` metadata sentinel and the
/// inbox display default stay verbatim — localized UI chrome must never
/// leak into stored voice-call data or its matching logic (E7), and call
/// titles remain data (never translated) in every locale.
library;

import 'dart:io';

import 'package:fa/services/agent_service.dart';
import 'package:fa_ui/fa_ui.dart' show FaVoiceCallCard;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('voice call sentinel (gh-2865)', () {
    test('the inbox default title stays the English sentinel', () async {
      final service = AgentService(
        agent: Agent(
          model: Model(
            id: 'test-model',
            api: 'test-api',
            provider: 'test',
            baseUrl: 'https://example.com',
            contextWindow: 100000,
            maxTokens: 4096,
          ),
          systemPrompt: 'You are Fa.',
          streamFunction: (model, context, {cancelToken}) {
            final stream = AssistantMessageEventStream();
            stream.end();
            return stream;
          },
          toolRegistry: ToolRegistry(const []),
        ),
        env: MemoryExecutionEnv(),
        sessionsRoot: '/sessions',
        config: AgentConfig(
          providerKind: 'test',
          modelId: 'test-model',
          baseUrl: 'https://example.com',
          apiKey: '',
        ),
      )..sessionId = 'sentinel-sess';
      addTearDown(service.dispose);
      final id = DateTime.now().microsecondsSinceEpoch.toString();
      // A persisted voice_call record with NO title falls back to the
      // sentinel default — never to a localized string.
      final row = service.voiceCallRowsFromBranch([
        CustomRecord(
          id: 'r-$id',
          parentId: 'sentinel-sess',
          timestamp: DateTime(2026, 12, 30, 10),
          customType: 'voice_call',
          data: const {
            'durationMs': 76000,
            'transcript': [
              {'role': 'user', 'text': 'привет'},
            ],
          },
        ),
      ]);
      expect(row, hasLength(1));
      expect(row.single.content, 'Voice call');
      expect(row.single.data, isA<FaVoiceCallCard>());
      expect((row.single.data! as FaVoiceCallCard).title, 'Voice call');

      // An explicit stored title is data and passes through verbatim.
      final titled = service.voiceCallRowsFromBranch([
        CustomRecord(
          id: 'r2-$id',
          parentId: 'sentinel-sess',
          timestamp: DateTime(2026, 12, 30, 10, 5),
          customType: 'voice_call',
          data: const {'title': 'Планирование спринта', 'durationMs': 120000},
        ),
      ]);
      expect(titled.single.content, 'Планирование спринта');
    });

    test('the persisted child-session metadata sentinel is unchanged', () {
      final subagents = File(
        'lib/services/agent_service_subagents.dart',
      ).readAsStringSync();
      // The write site (child session metadata `name`).
      expect(
        subagents.contains("'name': 'Voice call'"),
        isTrue,
        reason: 'the persisted sentinel write must stay verbatim',
      );
      // The recall/match site (openOrCreateVoiceChildSession).
      expect(
        subagents.contains("meta['name'] != 'Voice call'"),
        isTrue,
        reason: 'the sentinel match must keep comparing the English value',
      );
      // The inbox display defaults (2 sites).
      final inbox = File(
        'lib/services/agent_service_inbox.dart',
      ).readAsStringSync();
      expect(inbox, contains("data['title'] ?? 'Voice call'"));
    });
  });
}
