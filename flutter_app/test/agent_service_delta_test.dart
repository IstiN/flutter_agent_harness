// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/agent_service.dart';
import 'package:fa_ui/fa_ui.dart';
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

AgentService _service(StreamFunction streamFunction) {
  final agent = Agent(
    model: Model(
      id: 'test-model',
      api: 'test-api',
      provider: 'test',
      baseUrl: 'https://example.com',
      contextWindow: 100000,
      maxTokens: 4096,
    ),
    systemPrompt: 'You are Fa.',
    streamFunction: streamFunction,
    toolRegistry: ToolRegistry(const []),
    emptyHiccupBaseDelay: Duration.zero,
  );
  return AgentService(
    agent: agent,
    env: MemoryExecutionEnv(),
    sessionsRoot: '/sessions',
  );
}

void main() {
  test(
    '100 production text deltas reach two surfaces as single-row updates',
    () async {
      fn(Model model, dynamic context, {cancelToken}) {
        final stream = AssistantMessageEventStream();
        stream.push(StartEvent(partial: _assistant(model, '')));
        for (var n = 1; n <= 100; n++) {
          final text = 'x' * n;
          stream.push(
            TextDeltaEvent(
              contentIndex: 0,
              delta: 'x',
              partial: _assistant(model, text),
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

      final service = _service(fn);
      addTearDown(service.dispose);
      final one = <FaChatDelta>[];
      final two = <FaChatDelta>[];
      final tailReadCounts = <int>[];
      final tailCopyCounts = <int>[];
      final subOne = service.deltas.listen((event) {
        one.add(event);
        if (event is FaChatDeltaUpdate &&
            event.message.role == 'assistant' &&
            event.message.content.startsWith('x')) {
          tailReadCounts.add(service.debugLastDeltaRowReads);
          tailCopyCounts.add(service.debugLastDeltaRowCopies);
        }
      });
      final subTwo = service.deltas.listen(two.add);
      addTearDown(subOne.cancel);
      addTearDown(subTwo.cancel);

      await service.sendText('stream');
      await service.waitForIdle();

      final expected = [for (var n = 1; n <= 100; n++) 'x' * n];
      List<String> streamedContents(List<FaChatDelta> events) {
        final contents = <String>[];
        for (final event in events) {
          if (event is FaChatDeltaAppend &&
              event.message.role == 'assistant' &&
              event.message.content.startsWith('x')) {
            contents.add(event.message.content);
          } else if (event is FaChatDeltaUpdate &&
              event.message.role == 'assistant' &&
              event.message.content.startsWith('x')) {
            contents.add(event.message.content);
          } else if (event is FaChatDeltaBatch || event is FaChatDeltaReset) {
            // The initial user row and first assistant token may share one
            // structural publication. No later streaming batch is allowed.
            final messages = event is FaChatDeltaBatch
                ? event.messages
                : (event as FaChatDeltaReset).messages;
            for (final message in messages) {
              if (message.role == 'assistant' && message.content == 'x') {
                contents.add(message.content);
              }
            }
          }
        }
        return contents;
      }

      expect(streamedContents(one).take(100), expected);
      expect(streamedContents(two).take(100), expected);
      expect(
        one.map((event) => event.revision),
        two.map((event) => event.revision),
      );
      expect(one.whereType<FaChatDeltaBatch>().length, lessThanOrEqualTo(1));
      expect(one.whereType<FaChatDeltaReset>().length, lessThanOrEqualTo(1));
      expect(tailReadCounts.length, greaterThanOrEqualTo(99));
      expect(tailReadCounts.take(99), everyElement(1));
      expect(tailCopyCounts.take(99), everyElement(0));

      final ids = service.messages.map((message) => message.id).toList();
      expect(ids, everyElement(isNotNull));
      expect(ids.toSet(), hasLength(ids.length));
      expect(service.revision, one.last.revision);
    },
  );

  test(
    'paging/compaction-shaped edits emit batch and reset starts a generation',
    () async {
      final service = _service((model, context, {cancelToken}) {
        final stream = AssistantMessageEventStream();
        final message = _assistant(model, 'ok');
        stream.push(DoneEvent(reason: StopReason.stop, message: message));
        stream.end();
        return stream;
      });
      addTearDown(service.dispose);
      service.messages.addAll([
        FaChatMessage(role: 'user', content: 'newer user'),
        FaChatMessage(role: 'assistant', content: 'newer assistant'),
      ]);
      service.notify();
      final events = <FaChatDelta>[];
      final subscription = service.deltas.listen(events.add);
      addTearDown(subscription.cancel);

      service.messages.insert(
        0,
        FaChatMessage(role: 'assistant', content: 'older history'),
      );
      service.notify();
      expect(events.single, isA<FaChatDeltaBatch>());
      expect((events.single as FaChatDeltaBatch).messages, hasLength(3));

      events.clear();
      await service.reset();
      expect(
        events.whereType<FaChatDeltaReset>(),
        isNotEmpty,
        reason: 'loadGeneration must cross the screen reset boundary',
      );
      expect(service.messages, isEmpty);
      expect(service.revision, events.last.revision);
    },
  );

  test('direct ChangeNotifier paths cannot bypass transcript publication', () {
    final service = _service((model, context, {cancelToken}) {
      return AssistantMessageEventStream()..end();
    });
    addTearDown(service.dispose);
    final events = <FaChatDelta>[];
    final subscription = service.deltas.listen(events.add);
    addTearDown(subscription.cancel);
    service.messages.add(FaChatMessage(role: 'system', content: 'relay shape'));

    // RelayAgentService has legacy direct calls; the override is the single
    // publication boundary that keeps those paths on the delta protocol.
    // ignore: invalid_use_of_protected_member
    service.notifyListeners();

    expect(events.single, isA<FaChatDeltaAppend>());
    expect(events.single.revision, service.revision);
  });
}
