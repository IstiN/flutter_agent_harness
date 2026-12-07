import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart' show FakeSecureKeyStore, messageText;

AssistantMessage _msg(
  String modelId, {
  String text = '',
  StopReason stop = StopReason.stop,
  String? error,
}) {
  return AssistantMessage(
    content: text.isEmpty ? const [] : [TextContent(text: text)],
    api: 'anthropic-messages',
    provider: 'anthropic',
    model: modelId,
    usage: Usage.zero,
    stopReason: stop,
    errorMessage: error,
    timestamp: DateTime.utc(2026),
  );
}

List<AssistantMessageEvent> _textTurn(String modelId, String text) {
  final empty = _msg(modelId);
  final full = _msg(modelId, text: text);
  return [
    StartEvent(partial: empty),
    TextStartEvent(contentIndex: 0, partial: empty),
    TextDeltaEvent(contentIndex: 0, delta: text, partial: full),
    DoneEvent(reason: StopReason.stop, message: full),
  ];
}

List<AssistantMessageEvent> _rateLimitTurn(String modelId) {
  return [
    StartEvent(partial: _msg(modelId)),
    ErrorEvent(
      reason: StopReason.error,
      error: _msg(modelId, stop: StopReason.error, error: '429: rate limited'),
    ),
  ];
}

/// Scripted `streamFactory` for the resolver: turns per model id.
class _RolesFactory {
  final Map<String, List<List<AssistantMessageEvent>>> scripts;
  final calls = <String>[];
  final contexts = <Context>[];
  // The endpoint FAMILY each request went to (the streamFactory kind) —
  // the provider-level half of the AC7 egress ledger.
  final kinds = <String>[];

  _RolesFactory(this.scripts);

  StreamFunction call(String kind, String apiKey) {
    return (model, context, {cancelToken}) {
      calls.add(model.id);
      kinds.add(kind);
      contexts.add(context);
      final queue = scripts[model.id];
      if (queue == null || queue.isEmpty) {
        throw StateError('no scripted turn for ${model.id}');
      }
      final stream = AssistantMessageEventStream();
      for (final event in queue.removeAt(0)) {
        stream.push(event);
      }
      stream.end();
      return stream;
    };
  }
}

class _FakeCliIO implements CliIO {
  @override
  int columns = 80;

  @override
  int rows = 24;

  final _lines = StreamController<String>();
  final _interrupts = StreamController<void>.broadcast();
  final _keys = StreamController<KeyEvent>.broadcast();
  final out = StringBuffer();

  @override
  bool isInteractive = true;
  @override
  Stream<KeyEvent> get keys => _keys.stream;

  @override
  bool get supportsRawMode => false;

  @override
  Stream<String> get lines => _lines.stream;

  @override
  Stream<void> get interrupts => _interrupts.stream;

  @override
  void write(String text) => out.write(text);

  @override
  void writeln(String text) => out.write('$text\n');

  void sendLine(String line) => _lines.add(line);

  Future<void> close() async {
    unawaited(_lines.close());
    await _interrupts.close();
  }
}

Future<void> _waitFor(bool Function() condition, {String? reason}) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting: ${reason ?? 'condition'}');
}

const _placeholderModel = Model(
  id: 'placeholder',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

void main() {
  late MemoryExecutionEnv env;
  late _FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = _FakeCliIO();
  });

  tearDown(() => io.close());

  ModelRolesResolver resolverFor(
    _RolesFactory factory,
    Map<String, List<ModelRef>> roles,
  ) {
    return ModelRolesResolver(
      config: ModelRolesConfig(
        roles: roles,
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
      streamFactory: factory.call,
    );
  }

  AgentCli cliFor(
    ModelRolesResolver resolver, {
    CompactionEngine? compactionEngine,
  }) {
    return AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: 'unused',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        compactionEngine: compactionEngine,
      ),
      io: io,
    );
  }

  test('banner key status follows the resolved role provider', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'ok')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: 'unused',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        envVarIsSet: (_) => false,
      ),
      io: io,
    );
    final run = cli.run();

    await _waitFor(() => io.out.toString().contains('[Model]'));
    io.sendLine('/exit');
    await run;

    final output = io.out.toString();
    // The resolved provider is anthropic; the flag provider kind
    // (openai-completions) must not leak into the key status.
    expect(output, contains('claude-a (anthropic-messages)'));
    expect(output, contains('endpoint: https://api.anthropic.com'));
    expect(output, contains('key: no key set (want ANTHROPIC_API_KEY)'));
  });

  test(
    '/model shows the roles overview with the active chain position',
    () async {
      final factory = _RolesFactory({
        'claude-a': [_rateLimitTurn('claude-a')],
        'claude-b': [_textTurn('claude-b', 'backup took over')],
      });
      final resolver = resolverFor(factory, const {
        'default': [
          ModelRef(provider: 'anthropic', modelId: 'claude-a'),
          ModelRef(provider: 'anthropic', modelId: 'claude-b'),
        ],
        'smol': [ModelRef(provider: 'anthropic', modelId: 'claude-smol')],
      });
      final cli = cliFor(resolver);
      final run = cli.run();

      io.sendLine('/model');
      await _waitFor(
        () => io.out.toString().contains('anthropic/claude-smol'),
        reason: 'roles overview printed',
      );
      io.sendLine('go');
      await _waitFor(() => factory.calls.length == 2 && !cli.isBusy);
      io.sendLine('/model');
      await _waitFor(() => io.out.toString().contains('* anthropic/claude-b'));
      io.sendLine('/exit');
      await run;

      final output = io.out.toString();
      expect(output, contains('default:'));
      expect(output, contains('smol:'));
      // The fallback note was rendered during the run (no silent degrade).
      expect(
        output,
        contains(
          '[roles] rate limited on anthropic/claude-a — '
          'falling back to anthropic/claude-b',
        ),
      );
      expect(output, contains('backup took over'));
      expect(factory.calls, ['claude-a', 'claude-b']);
    },
  );

  test('/model <id> pins the default chain for the session', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'a')],
      'pinned-model': [_textTurn('pinned-model', 'pinned answer')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = cliFor(resolver);
    final run = cli.run();

    io.sendLine('/model pinned-model');
    await _waitFor(
      () => io.out.toString().contains('switched model to pinned-model'),
    );
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    expect(factory.calls, ['pinned-model']);
    expect(io.out.toString(), contains('pinned answer'));
  });

  test('compaction summarizes through the smol role', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'answer')],
      'claude-smol': [_textTurn('claude-smol', 'SMOL SUMMARY')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
      'smol': [ModelRef(provider: 'anthropic', modelId: 'claude-smol')],
    });
    // Issue #287: the smol-role summarizer ride is the classic rollback
    // engine's flow — pin it (structured's judge/checkpoint rides smol
    // too, but only once the transcript is over pressure).
    final cli = cliFor(resolver, compactionEngine: CompactionEngine.classic);
    final run = cli.run();

    io.sendLine('q');
    await _waitFor(() => factory.calls.length == 1 && !cli.isBusy);
    io.sendLine('/compact');
    await _waitFor(
      () => factory.calls.length == 2,
      reason: 'summarizer called',
    );
    await _waitFor(() => io.out.toString().contains('● compacted'));
    io.sendLine('/exit');
    await run;

    // The summary call went to the smol model, not the default chain.
    expect(factory.calls, ['claude-a', 'claude-smol']);
    expect(
      factory.contexts.last.systemPrompt,
      contains('context checkpoint assistant'),
    );
  });

  test('a resolver without a default role keeps the legacy wiring', () async {
    final factory = _RolesFactory({
      'claude-smol': [_textTurn('claude-smol', 'SMOL SUMMARY')],
    });
    final resolver = resolverFor(factory, const {
      'smol': [ModelRef(provider: 'anthropic', modelId: 'claude-smol')],
    });
    final legacyTurns = <List<AssistantMessageEvent>>[
      _textTurn('placeholder', 'legacy answer'),
    ];
    final legacyCalls = <String>[];
    AssistantMessageEventStream legacyStream(
      Model model,
      Context context, {
      CancelToken? cancelToken,
    }) {
      legacyCalls.add(model.id);
      final stream = AssistantMessageEventStream();
      for (final event in legacyTurns.removeAt(0)) {
        stream.push(event);
      }
      stream.end();
      return stream;
    }

    final cli = AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: 'unused',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        // Issue #287: pins the classic rollback's smol summarizer wiring.
        compactionEngine: CompactionEngine.classic,
      ),
      io: io,
      streamFunction: legacyStream,
    );
    final run = cli.run();

    io.sendLine('q');
    await _waitFor(() => legacyCalls.isNotEmpty && !cli.isBusy);
    io.sendLine('/compact');
    await _waitFor(() => factory.calls.isNotEmpty, reason: 'smol summarizer');
    await _waitFor(() => io.out.toString().contains('● compacted'));
    io.sendLine('/exit');
    await run;

    // User turns used the injected legacy stream; compaction used smol.
    expect(legacyCalls, ['placeholder']);
    expect(factory.calls, ['claude-smol']);
  });

  test('/provider pins the default chain to the new endpoint', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'proxied answer')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = cliFor(resolver);
    final run = cli.run();

    io.sendLine('/provider anthropic http://proxy.test:1');
    await _waitFor(
      () => io.out.toString().contains('switched provider to anthropic'),
    );
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    final output = io.out.toString();
    expect(
      output,
      contains(
        'switched provider to anthropic '
        '(endpoint: http://proxy.test:1)',
      ),
    );
    expect(output, contains('model unchanged: claude-a'));
    expect(cli.agent.state.model.baseUrl, 'http://proxy.test:1');
    expect(factory.calls, ['claude-a']);
    expect(output, contains('proxied answer'));
  });

  test('/provider with an explicit token in roles mode threads it through '
      'the resolver', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'a'), _textTurn('claude-a', 'b')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = cliFor(resolver);
    final run = cli.run();

    // The typed token joins the resolver's secrets and the pinned default
    // chain references it by NAME — the switch succeeds.
    io.sendLine('/provider anthropic http://proxy.test:1 some-token');
    await _waitFor(
      () => io.out.toString().contains('switched provider to anthropic'),
    );
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    final output = io.out.toString();
    expect(output, isNot(contains('explicit tokens are not supported')));
    expect(cli.agent.state.model.baseUrl, 'http://proxy.test:1');
    final chain = resolver.config.roles['default']!;
    expect(chain.first.baseUrl, 'http://proxy.test:1');
    // The key rides under the ENDPOINT-scoped name (never the catalog env
    // name — a kimi key must not shadow KIMI_API_KEY, and vice versa).
    expect(chain.first.apiKeyName, 'FA_KEY_PROXY_TEST_1');
    expect(output, isNot(contains('some-token')));
  });

  test('/provider without a token preserves the scoped key name on the '
      'pinned chain (the "key reset itself" regression)', () async {
    final factory = _RolesFactory({
      'placeholder': [_textTurn('placeholder', 'ok')],
    });
    final usedKeys = <String>[];
    StreamFunction recordingFactory(String kind, String apiKey) {
      usedKeys.add(apiKey);
      return factory.call(kind, apiKey);
    }

    // The user's setup: the default chain points at a kimi endpoint with a
    // provider-scoped store key.
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM_KIMI_IRA1',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'FA_KEY_API_KIMI_COM_KIMI_IRA1': 'kimi-key'},
      streamFactory: recordingFactory,
    );
    final cli = cliFor(resolver);
    final run = cli.run();

    // A provider switch WITHOUT a token (keep-current semantics) must not
    // drop the scoped key name — before the fix the pin lost apiKeyName and
    // the next turn fell back to the stale catalog env key (401).
    io.sendLine('/provider openai https://api.kimi.com/coding/v1');
    await _waitFor(
      () => io.out.toString().contains('switched provider to openai'),
    );
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    final chain = resolver.config.roles['default']!;
    expect(chain.first.apiKeyName, 'FA_KEY_API_KIMI_COM_KIMI_IRA1');
    expect(usedKeys, ['kimi-key']);
  });

  test('/provider reports a clean error when no key resolves', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'a')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = cliFor(resolver);
    final run = cli.run();

    // GOOGLE_API_KEY is absent from the resolver's secrets snapshot.
    io.sendLine('/provider google');
    await _waitFor(() => io.out.toString().contains('cannot switch provider'));
    io.sendLine('/exit');
    await run;

    expect(io.out.toString(), contains('GOOGLE_API_KEY'));
  });

  test('failed /provider pin is atomic — zero old-provider requests for the '
      'failed selection, both identities named (gh-261 AC1/E5)', () async {
    // The owner's incident shape: kimi_ira active, an explicit selection
    // of a provider whose credential cannot resolve.
    final factory = _RolesFactory({
      'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi answer')],
    });
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'FA_KEY_API_KIMI_COM': 'kimi-key'},
      streamFactory: factory.call,
    );
    final cli = cliFor(resolver);
    final run = cli.run();

    // The selected provider (google) has no resolvable key: the switch
    // must fail naming the SELECTED and the STILL-ACTIVE identities.
    io.sendLine('/provider google');
    await _waitFor(() => io.out.toString().contains('cannot switch provider'));
    await _waitFor(
      () => io.out.toString().contains('still active: openai/kimi-for-coding'),
    );
    // AC1: the failed attempt never reports the selected provider active.
    expect(io.out.toString(), isNot(contains('switched provider to google')));

    // E5: a deliberate send on the retained old binding rides the OLD
    // provider under its real identity — zero requests were made for the
    // failed selection.
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    expect(factory.calls, ['kimi-for-coding']);
    // Atomic across persistence: the resolver config still holds the OLD
    // chain and the role was never marked runtime-pinned by the failure.
    final chain = resolver.config.roles['default']!;
    expect(chain.first.modelId, 'kimi-for-coding');
    expect(chain.first.apiKeyName, 'FA_KEY_API_KIMI_COM');
    expect(resolver.config.runtimePinned.contains('default'), isFalse);
  });

  test('/provider while a run streams is refused — the in-flight turn keeps '
      'its identity and no switch lands mid-run (gh-2661 AC4/IT-4)', () async {
    // A HELD-OPEN turn: the stream stays live until the test releases it,
    // so the switch genuinely races a streaming run (the scripted
    // _RolesFactory turns settle synchronously).
    final heldOpen = Completer<void>();
    final calls = <String>[];
    StreamFunction heldTurnFactory(String kind, String apiKey) {
      return (model, context, {cancelToken}) {
        calls.add(model.id);
        final events = _textTurn(model.id, '${model.id} answer');
        final stream = AssistantMessageEventStream();
        stream.push(events.first);
        heldOpen.future.then((_) {
          for (final event in events.skip(1)) {
            stream.push(event);
          }
          stream.end();
        });
        return stream;
      };
    }

    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {
        'FA_KEY_API_KIMI_COM': 'kimi-key',
        'ANTHROPIC_API_KEY': 'test-key',
      },
      streamFactory: heldTurnFactory,
    );
    final cli = cliFor(resolver);
    final run = cli.run();

    // The switch arrives while the old provider's run is streaming: it
    // must be REFUSED (the startRun busy convention) — a mid-run swap
    // would append the new identity's model_change record while the old
    // stream is still live, and every late old-stream event would land
    // AFTER it (the AC4 zombie).
    io.sendLine('go');
    await _waitFor(() => calls.isNotEmpty && cli.isBusy);
    io.sendLine('/provider anthropic');
    await _waitFor(
      () => io.out.toString().contains('a run is already streaming'),
    );
    // The refusal printed while the run was STILL streaming, and the
    // switch did not land: release the turn and settle.
    heldOpen.complete();
    await _waitFor(() => !cli.isBusy);
    io.sendLine('/exit');
    await run;

    // The turn served the OLD binding; the switch never landed mid-run.
    expect(calls, ['kimi-for-coding']);
    expect(cli.agent.state.model.id, 'kimi-for-coding');
    expect(io.out.toString(), isNot(contains('switched provider to')));
  });

  test('/model while a run streams is refused — no mid-run model_change '
      '(gh-2661 AC4/IT-4)', () async {
    final heldOpen = Completer<void>();
    final calls = <String>[];
    StreamFunction heldTurnFactory(String kind, String apiKey) {
      return (model, context, {cancelToken}) {
        calls.add(model.id);
        final events = _textTurn(model.id, '${model.id} answer');
        final stream = AssistantMessageEventStream();
        stream.push(events.first);
        heldOpen.future.then((_) {
          for (final event in events.skip(1)) {
            stream.push(event);
          }
          stream.end();
        });
        return stream;
      };
    }

    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'FA_KEY_API_KIMI_COM': 'kimi-key'},
      streamFactory: heldTurnFactory,
    );
    final cli = cliFor(resolver);
    final run = cli.run();

    // The same-provider re-pin swaps the live stream and appends
    // model_change — it must wait out the stream like every other switch.
    io.sendLine('go');
    await _waitFor(() => calls.isNotEmpty && cli.isBusy);
    io.sendLine('/model kimi-for-coding');
    await _waitFor(
      () => io.out.toString().contains('a run is already streaming'),
    );
    heldOpen.complete();
    await _waitFor(() => !cli.isBusy);
    io.sendLine('/exit');
    await run;

    expect(calls, ['kimi-for-coding']);
    expect(io.out.toString(), isNot(contains('switched model to')));
  });

  test('egress: a failed selection sends zero requests and leaks no '
      'credential; the canary reaches only the real serving provider '
      '(gh-2661 AC7/REG-2, IT layer)', () async {
    final factory = _RolesFactory({
      'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi answer')],
      'claude-a': [_textTurn('claude-a', 'claude answer')],
    });
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      // Sentinel credential VALUES: no diagnostic may ever echo them.
      secrets: const {
        'FA_KEY_API_KIMI_COM': 'sentinel-kimi-2661',
        'ANTHROPIC_API_KEY': 'sentinel-anthropic-2661',
      },
      streamFactory: factory.call,
    );
    final cli = cliFor(resolver);
    final run = cli.run();

    // FAILED selection: google has no resolvable key. The attempt makes
    // ZERO model requests — nothing reaches kimi's or google's endpoint.
    io.sendLine('/provider google');
    await _waitFor(() => io.out.toString().contains('cannot switch provider'));
    // REG-2: the diagnostic names the missing key NAME, never a value.
    expect(io.out.toString(), contains('GOOGLE_API_KEY'));
    expect(io.out.toString(), isNot(contains('sentinel-kimi-2661')));
    expect(io.out.toString(), isNot(contains('sentinel-anthropic-2661')));
    expect(factory.calls, isEmpty);

    // E5/AC7: a deliberate send on the retained old binding carries the
    // prompt canary to the REAL old provider only — the failed selection
    // never saw session bytes.
    io.sendLine('gh-2661-canary turn');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);

    // SUCCESS control: the usable switch serves exactly the selected
    // provider; the old fake receives nothing further.
    io.sendLine('/provider anthropic');
    await _waitFor(
      () => io.out.toString().contains('switched provider to anthropic'),
    );
    io.sendLine('second canary turn');
    await _waitFor(() => factory.calls.length == 2 && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    // The first send rode the REAL old binding (kind openai/kimi); the
    // successful switch then served the SELECTED provider (anthropic) —
    // the old fake received nothing further.
    expect(factory.calls, hasLength(2));
    expect(factory.kinds, ['openai-completions', 'anthropic']);
    final canaries = factory.contexts.first.messages
        .whereType<UserMessage>()
        .map(messageText)
        .where((text) => text.contains('gh-2661-canary turn'));
    expect(canaries, isNotEmpty);
  });

  test('/model of a models: custom definition whose key cannot resolve '
      'fails atomically — both identities named (gh-2661 /model failure '
      'path, AC1; hosted defaults keep the loud refusal — gh-2660)', () async {
    final factory = _RolesFactory({
      'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi answer')],
    });
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'FA_KEY_API_KIMI_COM': 'kimi-key'},
      streamFactory: factory.call,
    );
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: '',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        modelsConfig: ModelsConfig(
          custom: {
            'small-local': const CustomModelDefinition(
              provider: 'google',
              // The HOSTED DEFAULT endpoint: gh-2660's keyless-by-design
              // inference is deliberately confined to non-default
              // endpoints — a hosted catalog default's missing-key
              // refusal stays loud (gh-2661's failure must not be
              // absorbed into a keyless pin).
              baseUrl: 'https://generativelanguage.googleapis.com/v1beta',
              model: 'gemini-x',
            ),
          },
        ),
      ),
      io: io,
    );
    final run = cli.run();

    // The custom pick cannot resolve its key: the failure names the
    // SELECTED definition and the STILL-ACTIVE kimi identity, and nothing
    // was sent anywhere.
    io.sendLine('/model small-local');
    await _waitFor(() => io.out.toString().contains('cannot switch model'));
    await _waitFor(
      () => io.out.toString().contains('still active: openai/kimi-for-coding'),
    );
    io.sendLine('/exit');
    await run;

    // Atomic: the kimi pin is untouched, no request left the process.
    final chain = resolver.config.roles['default']!;
    expect(chain.single.modelId, 'kimi-for-coding');
    expect(chain.single.apiKeyName, 'FA_KEY_API_KIMI_COM');
    expect(factory.calls, isEmpty);
  });

  test('/model onto a non-default endpoint with no key pins KEYLESS and '
      'serves exactly that selection (gh-2660 E5 × gh-2661 AC2 merged '
      'contract)', () async {
    final factory = _RolesFactory({
      'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi answer')],
      'gemini-x': [_textTurn('gemini-x', 'gemini answer')],
    });
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: const {
          'default': [
            ModelRef(
              provider: 'openai',
              modelId: 'kimi-for-coding',
              baseUrl: 'https://api.kimi.com/coding/v1',
              apiKeyName: 'FA_KEY_API_KIMI_COM',
            ),
          ],
        },
        retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
      ),
      secrets: const {'FA_KEY_API_KIMI_COM': 'kimi-key'},
      streamFactory: factory.call,
    );
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: '',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        modelsConfig: ModelsConfig(
          custom: {
            'ollama-local': const CustomModelDefinition(
              provider: 'google',
              // A NON-default endpoint with no credential anywhere:
              // gh-2660 records the KEYLESS-by-design pin (deliberate
              // keyless intent), and gh-2661's skip-into-the-keyed-
              // sibling fallback can never fire — the selection either
              // serves THIS endpoint or fails visibly.
              baseUrl: 'http://127.0.0.1:11434/v1',
              model: 'gemini-x',
            ),
          },
        ),
      ),
      io: io,
    );
    final run = cli.run();

    io.sendLine('/model ollama-local');
    await _waitFor(() => io.out.toString().contains('gemini-x'));
    io.sendLine('merged-contract canary turn');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    // The keyless pin replaced the kimi chain and the turn reached the
    // SELECTED definition's kind (google) — never the unselected kimi.
    final chain = resolver.config.roles['default']!;
    expect(chain.single.modelId, 'gemini-x');
    expect(chain.single.keyless, isTrue);
    expect(chain.single.apiKeyName, isNull);
    expect(factory.calls, hasLength(1));
    expect(factory.kinds, ['google']);
    expect(
      factory.contexts.first.messages
          .whereType<UserMessage>()
          .map(messageText)
          .where((text) => text.contains('merged-contract canary turn')),
      isNotEmpty,
    );
  });

  test('/provider custom in roles mode still asks for the key', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'proxied answer')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final cli = cliFor(resolver);
    final run = cli.run();

    io.sendLine('/provider custom');
    await _waitFor(() => io.out.toString().contains('type a number:'));
    io.sendLine('2');
    await _waitFor(() => io.out.toString().contains('base URL (empty ='));
    io.sendLine('http://127.0.0.1:1');
    await _waitFor(() => io.out.toString().contains('provider name (empty ='));
    io.sendLine('');
    // Roles mode notes the env fallback but STILL asks; an empty answer
    // resolves from the environment.
    await _waitFor(
      () => io.out.toString().contains('roles mode: an empty key resolves'),
    );
    await _waitFor(
      () => io.out.toString().contains('API key (empty for none):'),
    );
    io.sendLine('');
    await _waitFor(() => io.out.toString().contains('model id (empty keeps'));
    io.sendLine('claude-a');
    await _waitFor(
      () => io.out.toString().contains('switched provider to anthropic'),
    );
    io.sendLine('go');
    await _waitFor(() => factory.calls.isNotEmpty && !cli.isBusy);
    io.sendLine('/exit');
    await run;

    final output = io.out.toString();
    expect(output, contains('API key (empty for none):'));
    expect(cli.agent.state.model.baseUrl, 'http://127.0.0.1:1');
    expect(factory.calls, ['claude-a']);
    expect(output, contains('proxied answer'));
  });

  test('/provider custom in roles mode stores a typed key', () async {
    final factory = _RolesFactory({
      'claude-a': [_textTurn('claude-a', 'proxied answer')],
    });
    final resolver = resolverFor(factory, const {
      'default': [ModelRef(provider: 'anthropic', modelId: 'claude-a')],
    });
    final registry = CustomProviderRegistry([]);
    final store = FakeSecureKeyStore();
    final cache = SecureKeyCache(store);
    await cache.probe();
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _placeholderModel,
        apiKey: 'unused',
        env: env,
        sessionRoot: '/sessions',
        modelRolesResolver: resolver,
        customProviders: registry,
        secureKeys: cache,
        envVarValue: (_) => null,
      ),
      io: io,
    );
    final run = cli.run();

    io.sendLine('/provider custom');
    await _waitFor(() => io.out.toString().contains('type a number:'));
    io.sendLine('2'); // anthropic-like
    await _waitFor(() => io.out.toString().contains('base URL (empty ='));
    io.sendLine('http://127.0.0.1:1');
    await _waitFor(() => io.out.toString().contains('provider name (empty ='));
    io.sendLine('my-proxy');
    await _waitFor(
      () => io.out.toString().contains('API key (empty for none):'),
    );
    io.sendLine('sk-typed-in-roles-mode');
    await _waitFor(() => io.out.toString().contains('model id (empty keeps'));
    io.sendLine('claude-a');
    await _waitFor(
      () => io.out.toString().contains('switched provider to anthropic'),
    );
    io.sendLine('/exit');
    await run;

    // The typed key landed in the secure store under the entry's key name.
    final entry = registry.find('my-proxy')!;
    expect(entry.keyName, isNotNull);
    expect(store.map[entry.keyName], 'sk-typed-in-roles-mode');
    expect(io.out.toString(), isNot(contains('sk-typed-in-roles-mode')));
  });

  group('gh-2660 — keyless custom entry survives a roles-mode switch', () {
    /// The owner's shape: `kimi_ira` serves from a scoped store key and a
    /// saved custom `local` entry (OpenAI-compatible, no credential) waits.
    /// Records every (model, key) pair the scripted stream factory saw.
    ({
      AgentCli cli,
      ModelRolesResolver resolver,
      List<String> models,
      List<String> keys,
    })
    kimiActiveWithLocalEntry({
      Map<String, List<List<AssistantMessageEvent>>> scripts = const {},
      CustomProviderRegistry? registryOverride,
      ModelsConfig? modelsConfig,
    }) {
      final models = <String>[];
      final keys = <String>[];
      StreamFunction factory(String kind, String apiKey) {
        return (model, context, {cancelToken}) {
          models.add(model.id);
          keys.add(apiKey);
          final stream = AssistantMessageEventStream();
          for (final event in (scripts[model.id] ?? const []).removeAt(0)) {
            stream.push(event);
          }
          stream.end();
          return stream;
        };
      }

      final resolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: const {
            'default': [
              ModelRef(
                provider: 'openai',
                modelId: 'kimi-for-coding',
                baseUrl: 'https://api.kimi.com/coding/v1',
                apiKeyName: 'FA_KEY_API_KIMI_COM_KIMI_IRA1',
              ),
            ],
          },
          retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
        ),
        secrets: const {'FA_KEY_API_KIMI_COM_KIMI_IRA1': 'kimi-key'},
        streamFactory: factory,
      );
      final registry =
          registryOverride ??
          CustomProviderRegistry([
            CustomProviderEntry(
              name: 'local',
              apiType: 'openai',
              baseUrl: 'http://127.0.0.1:800/v1',
              modelId: 'llama3',
            ),
          ]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: _placeholderModel,
          apiKey: '',
          env: env,
          sessionRoot: '/sessions',
          modelRolesResolver: resolver,
          customProviders: registry,
          modelsConfig: modelsConfig,
          envVarValue: (_) => null,
        ),
        io: io,
      );
      return (cli: cli, resolver: resolver, models: models, keys: keys);
    }

    test(
      'IT-1: /provider local pins keyless and kimi_ira is never called',
      () async {
        final fixture = kimiActiveWithLocalEntry(
          scripts: {
            'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi')],
            'llama3': [_textTurn('llama3', 'local')],
          },
        );
        final run = fixture.cli.run();

        io.sendLine('/provider local');
        await _waitFor(
          () => io.out.toString().contains('switched provider to openai'),
          reason: 'keyless switch success line',
        );
        io.sendLine('go');
        await _waitFor(
          () => fixture.models.isNotEmpty && !fixture.cli.isBusy,
          reason: 'first turn served',
        );
        io.sendLine('/exit');
        await run;

        // AC1: exactly the local binding serves — its own endpoint, its own
        // model, the EMPTY credential.
        expect(
          fixture.cli.agent.state.model.baseUrl,
          'http://127.0.0.1:800/v1',
        );
        expect(fixture.cli.agent.state.model.id, 'llama3');
        expect(fixture.models, [
          'llama3',
        ], reason: 'kimi_ira must receive zero calls');
        expect(fixture.keys, [
          '',
        ], reason: 'the keyless pin serves the empty credential');
        final chain = fixture.resolver.config.roles['default']!;
        expect(chain.first.baseUrl, 'http://127.0.0.1:800/v1');
        expect(chain.first.modelId, 'llama3');
        expect(
          chain.first.apiKeyName,
          isNull,
          reason: 'keyless and apiKeyName are mutually exclusive',
        );
        expect(chain.first.keyless, isTrue);
        expect(io.out.toString(), isNot(contains('cannot switch provider')));
      },
    );

    test('AC3: a keyed-missing switch fails loudly and stays atomic', () async {
      final fixture = kimiActiveWithLocalEntry(
        scripts: {
          'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi')],
          'keyed-model': [_textTurn('keyed-model', 'never')],
        },
        registryOverride: CustomProviderRegistry([
          // A KEYED entry whose store slot is empty: never converts to
          // keyless — the switch fails visibly and the old binding stays.
          CustomProviderEntry(
            name: 'keyed',
            apiType: 'openai',
            baseUrl: 'http://127.0.0.1:900/v1',
            modelId: 'keyed-model',
            keyName: 'FA_KEY_KEYED_SLOT',
          ),
          CustomProviderEntry(
            name: 'local',
            apiType: 'openai',
            baseUrl: 'http://127.0.0.1:800/v1',
            modelId: 'llama3',
          ),
        ]),
      );
      final run = fixture.cli.run();

      io.sendLine('/provider keyed');
      await _waitFor(
        () => io.out.toString().contains('cannot switch provider'),
        reason: 'visible keyed-missing failure',
      );
      io.sendLine('go');
      await _waitFor(
        () => fixture.models.isNotEmpty && !fixture.cli.isBusy,
        reason: 'the old binding still serves',
      );
      io.sendLine('/exit');
      await run;

      final output = io.out.toString();
      expect(
        output,
        isNot(contains('switched provider to openai')),
        reason: 'no false success',
      );
      final chain = fixture.resolver.config.roles['default']!;
      expect(
        chain.first.baseUrl,
        'https://api.kimi.com/coding/v1',
        reason: 'the pin is unchanged',
      );
      expect(fixture.models, [
        'kimi-for-coding',
      ], reason: 'no silent fallback request to the next provider');
      expect(fixture.keys, ['kimi-key']);
    });

    test('review rework: an explicit keyless marker wins even on the '
        'hosted default endpoint', () async {
      final fixture = kimiActiveWithLocalEntry(
        scripts: {
          'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi')],
          'gpt-5': [_textTurn('gpt-5', 'default-endpoint answer')],
        },
        registryOverride: CustomProviderRegistry([
          // A deliberate keyless save whose baseUrl IS the openai spec's
          // default endpoint. The default-endpoint guard applies to
          // INFERENCE only — a recorded intent wins.
          CustomProviderEntry(
            name: 'local',
            apiType: 'openai',
            baseUrl: 'https://api.openai.com/v1',
            modelId: 'gpt-5',
            keyless: true,
          ),
        ]),
      );
      final run = fixture.cli.run();

      io.sendLine('/provider local');
      await _waitFor(
        () => io.out.toString().contains('switched provider to openai'),
      );
      io.sendLine('go');
      await _waitFor(
        () => fixture.models.contains('gpt-5') && !fixture.cli.isBusy,
      );
      io.sendLine('/exit');
      await run;

      final chain = fixture.resolver.config.roles['default']!;
      expect(chain.first.modelId, 'gpt-5');
      expect(chain.first.baseUrl, 'https://api.openai.com/v1');
      expect(chain.first.keyless, isTrue);
      expect(chain.first.apiKeyName, isNull);
      expect(
        fixture.keys,
        [''],
        reason:
            'the hosted default never lends its env key to a marked '
            'keyless entry',
      );
    });

    test('IT-1b: /model on an active keyless pin re-pins keyless', () async {
      final fixture = kimiActiveWithLocalEntry(
        scripts: {
          'llama3': [_textTurn('llama3', 'local')],
          'llama3-70b': [_textTurn('llama3-70b', 'local-big')],
        },
      );
      final run = fixture.cli.run();

      io.sendLine('/provider local');
      await _waitFor(
        () => io.out.toString().contains('switched provider to openai'),
      );
      io.sendLine('/model llama3-70b');
      await _waitFor(
        () => io.out.toString().contains('switched model to llama3-70b'),
        reason: 'a same-endpoint model switch keeps the keyless binding',
      );
      io.sendLine('go');
      await _waitFor(
        () => fixture.models.contains('llama3-70b') && !fixture.cli.isBusy,
      );
      io.sendLine('/exit');
      await run;

      final chain = fixture.resolver.config.roles['default']!;
      expect(chain.first.modelId, 'llama3-70b');
      expect(chain.first.baseUrl, 'http://127.0.0.1:800/v1');
      expect(chain.first.keyless, isTrue);
      expect(chain.first.apiKeyName, isNull);
      expect(fixture.models, [
        'llama3-70b',
      ], reason: 'no provider call served the switch itself');
      expect(fixture.keys, [
        '',
      ], reason: 'no secret material may appear on the keyless re-pin');
    });

    test('IT-1c: /model <models: def> onto a keyless local endpoint '
        'pins keyless', () async {
      final fixture = kimiActiveWithLocalEntry(
        scripts: {
          'llama3-70b': [_textTurn('llama3-70b', 'local-big')],
        },
        modelsConfig: ModelsConfig(
          custom: {
            'local-big': const CustomModelDefinition(
              provider: 'openai',
              baseUrl: 'http://127.0.0.1:800/v1',
              model: 'llama3-70b',
            ),
          },
        ),
      );
      final run = fixture.cli.run();

      io.sendLine('/model local-big');
      await _waitFor(
        () => io.out.toString().contains('switched model to local-big'),
        reason: 'the keyless custom model switch must succeed',
      );
      io.sendLine('go');
      await _waitFor(
        () => fixture.models.contains('llama3-70b') && !fixture.cli.isBusy,
      );
      io.sendLine('/exit');
      await run;

      final chain = fixture.resolver.config.roles['default']!;
      expect(chain.first.modelId, 'llama3-70b');
      expect(chain.first.baseUrl, 'http://127.0.0.1:800/v1');
      expect(chain.first.keyless, isTrue);
      expect(chain.first.apiKeyName, isNull);
      expect(fixture.models, [
        'llama3-70b',
      ], reason: 'kimi_ira receives zero calls');
      expect(fixture.keys, ['']);
    });

    test('T3: an empty-token wizard save writes the keyless marker and the '
        'next switch pins keyless even over a stale sentinel', () async {
      // The wizard flow (roles mode): add provider with an EMPTY key.
      final registry = CustomProviderRegistry([]);
      final store = FakeSecureKeyStore()
        // A stale sentinel under the endpoint's deterministic slot: the
        // deliberate keyless save must ignore it (AC2/E1).
        ..map['FA_KEY_127_0_0_1_1'] = 'sentinel-stale';
      final cache = SecureKeyCache(store);
      await cache.probe();
      final scripts = <String, List<List<AssistantMessageEvent>>>{
        'kimi-for-coding': [_textTurn('kimi-for-coding', 'kimi')],
        'llama3': [_textTurn('llama3', 'local')],
      };
      final models = <String>[];
      final keys = <String>[];
      StreamFunction factory(String kind, String apiKey) {
        return (model, context, {cancelToken}) {
          models.add(model.id);
          keys.add(apiKey);
          final stream = AssistantMessageEventStream();
          for (final event in (scripts[model.id] ?? const []).removeAt(0)) {
            stream.push(event);
          }
          stream.end();
          return stream;
        };
      }

      final resolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: const {
            'default': [
              ModelRef(
                provider: 'openai',
                modelId: 'kimi-for-coding',
                baseUrl: 'https://api.kimi.com/coding/v1',
                apiKeyName: 'FA_KEY_API_KIMI_COM_KIMI_IRA1',
              ),
            ],
          },
          retry: const ModelRolesRetryPolicy(retriesPerEntry: 0),
        ),
        secrets: const {'FA_KEY_API_KIMI_COM_KIMI_IRA1': 'kimi-key'},
        streamFactory: factory,
      );
      final cli = AgentCli(
        config: AgentCliConfig(
          model: _placeholderModel,
          apiKey: '',
          env: env,
          sessionRoot: '/sessions',
          modelRolesResolver: resolver,
          customProviders: registry,
          secureKeys: cache,
          envVarValue: (_) => null,
        ),
        io: io,
      );
      final run = cli.run();

      io.sendLine('/provider custom');
      await _waitFor(() => io.out.toString().contains('type a number:'));
      io.sendLine('1'); // openai-like
      await _waitFor(() => io.out.toString().contains('base URL (empty ='));
      io.sendLine('http://127.0.0.1:1');
      await _waitFor(
        () => io.out.toString().contains('provider name (empty ='),
      );
      io.sendLine('local');
      await _waitFor(() => io.out.toString().contains('API key (empty for'));
      io.sendLine('');
      await _waitFor(() => io.out.toString().contains('model id (empty keeps'));
      io.sendLine('llama3');
      await _waitFor(
        () => io.out.toString().contains('switched provider to openai'),
        reason: 'the keyless wizard switch succeeds',
      );
      io.sendLine('/exit');
      await run;

      // The save wrote the DELIBERATE keyless marker.
      final entry = registry.find('local')!;
      expect(entry.keyName, isNull);
      expect(entry.keyless, isTrue);
      // The immediate post-save pin is keyless — the stale sentinel under
      // the endpoint slot never reached the adapter or the output.
      final chain = resolver.config.roles['default']!;
      expect(chain.first.keyless, isTrue);
      expect(chain.first.apiKeyName, isNull);
      expect(chain.first.baseUrl, 'http://127.0.0.1:1');
      expect(io.out.toString(), isNot(contains('sentinel-stale')));
    });
  });
}
