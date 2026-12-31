/// gh-2892 E2E-1 — the real-CLI proof of the exit-compaction gates:
///
/// Boots `fa -p` as a subprocess against the mock LLM over a >20-tool-turn
/// transcript and asserts:
///
/// - `--no-compact-on-exit` skips the exit pass on argv alone: NO request
///   body carries the compaction checkpoint prompt (zero compaction
///   calls), the session file stays raw, and the run exits 0;
/// - `FA_COMPACT_ON_EXIT=0` (the env twin) does the same without any flag;
/// - the counterfactual (no flag, no env) folds: a request body carries
///   the checkpoint prompt and the session carries the folded summary —
///   proving the flag, not a broken exit pass, is what skipped it
///   (AC1: the precedence surface works end to end).
///
/// The mock model has no context window, so the window-ratio floor
/// degrades to the flat 4096-token floor (gh-2892 E4) — each tool result
/// is padded to ≈1k estimated tokens so the 22-turn transcript clears it
/// and the counterfactual's exit pass genuinely fires.
@TestOn('vm')
@Tags(['integration'])
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:fa_llm_mock/fa_llm_mock.dart';
import 'package:test/test.dart';

import 'fa_cube_headless_helper.dart';

/// ≈800 chars per tool result ≈ 200 estimated tokens — 22 results ≈ 4.4k
/// tokens, over the flat 4096 floor, under any mid-run trigger.
const _pad =
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    // 8 lines × 100 chars = 800.
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';

/// The checkpoint-prompt needle: the exit-pass digest request's last user
/// message carries the compaction prompt verbatim. Two shapes depending
/// on the mode the real CLI selects: the merged hand-over prompt
/// ("complete context checkpoint") or the structured standalone
/// checkpoint ("Write a checkpoint of the conversation above").
const _compactionNeedle = 'complete context checkpoint';
const _standaloneCheckpointNeedle =
    'Write a checkpoint of the conversation above';

/// The folded-summary needle (what the sticky exit scenario serves).
const _summaryNeedle = 'checkpoint: the leg state, folded';

MockLlmScript script({required int toolTurns}) {
  final responses = <MockResponse>[
    for (var i = 1; i <= toolTurns; i++)
      MockToolCall('bash', '{"command": "echo turn-$i $_pad"}'),
    // The final text turn — a text-only assistant message is what ends a
    // headless `-p` run, so the ladder is N tool calls + one answer.
    const MockText('all turns done'),
  ];
  return MockLlmScript(
    scenarios: const [
      MockScenario(
        match: _compactionNeedle,
        sticky: true,
        responses: [MockText(_summaryNeedle)],
      ),
      MockScenario(
        match: _standaloneCheckpointNeedle,
        sticky: true,
        responses: [MockText(_summaryNeedle)],
      ),
    ],
    responses: responses,
  );
}

/// The newest session JSONL under the temp home's sessions root (the
/// unnamed default session the headless run creates).
File newestSessionFile(Directory home) {
  final root = Directory('${home.path}/.fah/sessions');
  final files =
      root
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.jsonl'))
          .toList()
        ..sort(
          (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
        );
  expect(files, isNotEmpty, reason: 'the run created a session file');
  return files.first;
}

void main() {
  late Directory tempHome;
  late Directory workspace;
  late MockLlmServer server;

  setUp(() async {
    tempHome = Directory.systemTemp.createTempSync('gh2892_home_');
    File('${tempHome.path}/.fah/config.yaml')
      ..createSync(recursive: true)
      ..writeAsStringSync('approvalMode: yolo\n');
    workspace = Directory.systemTemp.createTempSync('gh2892_ws_');
    server = await MockLlmServer.start(script: script(toolTurns: 22));
  });

  tearDown(() async {
    await server.stop();
    tempHome.deleteSync(recursive: true);
    workspace.deleteSync(recursive: true);
  });

  /// 22 tool turns + 22 echoes + the final answer — the run's own
  /// requests. Compaction, if it fires, adds request(s) whose body
  /// carries [_compactionNeedle].
  Future<FaResult> runFa(String prompt, {List<String> extraArgs = const []}) {
    return spawnFa(
      fahArgs: [
        '--cwd',
        workspace.path,
        '--provider',
        'openai-completions',
        '--base-url',
        server.baseUrl,
        '--model',
        'mock-model',
        ...extraArgs,
        '-p',
        prompt,
      ],
      env: {'HOME': tempHome.path},
      timeout: const Duration(minutes: 5),
    );
  }

  List<String> requestBodies() => server.chatBodies;

  test('AC1: --no-compact-on-exit skips the exit pass over >20 tool turns — '
      'zero compaction requests, raw session, exit 0', () async {
    final result = await runFa(
      'run the echo turns',
      extraArgs: const ['--no-compact-on-exit'],
    );
    expect(result.exitCode, 0, reason: result.output);
    expect(result.stdout, contains('all turns done'));
    expect(
      requestBodies().where((b) => b.contains(_compactionNeedle)),
      isEmpty,
      reason:
          'the exit pass never fired: no request carries the '
          'checkpoint prompt',
    );
    final session = newestSessionFile(tempHome).readAsStringSync();
    expect(session, contains('turn-22'));
    expect(session, isNot(contains(_summaryNeedle)));
    expect(session, isNot(contains('records hidden at run exit')));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('AC1: FA_COMPACT_ON_EXIT=0 (the env twin) skips the same way', () async {
    final resultEnv = await spawnFa(
      fahArgs: [
        '--cwd',
        workspace.path,
        '--provider',
        'openai-completions',
        '--base-url',
        server.baseUrl,
        '--model',
        'mock-model',
        '-p',
        'run the echo turns',
      ],
      env: {'HOME': tempHome.path},
      extraEnv: const {'FA_COMPACT_ON_EXIT': '0'},
      timeout: const Duration(minutes: 5),
    );
    expect(resultEnv.exitCode, 0, reason: resultEnv.output);
    expect(resultEnv.stdout, contains('all turns done'));
    expect(
      requestBodies().where((b) => b.contains(_compactionNeedle)),
      isEmpty,
      reason: 'the env twin skips the exit pass without any flag',
    );
    final session = newestSessionFile(tempHome).readAsStringSync();
    expect(session, isNot(contains(_summaryNeedle)));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test(
    'counterfactual: --compact-on-exit forces the unnamed print run to '
    'fold (one request carries the checkpoint prompt; the summary lands)',
    () async {
      final result = await runFa(
        'run the echo turns',
        extraArgs: const ['--compact-on-exit'],
      );
      expect(result.exitCode, 0, reason: result.output);
      expect(
        requestBodies().where(
          (b) =>
              b.contains(_compactionNeedle) ||
              b.contains(_standaloneCheckpointNeedle),
        ),
        isNotEmpty,
        reason: 'the exit-pass digest request rode the same endpoint',
      );
      final session = newestSessionFile(tempHome).readAsStringSync();
      expect(
        session,
        contains(_summaryNeedle),
        reason:
            'the folded checkpoint summary persisted at the session '
            'leaf',
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
