import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// gh-2602 review rework — the incident's own path: the folder-state
/// restore (`model-state.json`).
///
/// The PR's writers and the resolver heal the ROLES chain, but a legacy
/// (non-roles) resume still restored `providerKind: openai-completions`
/// straight from the folder state onto a Copilot host: the plain-OpenAI
/// adapter served the valid `ghu_` token as a static Bearer (no
/// `copilot_internal/v2/token` exchange) and every boot re-poisoned the
/// persisted state. These tests pin the healed restore: the kind is
/// mapped (entry `apiType`, else the Copilot credential rule) BEFORE the
/// binding applies, the healed kind is persisted back into the folder
/// state, and non-Copilot states stay byte-identical.
void main() {
  late MemoryExecutionEnv env;
  final ios = <FakeCliIO>[];

  const enterpriseUrl = 'https://api.enterprise.githubcopilot.com';
  const copilotKeyName = 'FA_KEY_COPILOT_COPILOT_WORK';
  const typoHostUrl = 'https://notgithubcopilot.com/v1';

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

  Model launchModel(String id) => Model(
    id: id,
    api: 'test-api',
    provider: 'test-provider',
    baseUrl: 'https://example.test',
    contextWindow: 100000,
    maxTokens: 4096,
  );

  /// A mock Copilot backend: the token exchange on api.github.com (the
  /// request the plain-OpenAI adapter NEVER makes) plus a minimal
  /// OpenAI-completions SSE body for the chat POST. Records every request
  /// so tests can assert the exchange ran.
  (http.Client, List<http.BaseRequest>) mockCopilotBackend() {
    final requests = <http.BaseRequest>[];
    final client = http_testing.MockClient.streaming((request, body) async {
      requests.add(request);
      if (request.url.host == 'api.github.com') {
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'token': 'cop-1',
                'expires_at':
                    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 1800,
                'refresh_in': 1500,
              }),
            ),
          ),
          200,
        );
      }
      const sse =
          'data: {"id":"c","choices":[{"delta":{"content":"ok"}}]}\n\n'
          'data: {"id":"c","choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
          'data: [DONE]\n\n';
      return http.StreamedResponse(
        Stream.value(utf8.encode(sse)),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    return (client, requests);
  }

  CustomProviderRegistry registry({
    String apiType = 'openai',
    String baseUrl = enterpriseUrl,
    String keyName = copilotKeyName,
  }) => CustomProviderRegistry([
    CustomProviderEntry(
      name: 'copilot-work',
      apiType: apiType,
      baseUrl: baseUrl,
      modelId: 'gemini-4-carbon',
      keyName: keyName,
    ),
  ]);

  // A DISTINCT token value per test: the stream half caches one
  // CopilotTokenManager per github token (per-token registry), so a
  // shared value would route the exchange into an earlier test's mock.
  Future<SecureKeyCache> keysWithGhuToken(String token) async {
    final keys = FakeSecureKeyStore()..map[copilotKeyName] = token;
    final secureKeys = SecureKeyCache(keys);
    await secureKeys.preload(keys.map.keys.toList());
    return secureKeys;
  }

  Future<String?> stateFileBytes() async => (await env.readTextFile(
    '/sessions/${encodeSessionCwd('/work')}/model-state.json',
  )).valueOrNull;

  Future<void> seedSession(String name) async {
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final session = await repo.create(
      JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
    );
    await session.appendSessionName(name);
    await session.appendMessage(UserMessage.text('hello from $name'));
  }

  /// Boot 2: resume [name] on the legacy (non-roles) wiring, with the
  /// catalog stream built for real — [kindsAsked] records the kinds the
  /// restore asked for, requests every wire request the serving turn made.
  Future<(FakeCliIO, int)> resumeWith({
    required String name,
    http.Client? client,
    List<String> kindsAsked = const [],
    CustomProviderRegistry? customProviders,
    SecureKeyCache? secureKeys,
  }) async {
    final second = AgentCli(
      config: AgentCliConfig(
        model: launchModel('other-model'),
        apiKey: 'sk-test',
        env: env,
        sessionRoot: '/sessions',
        sessionName: name,
        envVarValue: (_) => null,
        customProviders: customProviders,
        secureKeys: secureKeys,
        catalogStreamOverride: (kind, key) {
          kindsAsked.add(kind);
          return providerStreamFunction(kind, key, httpClient: client);
        },
      ),
      io: freshIo(),
      streamFunction: FakeStreamFunction([textTurn('unused')]).call,
    );
    final io = ios.last;
    final run = second.run();
    await io.out.waitUntilContains('restored ');
    io.sendLine('hi');
    await io.out.waitUntilContains('ok');
    io.sendLine('/exit');
    await run;
    return (io, ios.indexOf(io));
  }

  test(
    'BLOCKING repro: the incident folder state resumes through the '
    'Copilot token exchange and rewrites the state to copilot',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      await seedSession('incident');
      // The v1.0.823 poisoned triple: a generic kind + a Copilot host,
      // pinned to a saved entry whose own apiType is generic openai.
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gemini-4-carbon',
        baseUrl: enterpriseUrl,
        customProvider: 'copilot-work',
      );

      final (client, requests) = mockCopilotBackend();
      final kindsAsked = <String>[];
      final (io, _) = await resumeWith(
        name: 'incident',
        client: client,
        kindsAsked: kindsAsked,
        customProviders: registry(apiType: 'openai'),
        secureKeys: await keysWithGhuToken('ghu_test_incident'),
      );

      // The restore served through the COPILOT adapter — the exchange ran
      // (the plain-OpenAI adapter never makes this request).
      expect(kindsAsked, contains('copilot'), reason: 'the healed kind');
      expect(
        requests.any(
          (request) =>
              request.url.toString() == copilotTokenExchangeUrl ||
              (request.url.host == 'api.github.com' &&
                  request.url.path.contains('copilot_internal/v2/token')),
        ),
        isTrue,
        reason: 'MockClient sees copilot_internal/v2/token',
      );
      // The restore said so with the healed kind…
      expect(io.out.toString(), contains('restored gemini-4-carbon (copilot)'));
      // …and the persisted folder state converged — no re-poison on the
      // next boot.
      final state = await loadFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
      );
      expect(state!.providerKind, 'copilot');
      expect(state.customProvider, 'copilot-work');
    },
  );

  test(
    'endpoint-keyed Copilot state (no entry pin) heals via the host '
    'rule and persists the healed kind',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      await seedSession('endpoint-keyed');
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gemini-4-carbon',
        baseUrl: enterpriseUrl,
      );

      final (client, requests) = mockCopilotBackend();
      final kindsAsked = <String>[];
      final (io, _) = await resumeWith(
        name: 'endpoint-keyed',
        client: client,
        kindsAsked: kindsAsked,
        // The host-scoped key slot holds the ghu token (a `/provider add`
        // without a saved entry still stores the key under FA_KEY_<HOST>).
        secureKeys: await ((() async {
          final keys = FakeSecureKeyStore()
            ..map[CustomProviderRegistry.keyNameFor(enterpriseUrl)] =
                'ghu_test_endpoint_keyed';
          final secureKeys = SecureKeyCache(keys);
          await secureKeys.preload(keys.map.keys.toList());
          return secureKeys;
        })()),
      );

      expect(kindsAsked, contains('copilot'));
      expect(
        requests.any((request) => request.url.host == 'api.github.com'),
        isTrue,
        reason: 'the exchange ran on the healed leg',
      );
      expect(io.out.toString(), contains('restored gemini-4-carbon (copilot)'));
      final state = await loadFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
      );
      expect(state!.providerKind, 'copilot');
    },
  );

  test(
    'a stale generic state over an entry whose apiType is copilot heals '
    'through the entry kind',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      await seedSession('entry-kind');
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gemini-4-carbon',
        baseUrl: enterpriseUrl,
        customProvider: 'copilot-work',
      );

      final kindsAsked = <String>[];
      await resumeWith(
        name: 'entry-kind',
        client: mockCopilotBackend().$1,
        kindsAsked: kindsAsked,
        customProviders: registry(apiType: 'copilot'),
        secureKeys: await keysWithGhuToken('ghu_test_entry_kind'),
      );

      expect(kindsAsked, contains('copilot'));
      final state = await loadFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
      );
      expect(state!.providerKind, 'copilot');
    },
  );

  test(
    'AC6: a non-Copilot folder state stays byte-identical — the state '
    'file is not rewritten',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      await seedSession('plain-gateway');
      const gatewayUrl = 'https://gateway.example.com/v1';
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gpt-x',
        baseUrl: gatewayUrl,
      );
      final before = await stateFileBytes();

      final kindsAsked = <String>[];
      await resumeWith(name: 'plain-gateway', kindsAsked: kindsAsked);

      expect(kindsAsked, contains('openai-completions'));
      expect(kindsAsked, isNot(contains('copilot')));
      final after = await stateFileBytes();
      expect(
        after,
        before,
        reason: 'restore never mutates a non-Copilot state',
      );
    },
  );

  test(
    'a host merely ENDING in githubcopilot.com is not a Copilot '
    'credential — the restore keeps the generic kind (no write)',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      await seedSession('typo-host');
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gpt-x',
        baseUrl: typoHostUrl,
        customProvider: 'copilot-work',
      );
      final before = await stateFileBytes();

      final kindsAsked = <String>[];
      await resumeWith(
        name: 'typo-host',
        kindsAsked: kindsAsked,
        // The saved entry rides the typo-squat host with a generic openai
        // apiType and a NON-Copilot key slot — NOT a Copilot credential,
        // whatever its host's suffix says.
        customProviders: registry(
          apiType: 'openai',
          baseUrl: typoHostUrl,
          keyName: 'FA_KEY_NOTGITHUBCOPILOT_COM',
        ),
      );

      expect(kindsAsked, contains('openai-completions'));
      expect(kindsAsked, isNot(contains('copilot')));
      final after = await stateFileBytes();
      expect(
        after,
        before,
        reason: 'no Copilot credential — no heal, no write',
      );
    },
  );

  test(
    'a trimmed resume whose model pin sits behind the compaction '
    'boundary says so and still lands the healed folder state',
    timeout: const Timeout(Duration(seconds: 90)),
    () async {
      // The session's model_change (copilot) sits BEFORE the compaction
      // boundary: the boundary-bounded walk leaves it non-resident, so the
      // derived leaf pin is null — the v1.0.821→v1.0.823 trim window.
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        JsonlSessionCreateOptions(cwd: '/work', metadata: {'agent': 'cli'}),
      );
      await session.appendSessionName('trimmed-pin');
      await session.appendMessage(UserMessage.text('hello'));
      await session.appendModelChange(
        provider: 'copilot',
        modelId: 'gemini-4-carbon',
        baseUrl: enterpriseUrl,
        customProvider: 'copilot-work',
      );
      final turnTwo = await session.appendMessage(UserMessage.text('turn two'));
      await session.appendCompaction(
        summary: 'earlier context',
        firstKeptEntryId: turnTwo,
        tokensBefore: 1000,
      );
      await session.appendMessage(UserMessage.text('turn three'));

      // The poisoned folder state the trim window let win silently.
      await saveFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
        providerKind: 'openai-completions',
        modelId: 'gemini-4-carbon',
        baseUrl: enterpriseUrl,
        customProvider: 'copilot-work',
      );

      final (client, requests) = mockCopilotBackend();
      final kindsAsked = <String>[];
      final (io, _) = await resumeWith(
        name: 'trimmed-pin',
        client: client,
        kindsAsked: kindsAsked,
        customProviders: registry(apiType: 'openai'),
        secureKeys: await keysWithGhuToken('ghu_test_trimmed'),
      );

      // The fallthrough is NOT silent anymore…
      expect(
        io.out.toString(),
        contains('no model pin'),
        reason: 'the trimmed-transcript fallthrough says so',
      );
      // …and the folder state it fell through to is healed: the copilot
      // adapter serves (the exchange runs) and the state converges.
      expect(kindsAsked, contains('copilot'));
      expect(
        requests.any((request) => request.url.host == 'api.github.com'),
        isTrue,
      );
      final state = await loadFolderModelState(
        env,
        sessionsRoot: '/sessions',
        cwd: '/work',
      );
      expect(state!.providerKind, 'copilot');
    },
  );
}
