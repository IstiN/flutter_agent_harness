// gh-2476 review: the `providerPayloadRedactor` seam is declared but no
// host wires it — the default fallback pipeline carries
// `registeredSecrets: const []`, so a user-registered secret value with a
// NON-vendor shape echoed back by a gateway error body rides the session
// JSONL unmasked while the same value IS masked on every tool I/O surface
// the session pipeline guards. The CLI must wire the seam where it
// already builds the session pipeline (next to `attachRedactionPipeline`).
@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

String Function(String text)? savedPayloadRedactor;

void main() {
  setUp(() {
    savedPayloadRedactor = providerPayloadRedactor;
    providerPayloadRedactor = null;
  });
  tearDown(() {
    providerPayloadRedactor = savedPayloadRedactor;
  });

  AgentCli cli(RedactionPipeline pipeline, FakeCliIO io) => AgentCli(
    config: AgentCliConfig(
      model: const Model(
        id: 'test-model',
        api: 'test-api',
        provider: 'test-provider',
        baseUrl: 'https://api.example.test',
        contextWindow: 32000,
        maxTokens: 4096,
      ),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: MemoryExecutionEnv(cwd: '/work'),
      sessionRoot: '/sessions',
      providerKind: 'openai-completions',
      redactionPipeline: pipeline,
    ),
    io: io,
    streamFunction: FakeStreamFunction([textTurn('done')]).call,
  );

  test('constructing the CLI wires `providerPayloadRedactor` to the '
      'session pipeline — an exact registered secret echoed by a gateway '
      'error body is masked by `redactProviderPayload`', () async {
    // A non-vendor-shaped exact value — invisible to the built-in
    // pattern layers, the exact leak path the review called out.
    const secret = 'tok_live_9f2c44aa77e1';
    final pipeline = RedactionPipeline(
      registeredSecrets: [secret],
      config: const RedactionConfig(enabled: true),
    );
    final io = FakeCliIO();

    await cli(pipeline, io).runHeadless('say hi');

    final redactor = providerPayloadRedactor;
    expect(
      redactor,
      isNotNull,
      reason:
          'the CLI host owns the session pipeline — it must wire the '
          'provider capture seam where it attaches that pipeline',
    );
    final masked = redactor!('401 invalid key `$secret` — quota page');
    expect(masked.contains(secret), isFalse, reason: masked);
    expect(masked, contains('[REDACTED:'));

    // The choke point every gh-2476 capture surface goes through
    // (non-200 bodies, finish-reason / SSE error detail) inherits the
    // wiring.
    final viaCapture = redactProviderPayload('echo: `$secret`');
    expect(viaCapture.contains(secret), isFalse, reason: viaCapture);
  });

  test('the wired seam reads the LIVE pipeline — a config reload '
      '(`_reloadRedactionPipeline` swaps `pipeline.config`) takes effect '
      'without re-wiring', () async {
    const secret = 'org_acct_live_55d001';
    final pipeline = RedactionPipeline(
      registeredSecrets: [secret],
      config: const RedactionConfig(enabled: true),
    );
    final io = FakeCliIO();

    await cli(pipeline, io).runHeadless('say hi');
    final redactor = providerPayloadRedactor!;
    expect(redactor('quota echo $secret').contains(secret), isFalse);

    // The reload path: the settings flow re-parses the file and installs
    // a DISABLED config on the SAME instance.
    pipeline.config = const RedactionConfig(enabled: false);
    expect(
      redactor('quota echo $secret'),
      'quota echo $secret',
      reason:
          'a disabled session pipeline passes through — the seam must '
          'follow the live instance, not a stale snapshot',
    );
  });
}
