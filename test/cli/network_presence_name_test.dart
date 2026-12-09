// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// Captures the presence registration so the test can inspect the title
/// the host would publish for this CLI session.
final class _CapturePresence implements CliNetworkPresence {
  CliNetworkSession? started;

  @override
  Future<void> startSession(CliNetworkSession session) async {
    started = session;
  }

  @override
  void setBusy(bool busy) {}

  @override
  Future<void> stop() async {}
}

Future<void> _waitFor(bool Function() condition) async {
  for (var i = 0; i < 2000; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting for the presence registration');
}

void main() {
  test(
    'live presence advertises a name paged out of the windowed tail',
    () async {
      // Long sessions keep only the newest 600 records resident: a name
      // written before that tail is invisible to getSessionName(), and the
      // owner saw such sessions as folders only. Presence must page for it.
      final env = MemoryExecutionEnv(cwd: '/work');
      final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      final session = await repo.create(
        JsonlSessionCreateOptions(
          cwd: '/work',
          metadata: const {'agent': 'fa'},
        ),
      );
      await session.appendSessionName('paged_presence');
      for (var i = 0; i < 650; i++) {
        await session.appendMessage(testAssistant());
      }

      final io = FakeCliIO();
      final presence = _CapturePresence();
      final fake = FakeStreamFunction([textTurn('ok')]);
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: 'test-key',
          env: env,
          sessionRoot: '/sessions',
          sessionName: 'paged_presence',
          networkPresence: presence,
          redactionPipeline: RedactionPipeline(registeredSecrets: const []),
        ),
        io: io,
        streamFunction: fake.call,
      );
      final run = cli.run();
      addTearDown(() async {
        io.sendLine('/exit');
        await run;
        await io.close();
      });

      await _waitFor(() => presence.started != null);
      expect(presence.started!.displayName, 'paged_presence');
    },
  );
}
