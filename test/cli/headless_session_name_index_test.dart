// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// gh-2721 review: headless teardown (the connector's wake/relaunch path)
/// must mirror the learned session name into the listing index, exactly
/// like the interactive exit — otherwise the stale quick-probe fallback
/// survives wake runs.
void main() {
  test(
    'headless exit mirrors the session name into the listing index',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work');
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        JsonlSessionCreateOptions(
          cwd: '/work',
          metadata: const {'agent': 'fa'},
        ),
      );
      await session.appendSessionName('headless_mirror');

      final io = FakeCliIO();
      addTearDown(io.close);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          resume: true,
        ),
        io: io,
        streamFunction: FakeStreamFunction([textTurn('ok')]).call,
      );

      expect(await cli.runHeadless('hi'), 0);
      final index = (await env.readTextFile(
        '/sessions/.listing-index.json',
      )).valueOrNull!;
      expect(index, contains('headless_mirror'));
    },
  );
}
