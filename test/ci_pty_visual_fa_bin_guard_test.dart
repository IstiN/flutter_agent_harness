// pty-visual FA_BIN wiring — the Terminal-visual leg consumes the
// once-per-run AOT binary like its PTY/CLI sibling (gh-1300).
//
// Measured 2026-11-30 (run 46331003643): the pty-visual test step ran
// 13.5 min for ~2 min of test spans. Gap analysis of the raw log shows
// 20-50 s pauses after every per-test completion marker: 58 cli_visual
// tests / ~40 harness spawns, each paying a ~25-30 s JIT boot of
// `dart bin/fah.dart` (VM+CFE on a loaded ARM runner). The gh-1300 FA_BIN
// seam already exists in the cli_visual harness
// (flutter_app/test/cli_visual/cli_visual_harness.dart, resolveFaCommand)
// and the fa-aot-build job already compiles the binary once per run —
// the PTY/CLI integration shards have consumed it since gh-1300
// (needs fa-aot-build → download artifact fa-aot-bin → chmod +x →
// fail-loud smoke → env FA_BIN). pty-visual was the one PTY leg that
// never got the wiring; this pins it so a revert cannot silently
// re-introduce 40 JIT boots per validation.
//
// Static workflow-shape asserts (the ci_1267_path_triggered_legs_test.dart
// pattern): the legs themselves are exercised by CI, not locally.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const kWorkflowPath = '.github/workflows/ci.yml';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String path) => loadYaml(read(path))['jobs'] as YamlMap;

void main() {
  final body = read(kWorkflowPath);
  final jobs = jobsOf(kWorkflowPath);
  final job = jobs['pty-visual'] as YamlMap;

  test('AC1 — pty-visual waits for the once-per-run AOT build', () {
    final needs = (job['needs'] as YamlList).map((n) => n.toString());
    expect(
      needs,
      contains('fa-aot-build'),
      reason:
          'gh-1300: without the need the leg has no artifact to '
          'download and silently falls back to per-test JIT boots',
    );
  });

  test('AC2 — the leg downloads, chmods and smokes the artifact '
      '(never a silent JIT fallback)', () {
    final steps = (job['steps'] as YamlList).map((s) => s as YamlMap);
    expect(
      steps.any(
        (s) =>
            (s['uses']?.toString() ?? '').startsWith(
              'actions/download-artifact',
            ) &&
            (s['with'] as YamlMap?)?['name'] == 'fa-aot-bin',
      ),
      isTrue,
      reason: 'download the fa-aot-bin artifact the sibling shards use',
    );
    expect(
      body,
      contains('chmod +x fa-local/bundle/bin/fa'),
      reason:
          'artifact zips drop the exec bit — without the chmod the '
          'smoke fails loud (run 37446280743 class), never silently',
    );
    expect(
      body,
      contains('./fa-local/bundle/bin/fa --version'),
      reason:
          'fail-loud boot smoke — a dead AOT binary must red the job, '
          'not hide the optimization behind a JIT fallback',
    );
  });

  test('AC3 — the cli_visual test step exports FA_BIN at the '
      'fa-local/bundle path', () {
    final steps = (job['steps'] as YamlList)
        .map((s) => s as YamlMap)
        .where(
          (s) => (s['run']?.toString() ?? '').contains(
            'flutter test test/cli_visual',
          ),
        );
    expect(steps, isNotEmpty, reason: 'the merge-blocking screenshot step');
    final env = steps.first['env'] as YamlMap?;
    expect(
      env?['FA_BIN']?.toString(),
      r'${{ github.workspace }}/fa-local/bundle/bin/fa',
      reason:
          'the harness resolveFaCommand seam reads FA_BIN — '
          '~1 s per spawn instead of the ~25-30 s JIT VM+CFE compile',
    );
  });
}
