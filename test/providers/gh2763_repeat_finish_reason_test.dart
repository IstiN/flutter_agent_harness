import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import '../cli/agent_cli_test_support.dart';

/// gh-2763 IT-1 — the retry ladder treats a catalogued `finish_reason:
/// repeat` verdict as non-replayable: ONE attempt, no backoff, no
/// notice, the structured verdict verbatim, and no resume anchor.
/// Split out of `transient_retry_stream_test.dart` (the 2800-line loc
/// ratchet) — the ladder REG suites stay there.
void main() {
  late Future<bool> Function(Duration, CancelToken?) savedSleeper;
  late TransientRetryNotice? savedNotice;
  late bool savedBufferThinking;
  late void Function(TransientRetryAttemptFacts facts)? savedFacts;

  setUp(() {
    savedSleeper = transientRetrySleeper;
    savedNotice = transientRetryNotice;
    savedBufferThinking = transientRetryBufferThinking;
    savedFacts = transientRetryAttemptFacts;
    transientRetrySleeper = (delay, token) async => true;
    transientRetryNotice = null;
    transientRetryAttemptFacts = null;
  });
  tearDown(() {
    transientRetrySleeper = savedSleeper;
    transientRetryNotice = savedNotice;
    transientRetryBufferThinking = savedBufferThinking;
    transientRetryAttemptFacts = savedFacts;
  });

  group('gh-2763 — finish_reason=repeat is non-replayable', () {
    AssistantMessage repeatError({
      List<ContentBlock> content = const [],
      String detail = '',
    }) => AssistantMessage(
      content: content,
      api: 'test-api',
      provider: 'test-provider',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: StopReason.error,
      rawStopReason: 'repeat',
      errorMessage:
          'Provider finish_reason: repeat'
          '${detail.isEmpty ? '' : ' — provider said: $detail'}',
      timestamp: DateTime.utc(2026),
    );

    /// A scripted stream whose error event carries the composed gh-2476
    /// shape (raw reason + redacted provider detail on one line).
    AssistantMessageEventStream repeatStream({
      List<ContentBlock> content = const [],
      bool startEvents = true,
    }) {
      final stream = AssistantMessageEventStream();
      scheduleMicrotask(() {
        if (startEvents) stream.push(StartEvent(partial: testAssistant()));
        stream
          ..push(
            ErrorEvent(
              reason: StopReason.error,
              error: repeatError(content: content),
            ),
          )
          ..end();
      });
      return stream;
    }

    test('IT-1a: a pre-content repeat makes ONE attempt, no retries, '
        'no notice, verbatim verdict', () async {
      var calls = 0;
      final contexts = <Context>[];
      final notices = <String>[];
      var sleeps = 0;
      transientRetrySleeper = (delay, token) async {
        sleeps++;
        return true;
      };
      transientRetryNotice = (attempt, max, delay, reason) {
        notices.add(reason);
      };
      final wrapped = transientRetryStreamFunction((
        model,
        context, {
        cancelToken,
      }) {
        calls++;
        contexts.add(context);
        return repeatStream();
      });

      final message = await wrapped(
        testModel,
        Context(messages: [UserMessage.text('induce the loop')]),
      ).result;

      expect(calls, 1, reason: 'zero additional attempts of that answer');
      expect(sleeps, 0, reason: 'no backoff, no exhaustion story');
      expect(notices, isEmpty, reason: 'no transient retry notice');
      expect(message.stopReason, StopReason.error);
      expect(message.rawStopReason, 'repeat');
      expect(
        message.errorMessage,
        'Provider finish_reason: repeat',
        reason: 'the structured verdict reaches the host verbatim',
      );
      expect(
        contexts.single.messages.single,
        isA<UserMessage>(),
        reason: 'no resume anchor ever joins the request context',
      );
    });

    test(
      'IT-1b: a mid-answer repeat after completed blocks never resumes '
      '— one call, no anchor, no resume notice, partial not re-sent',
      () async {
        var calls = 0;
        final contexts = <Context>[];
        final notices = <String>[];
        var sleeps = 0;
        transientRetrySleeper = (delay, token) async {
          sleeps++;
          return true;
        };
        transientRetryNotice = (attempt, max, delay, reason) {
          notices.add(reason);
        };
        const canary = 'SPINNER-OF-DOOM ';
        final wrapped = transientRetryStreamFunction((
          model,
          context, {
          cancelToken,
        }) {
          calls++;
          contexts.add(context);
          final stream = AssistantMessageEventStream();
          scheduleMicrotask(() {
            final part = testAssistant(content: [TextContent(text: canary)]);
            stream
              ..push(StartEvent(partial: testAssistant()))
              ..push(TextStartEvent(contentIndex: 0, partial: testAssistant()))
              ..push(
                TextDeltaEvent(contentIndex: 0, delta: canary, partial: part),
              )
              ..push(
                TextEndEvent(contentIndex: 0, content: canary, partial: part),
              )
              ..push(
                ErrorEvent(
                  reason: StopReason.error,
                  error: repeatError(content: part.content),
                ),
              );
            stream.end();
          });
          return stream;
        });

        final events = await wrapped(
          testModel,
          Context(messages: [UserMessage.text('induce the loop')]),
        ).toList();

        expect(calls, 1, reason: 'the repetitive prefix is never replayed');
        expect(sleeps, 0);
        expect(notices, isEmpty, reason: 'no mid-stream resume notice');
        expect(
          contexts.single.messages.single,
          isA<UserMessage>(),
          reason: 'the completed repetitive block never anchors a resume',
        );
        final error = events.whereType<ErrorEvent>().single;
        expect(error.reason, StopReason.error);
        expect(error.error.rawStopReason, 'repeat');
        expect(error.error.errorMessage, 'Provider finish_reason: repeat');
        expect(
          events.whereType<DoneEvent>(),
          isEmpty,
          reason: 'the answer is finished as an error, once',
        );
      },
    );

    test('REG-1 control: an unknown word in the same position still '
        'replays exactly as today', () async {
      var calls = 0;
      final wrapped = transientRetryStreamFunction((
        model,
        context, {
        cancelToken,
      }) {
        calls++;
        if (calls == 1) {
          final stream = AssistantMessageEventStream();
          scheduleMicrotask(() {
            stream
              ..push(
                ErrorEvent(
                  reason: StopReason.error,
                  error: AssistantMessage(
                    content: const [],
                    api: 'test-api',
                    provider: 'test-provider',
                    model: 'test-model',
                    usage: Usage.zero,
                    stopReason: StopReason.error,
                    rawStopReason: 'some_novel_word',
                    errorMessage: 'Provider finish_reason: some_novel_word',
                    timestamp: DateTime.utc(2026),
                  ),
                ),
              )
              ..end();
          });
          return stream;
        }
        return FakeStreamFunction([textTurn('recovered')])
            .call(model, context, cancelToken: cancelToken);
      });

      final message = await wrapped(
        testModel,
        const Context(messages: []),
      ).result;

      expect(calls, 2, reason: 'unknown words keep the #312 transient default');
      expect(message.stopReason, StopReason.stop);
    });
  });
}
