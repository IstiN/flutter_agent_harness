import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// THROWAWAY PROBE — which guard serves each corrupt-pin seed?
void main() {
  late MemoryExecutionEnv env;
  final ios = <FakeCliIO>[];
  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    ios.clear();
  });
  tearDown(() async {
    for (final io in ios) {
      await io.close();
    }
  });

  FakeCliIO freshIo() {
    final io = FakeCliIO();
    ios.add(io);
    return io;
  }

  Future<void> seedSession(String name) async {
    final first = AgentCli(
      config: AgentCliConfig(
        model: Model(
          id: 'start-model',
          api: 'test-api',
          provider: 'test-provider',
          baseUrl: 'https://example.test',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        apiKey: '',
        env: env,
        sessionRoot: '/sessions',
        sessionName: name,
      ),
      io: freshIo(),
      streamFunction: _singleTextResponse('ok'),
    );
    final run = first.run();
    ios.single.sendLine('hi');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    ios.single.sendLine('/exit');
    await run;
  }

  test('PROBE A: folder pin customProvider=gone-provider, no keys', () async {
    await seedSession('probe-a');
    await saveFolderModelState(
      env,
      sessionsRoot: '/sessions',
      cwd: '/work',
      providerKind: 'openai-completions',
      modelId: 'k3-256k',
      baseUrl: 'https://api.kimi.com/coding/v1',
      customProvider: 'gone-provider',
    );
    final resolver = ModelRolesResolver(
      config: ModelRolesConfig(
        roles: {
          'default': const [
            ModelRef(provider: 'anthropic', modelId: 'claude-a'),
          ],
        },
      ),
      secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
      streamFactory: (kind, apiKey) => _singleTextResponse('ok'),
    );
    final second = AgentCli(
      config: AgentCliConfig(
        model: Model(
          id: 'start-model',
          api: 'test-api',
          provider: 'test-provider',
          baseUrl: 'https://example.test',
          contextWindow: 100000,
          maxTokens: 4096,
        ),
        apiKey: '',
        env: env,
        sessionRoot: '/sessions',
        sessionName: 'probe-a',
        customProviders: twinRegistry(),
        secureKeys: SecureKeyCache(FakeSecureKeyStore()),
        modelRolesResolver: resolver,
      ),
      io: freshIo(),
      streamFunction: _singleTextResponse('ok'),
    );
    final io = ios.last;
    final run = second.run();
    io.sendLine('/exit');
    await run;
    // ignore: avoid_print
    print('=== PROBE A OUTPUT ===');
    // ignore: avoid_print
    print(io.out.toString());
    // ignore: avoid_print
    print('model=${second.agent.state.model.id} '
        'provider=${second.agent.state.model.provider}');
    final resolved = resolver.resolveRole('default');
    // ignore: avoid_print
    print('resolved=${resolved?.model.id} (${resolved?.model.provider})');
  });
}

Stream<String> _singleTextResponse(String text) async* {
  yield text;
}
