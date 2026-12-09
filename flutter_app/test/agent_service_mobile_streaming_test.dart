// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/agent_service.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

AssistantMessage _assistant(Model model, String text) => AssistantMessage(
  content: [TextContent(text: text)],
  api: model.api,
  provider: model.provider,
  model: model.id,
  usage: Usage.zero,
  stopReason: StopReason.stop,
  timestamp: DateTime.now(),
);

/// A REAL mobile-viewport screen over the production service. This file
/// deliberately uses no delta-only API so the identical fixture also runs on
/// the legacy snapshot host for allocation before/after measurements.
void main() {
  testWidgets('390px screen: 100 history rows then 100 production tokens', (
    tester,
  ) async {
    fn(Model model, dynamic context, {cancelToken}) {
      final stream = AssistantMessageEventStream();
      stream.push(StartEvent(partial: _assistant(model, '')));
      for (var n = 1; n <= 100; n++) {
        stream.push(
          TextDeltaEvent(
            contentIndex: 0,
            delta: 'x',
            partial: _assistant(model, 'x' * n),
          ),
        );
      }
      stream.push(
        DoneEvent(
          reason: StopReason.stop,
          message: _assistant(model, 'x' * 100),
        ),
      );
      stream.end();
      return stream;
    }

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
        streamFunction: fn,
        toolRegistry: ToolRegistry(const []),
        emptyHiccupBaseDelay: Duration.zero,
      ),
      env: MemoryExecutionEnv(),
      sessionsRoot: '/sessions',
      watchExternalSessions: false,
    );
    addTearDown(service.dispose);
    for (var i = 0; i < 100; i++) {
      service.messages.add(
        FaChatMessage(
          role: i.isEven ? 'user' : 'assistant',
          content: 'history $i',
        ),
      );
    }
    service.notify();
    final streamed = <String>[];
    service.addListener(() {
      if (service.messages.isEmpty) return;
      final message = service.messages.last;
      if (message.role == 'assistant' &&
          message.content.startsWith('x') &&
          (streamed.isEmpty || streamed.last != message.content)) {
        streamed.add(message.content);
      }
    });

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: FaChatScreen(service: service)));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('history 99'), findsOneWidget);

    await tester.runAsync(() async {
      await service.sendText('stream');
      await service.waitForIdle();
    });
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 100));

    expect(streamed.take(100), [for (var n = 1; n <= 100; n++) 'x' * n]);
    expect(service.messages.last.content, 'x' * 100);
    expect(find.byKey(const ValueKey('faChatTranscriptList')), findsOneWidget);
    expect(
      service.messages.where((m) => m.content == 'history 0'),
      hasLength(1),
    );
  });
}
