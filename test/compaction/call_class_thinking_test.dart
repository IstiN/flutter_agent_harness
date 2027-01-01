// gh-2895 (AC1/Bug 2c): every compaction LLM call class — judge, digest,
// handOver, memory extraction — installs `StreamCallShape(disableThinking:
// true)` in the call zone, so the wired adapters land the per-dialect
// disable shape on the wire (the matrix itself is pinned in
// test/model_roles/provider_catalog_call_shape_test.dart).

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/compaction/structured/judge.dart';
import 'package:flutter_agent_harness/src/memory/compaction_memory_hook.dart';
import 'package:test/test.dart';

final _model = Model(
  id: 'glm-5.3-flash',
  api: 'openai-completions',
  provider: 'zai',
  baseUrl: 'https://api.z.ai/api/coding/paas/v4',
  reasoning: true,
  contextWindow: 200000,
  maxTokens: 16384,
);

/// A fake provider recording every call's zone shape and routing.
final class _RecordingStream {
  final shapes = <StreamCallShape?>[];
  final contexts = <Context>[];

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    shapes.add(StreamCacheRouting.callShape);
    contexts.add(context);
    final message = AssistantMessage(
      content: [const TextContent(text: 'ok')],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: Usage.zero,
      stopReason: StopReason.stop,
      timestamp: DateTime.utc(2026),
    );
    final stream = AssistantMessageEventStream();
    stream.push(StartEvent(partial: message));
    stream.push(DoneEvent(reason: StopReason.stop, message: message));
    stream.end();
    return stream;
  }
}

void main() {
  group('compaction call classes ride disableThinking (gh-2895)', () {
    test('judge (streamFunctionHideJudge)', () async {
      final recording = _RecordingStream();
      final judge = streamFunctionHideJudge(
        recording.call,
        _model,
        system: 'judge system',
      );
      final verdict = await judge('LEDGER', null);
      expect(verdict, isNotNull);
      expect(recording.shapes, hasLength(1));
      expect(recording.shapes.single?.disableThinking, isTrue);
    });

    test('digest (streamFunctionSummarizer)', () async {
      final recording = _RecordingStream();
      final summarize = streamFunctionSummarizer(recording.call, _model);
      final result = await summarize(
        const SummarizationRequest(prompt: 'summarize this'),
      );
      expect(result.isSuccess, isTrue);
      expect(recording.shapes, hasLength(1));
      expect(recording.shapes.single?.disableThinking, isTrue);
    });

    test('handOver (handOverCallAdapter) keeps its #2394 shape fields',
        () async {
      final recording = _RecordingStream();
      final call = handOverCallAdapter(
        stream: recording.call,
        model: _model,
        cachePolicy: CompactionCachePolicy.sessionAffine(),
        prefixLength: 2,
        maxTokens: 4096,
      );
      final result = await call(
        Context(
          systemPrompt: 'sys',
          messages: [
            UserMessage.text('m1', timestamp: DateTime.utc(2026)),
            UserMessage.text('m2', timestamp: DateTime.utc(2026)),
          ],
        ),
      );
      expect(result.failure, isNull);
      expect(recording.shapes, hasLength(1));
      final shape = recording.shapes.single;
      expect(shape?.disableThinking, isTrue);
      // The GOAL #2394 fields stay pinned on the same shape.
      expect(shape?.toolChoice, 'none');
      expect(shape?.maxTokens, 4096);
      expect(shape?.prefixLength, 2);
    });

    test('memory extraction (extractDurableEntries)', () async {
      final recording = _RecordingStream();
      final entries = await extractDurableEntries(
        recording.call,
        _model,
        'The user prefers tabs.',
      );
      expect(entries, isEmpty); // 'ok' parses to no entries — fine here.
      expect(recording.shapes, hasLength(1));
      expect(recording.shapes.single?.disableThinking, isTrue);
    });
  });
}
