import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('Usage', () {
    test('zero constant has zeroed fields', () {
      expect(Usage.zero.input, 0);
      expect(Usage.zero.output, 0);
      expect(Usage.zero.cacheRead, 0);
      expect(Usage.zero.cacheWrite, 0);
      expect(Usage.zero.totalTokens, 0);
      expect(Usage.zero.cost.total, 0);
    });

    test('copyWith replaces only given fields', () {
      final usage = Usage.zero.copyWith(
        input: 100,
        output: 50,
        reasoning: 10,
        cost: const UsageCost(input: 0.001, total: 0.003),
      );
      expect(usage.input, 100);
      expect(usage.output, 50);
      expect(usage.reasoning, 10);
      expect(usage.cacheRead, 0);
      expect(usage.cost.input, 0.001);
      expect(usage.cost.output, 0);
    });

    test('cacheWrite1h and reasoning are optional', () {
      final usage = Usage.zero.copyWith(cacheWrite1h: 5);
      expect(usage.cacheWrite1h, 5);
      expect(Usage.zero.cacheWrite1h, isNull);
      expect(Usage.zero.reasoning, isNull);
    });
  });

  group('UsageCost', () {
    test('copyWith replaces only given fields', () {
      final cost = const UsageCost().copyWith(output: 0.5, total: 0.5);
      expect(cost.output, 0.5);
      expect(cost.total, 0.5);
      expect(cost.input, 0);
      expect(cost.cacheRead, 0);
      expect(cost.cacheWrite, 0);
    });
  });

  group('ContentBlock', () {
    test('TextContent copyWith', () {
      final text = const TextContent(text: 'a', textSignature: 'sig');
      expect(text.copyWith(text: 'b').text, 'b');
      expect(text.copyWith(text: 'b').textSignature, 'sig');
      expect(text.copyWith(textSignature: 'x').text, 'a');
    });

    test('ThinkingContent copyWith and redacted flag', () {
      final thinking = const ThinkingContent(
        thinking: 'hmm',
        thinkingSignature: 's',
        redacted: true,
      );
      final copy = thinking.copyWith(thinking: 'aha', redacted: false);
      expect(copy.thinking, 'aha');
      expect(copy.redacted, isFalse);
      expect(copy.thinkingSignature, 's');
      expect(thinking.copyWith(thinkingSignature: 's2').thinking, 'hmm');
      expect(const ThinkingContent(thinking: 'x').redacted, isFalse);
    });

    test('ToolCall copyWith', () {
      final call = const ToolCall(
        id: 'c1',
        name: 'search',
        arguments: {},
        partialArguments: '{"q":',
      );
      final done = call.copyWith(
        arguments: {'q': 'dart'},
        thoughtSignature: 'ts',
      );
      expect(done.id, 'c1');
      expect(done.name, 'search');
      expect(done.arguments, {'q': 'dart'});
      expect(done.thoughtSignature, 'ts');
      expect(done.partialArguments, '{"q":');
      expect(call.copyWith(id: 'c2').name, 'search');
    });
  });

  group('AssistantMessage', () {
    test('copyWith replaces only given fields', () {
      final now = DateTime.utc(2026);
      final message = AssistantMessage(
        content: const [],
        api: 'openai-completions',
        provider: 'openrouter',
        model: 'auto',
        responseModel: 'anthropic/claude',
        responseId: 'resp_1',
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: now,
      );
      final copy = message.copyWith(
        content: [const TextContent(text: 'hi')],
        stopReason: StopReason.length,
        errorMessage: 'oops',
        timestamp: now.add(const Duration(seconds: 1)),
      );
      expect((copy.content.single as TextContent).text, 'hi');
      expect(copy.stopReason, StopReason.length);
      expect(copy.errorMessage, 'oops');
      expect(copy.api, 'openai-completions');
      expect(copy.provider, 'openrouter');
      expect(copy.model, 'auto');
      expect(copy.responseModel, 'anthropic/claude');
      expect(copy.responseId, 'resp_1');
      expect(copy.usage, same(Usage.zero));
      expect(copy.timestamp, now.add(const Duration(seconds: 1)));
      expect(
        message.copyWith(api: 'anthropic-messages').api,
        'anthropic-messages',
      );
      expect(message.copyWith(provider: 'anthropic').provider, 'anthropic');
      expect(message.copyWith(model: 'gpt-x').model, 'gpt-x');
      expect(message.copyWith(responseModel: 'm').responseModel, 'm');
      expect(message.copyWith(responseId: 'r').responseId, 'r');
      expect(message.rawStopReason, isNull);
      final withRaw = message.copyWith(rawStopReason: 'end_turn');
      expect(withRaw.rawStopReason, 'end_turn');
      expect(message.copyWith().rawStopReason, isNull);
      expect(
        message.copyWith(usage: Usage.zero.copyWith(input: 1)).usage.input,
        1,
      );
      expect(message.errorMessage, isNull);
    });

    test('JSON round-trip preserves rawStopReason', () {
      final message = AssistantMessage(
        content: const [TextContent(text: 'partial')],
        api: 'openai-completions',
        provider: 'openai',
        model: 'gpt-x',
        usage: Usage.zero,
        stopReason: StopReason.error,
        rawStopReason: 'some_new_reason',
        errorMessage: 'Provider finish_reason: some_new_reason',
        timestamp: DateTime.utc(2026),
      );
      final restored = AssistantMessage.fromJson(message.toJson());
      expect(restored.stopReason, StopReason.error);
      expect(restored.rawStopReason, 'some_new_reason');
      expect(restored.errorMessage, contains('some_new_reason'));
      // Absent in older payloads: defaults to null.
      final legacy = AssistantMessage.fromJson(
        message.toJson()..remove('rawStopReason'),
      );
      expect(legacy.rawStopReason, isNull);
    });
  });

  group('StopReason', () {
    test('has pi\'s exact value set', () {
      expect(StopReason.values, [
        StopReason.stop,
        StopReason.length,
        StopReason.toolUse,
        StopReason.error,
        StopReason.aborted,
      ]);
    });
  });

  group('thinking events', () {
    test('carry contentIndex, payload, and partial', () {
      final partial = AssistantMessage(
        content: const [ThinkingContent(thinking: 'hmm')],
        api: 'a',
        provider: 'p',
        model: 'm',
        usage: Usage.zero,
        stopReason: StopReason.stop,
        timestamp: DateTime.utc(2026),
      );
      final start = ThinkingStartEvent(contentIndex: 0, partial: partial);
      final delta = ThinkingDeltaEvent(
        contentIndex: 0,
        delta: 'hm',
        partial: partial,
      );
      final end = ThinkingEndEvent(
        contentIndex: 0,
        content: 'hmm',
        partial: partial,
      );
      expect(start.partial, same(partial));
      expect(delta.delta, 'hm');
      expect(delta.contentIndex, 0);
      expect(end.content, 'hmm');
      expect(end.partial, same(partial));
    });
  });

  group('classifyFinishReason (issue #312)', () {
    test('vendor-tagged table sorts transient, terminal, unknown', () {
      expect(
        classifyFinishReason('network_error'),
        FinishReasonClass.transient,
      );
      expect(
        classifyFinishReason('unexpected_state'),
        FinishReasonClass.transient,
      );
      expect(
        classifyFinishReason('content_filter'),
        FinishReasonClass.terminal,
      );
      expect(
        classifyFinishReason('content_policy_violation'),
        FinishReasonClass.terminal,
      );
      expect(classifyFinishReason('refusal'), FinishReasonClass.terminal);
      // Unknown vendor words default transient (loud-logged elsewhere) —
      // the terminal-by-default was the #312 bug.
      expect(
        classifyFinishReason('upstream_restarted'),
        FinishReasonClass.unknown,
      );
      expect(
        classifyFinishReason('Unexpected_State'),
        FinishReasonClass.transient,
      );
    });

    test('finishReasonRetryClass reads the wire verdict off the message', () {
      AssistantMessage withRaw(
        String? raw, {
        StopReason stop = StopReason.error,
        String? errorMessage = 'Provider finish_reason: network_error',
      }) => AssistantMessage(
        content: const [],
        api: 'test-api',
        provider: 'test-provider',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: stop,
        errorMessage: errorMessage,
        rawStopReason: raw,
        timestamp: DateTime.utc(2026),
      );
      expect(
        finishReasonRetryClass(withRaw('unexpected_state')),
        FinishReasonClass.transient,
      );
      expect(
        finishReasonRetryClass(withRaw('content_filter')),
        FinishReasonClass.terminal,
      );
      expect(finishReasonRetryClass(withRaw(null)), isNull);
      expect(
        finishReasonRetryClass(withRaw('stop', stop: StopReason.stop)),
        isNull,
        reason: 'only error stops carry a retry verdict',
      );
      // Scoped to the openai-completions finish_reason family (REG for the
      // review blocker): Google sets rawStopReason for every finish reason —
      // its filter-shaped words (SAFETY, RECITATION, sensitive) must keep
      // the terminal behavior they had before the table existed.
      expect(
        finishReasonRetryClass(
          withRaw('SAFETY', errorMessage: 'Provider finishReason: SAFETY'),
        ),
        isNull,
      );
      expect(
        finishReasonRetryClass(
          withRaw(
            'sensitive',
            errorMessage: 'Provider finishReason: sensitive',
          ),
        ),
        isNull,
      );
      expect(
        finishReasonRetryClass(withRaw('unexpected_state', errorMessage: null)),
        isNull,
        reason: 'no marker - not the vocabulary this table catalogues',
      );
    });
  });

  group('classifyFinishReason — nonReplayable repetition loop (gh-2763)', () {
    test('UT-1: normalized exact repeat is the nonReplayable class', () {
      expect(classifyFinishReason('repeat'), FinishReasonClass.nonReplayable);
      // The existing trim/case normalization applies to the new entry too.
      expect(classifyFinishReason('Repeat'), FinishReasonClass.nonReplayable);
      expect(classifyFinishReason(' REPEAT '), FinishReasonClass.nonReplayable);
      expect(
        classifyFinishReason('\trepeat\n'),
        FinishReasonClass.nonReplayable,
      );
    });

    test('UT-1/E1: lookalikes and speculative aliases do NOT match', () {
      expect(classifyFinishReason('repetition'), FinishReasonClass.unknown);
      expect(classifyFinishReason('repeatable'), FinishReasonClass.unknown);
      expect(
        classifyFinishReason('content_filter_repeat'),
        FinishReasonClass.unknown,
      );
      expect(classifyFinishReason('repeats'), FinishReasonClass.unknown);
      expect(
        classifyFinishReason('the model started to repeat'),
        FinishReasonClass.unknown,
      );
    });

    test('UT-1: every legacy entry keeps its class (no semantic drift)', () {
      const expected = <String, FinishReasonClass>{
        'network_error': FinishReasonClass.transient,
        'unexpected_state': FinishReasonClass.transient,
        'content_filter': FinishReasonClass.terminal,
        'content_policy_violation': FinishReasonClass.terminal,
        'policy_violation': FinishReasonClass.terminal,
        'moderation_blocked': FinishReasonClass.terminal,
        'prohibited_content': FinishReasonClass.terminal,
        'refusal': FinishReasonClass.terminal,
      };
      expected.forEach((reason, cls) {
        expect(classifyFinishReason(reason), cls, reason: reason);
      });
    });

    test('UT-2: the structured path carries repeat through the message',
        () {
      AssistantMessage msg({
        StopReason stop = StopReason.error,
        String? errorMessage = 'Provider finish_reason: repeat',
        String? raw = 'repeat',
      }) => AssistantMessage(
        content: const [],
        api: 'test-api',
        provider: 'test-provider',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: stop,
        errorMessage: errorMessage,
        rawStopReason: raw,
        timestamp: DateTime.utc(2026),
      );
      expect(finishReasonRetryClass(msg()), FinishReasonClass.nonReplayable);
      // E2 — missing structured provenance never enters the vocabulary.
      expect(finishReasonRetryClass(msg(raw: null)), isNull);
      expect(finishReasonRetryClass(msg(errorMessage: null)), isNull);
      expect(finishReasonRetryClass(msg(stop: StopReason.stop)), isNull);
      // Prose merely containing "repeat" is outside the vocabulary.
      expect(
        finishReasonRetryClass(
          msg(errorMessage: 'provider kept repeating itself', raw: null),
        ),
        isNull,
      );
    });

    test('UT-3: the replay predicate replays only transient and unknown',
        () {
      expect(finishReasonClassReplays(FinishReasonClass.transient), isTrue);
      expect(finishReasonClassReplays(FinishReasonClass.unknown), isTrue);
      expect(finishReasonClassReplays(FinishReasonClass.terminal), isFalse);
      expect(
        finishReasonClassReplays(FinishReasonClass.nonReplayable),
        isFalse,
      );
    });

    test('UT-3: decision_new(r) == decision_old(r) for every legacy reason',
        () {
      // The predicate must not move ANY legacy reason: the old decision was
      // `cls != terminal` for classified values; the new one is
      // `cls == transient || cls == unknown` — equal on the legacy domain.
      const legacy = [
        'network_error',
        'unexpected_state',
        'content_filter',
        'content_policy_violation',
        'policy_violation',
        'moderation_blocked',
        'prohibited_content',
        'refusal',
        'error',
        'upstream_restarted',
        'some_brand_new_word',
      ];
      for (final reason in legacy) {
        final cls = classifyFinishReason(reason);
        final oldDecision = cls != FinishReasonClass.terminal;
        final newDecision = finishReasonClassReplays(cls);
        expect(newDecision, oldDecision, reason: reason);
      }
    });

    test('isNonReplayableFinishFailure keys on the structured verdict', () {
      AssistantMessage msg({
        StopReason stop = StopReason.error,
        String? errorMessage = 'Provider finish_reason: repeat',
        String? raw = 'repeat',
      }) => AssistantMessage(
        content: const [],
        api: 'test-api',
        provider: 'test-provider',
        model: 'test-model',
        usage: Usage.zero,
        stopReason: stop,
        errorMessage: errorMessage,
        rawStopReason: raw,
        timestamp: DateTime.utc(2026),
      );
      expect(isNonReplayableFinishFailure(msg()), isTrue);
      expect(
        isNonReplayableFinishFailure(
          msg(raw: 'content_filter', errorMessage: 'Provider finish_reason: '
              'content_filter'),
        ),
        isFalse,
      );
      expect(isNonReplayableFinishFailure(msg(stop: StopReason.stop)),
          isFalse);
    });
  });

  group('isBudgetExhaustion (issue #926)', () {
    AssistantMessage errorMsg(
      String text, {
      StopReason stop = StopReason.error,
    }) => AssistantMessage(
      content: const [],
      api: 'test-api',
      provider: 'test-provider',
      model: 'test-model',
      usage: Usage.zero,
      stopReason: stop,
      errorMessage: text,
      timestamp: DateTime.utc(2026),
    );

    test('matches the budget/spending wordings', () {
      expect(
        isBudgetExhaustion(
          errorMsg(
            'CodeMie monthly budget limit reached (\$150.08 / \$150.00). '
            'Next reset: 01/10/2026',
          ),
        ),
        isTrue,
      );
      expect(
        isBudgetExhaustion(errorMsg('403: spending limit exceeded')),
        isTrue,
      );
      expect(
        isBudgetExhaustion(
          errorMsg('insufficient_quota: You exceeded your current quota'),
        ),
        isTrue,
      );
      expect(isBudgetExhaustion(errorMsg('budget reset on 01/10')), isTrue);
    });

    test(
      'transport and plain rate-limit wordings are not budget exhaustion',
      () {
        expect(
          isBudgetExhaustion(errorMsg('429: rate limit exceeded')),
          isFalse,
        );
        expect(
          isBudgetExhaustion(errorMsg('Connection reset by peer')),
          isFalse,
        );
        expect(
          isBudgetExhaustion(errorMsg('quota exceeded for this project')),
          isFalse,
        );
      },
    );

    test(
      'a bare "spending" mention is not budget exhaustion (review #929)',
      () {
        // A one-off gateway body that merely mentions the word stays
        // retryable — the bare-word net would have turned it terminal.
        expect(
          isBudgetExhaustion(
            errorMsg(
              '500: billing service logged spending for this account, '
              'please try again later',
            ),
          ),
          isFalse,
        );
        // A per-minute spend cap heals on its own — rate-limit rotation
        // material, never a dead-until-reset budget death.
        expect(
          isBudgetExhaustion(errorMsg('429: spending per minute exceeded')),
          isFalse,
        );
      },
    );

    test('only error stops classify', () {
      expect(
        isBudgetExhaustion(errorMsg('spending limit', stop: StopReason.stop)),
        isFalse,
      );
    });

    test('finishReasonRetryClass: budget wording is terminal regardless '
        'of wire form', () {
      // HTTP-level budget error (no finish_reason marker): still terminal.
      expect(
        finishReasonRetryClass(
          errorMsg('403: CodeMie monthly budget limit reached'),
        ),
        FinishReasonClass.terminal,
      );
      // A budget wording riding a finish_reason message.
      expect(
        finishReasonRetryClass(
          errorMsg('Provider finish_reason: insufficient_quota'),
        ),
        FinishReasonClass.terminal,
      );
    });
  });
}
