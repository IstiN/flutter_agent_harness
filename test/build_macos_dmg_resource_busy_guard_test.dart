// gh-2827 — why both `hdiutil create` sites in build-macos.yml must
// clean stale DMG mounts, retry, and diagnose before dying.
//
// HISTORY: on 2026-12-25 six consecutive macOS packaging attempts
// (runs 51716821153, 51731494099, 51737871039 — jobs "Build macOS
// arm64" / "Build macOS x86_64") died in seconds at the same site:
//
//     hdiutil: WARNING: 'hdiutil create -volname -format ...' is deprecated.
//     hdiutil: create failed - Resource busy      (≤ 14 ms later)
//     ##[error]Process completed with exit code 1.
//
// `hdiutil create -srcfolder` works by ATTACHING the freshly sized image
// so the folder can be copied in. That attach — and the `-ov` overwrite
// of the tmp backing file — fails with EBUSY when the host already holds
// the corresponding resource: a stale volume with the same name left
// mounted by an interrupted create (a leg timeout TERMs the runner and
// orphans diskimages-helper), or a stale attached image backing the tmp
// .dmg. The pool is ONE persistent Mac under ONE user account hosting
// three runner registrations (fa-m5/fa-m5-2/fa-m5-3), so that state
// survives between jobs: the failure persisted across DIFFERENT version
// strings ("Fa 1.0.908" at 03:55, "Fa 1.0.909" at 05:44/06:24/06:38)
// and across a ≥4 h window with no repo run in between. The step treated
// a single EBUSY as fatal: no stale-state cleanup, no retry, no
// diagnostics — while the codesign block right above it already had a
// bounded retry loop for the same class of shared-host flakiness
// (gh-1865 lineage).
//
//   AC1  The sandboxed "Package as DMG" step: (a) detaches stale
//        /Volumes/Fa… mounts and stale tmp-fa image attachments BEFORE
//        the first create attempt, (b) wraps `hdiutil create` in a
//        bounded retry loop with backoff, (c) dumps machine state
//        (df/mount/hdiutil info) before exiting non-zero.
//   AC2  The no-sandbox packaging step ("Build and package no-sandbox
//        release") — same host, same `hdiutil create` pattern, cwd
//        flutter_app/ — carries the same three protections without
//        relying on the other step having run.
//   AC3  The packaging contract is untouched: volnames, `-ov` UDRW
//        staging create, `cp -R` staging, UDZO convert, and output
//        names stay byte-identical — this ticket changes failure
//        handling only.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const workflowPath = '.github/workflows/build-macos.yml';

String read(String path) => File(path).readAsStringSync();

/// Executable (comment-stripped) script text of the named step in the
/// named job — the form the runner actually executes.
String stepScript(String jobName, String stepName) {
  final jobs = loadYaml(read(workflowPath))['jobs'] as YamlMap;
  final job = jobs[jobName] as YamlMap;
  final steps = job['steps'] as YamlList? ?? YamlList();
  for (final step in steps.whereType<YamlMap>()) {
    if (step['name']?.toString() == stepName) {
      return _stripComments(step['run']?.toString() ?? '');
    }
  }
  fail('step "$stepName" not found in job "$jobName"');
}

String _stripComments(String content) => content
    .split('\n')
    .map((line) {
      final hash = line.indexOf('#');
      return hash == -1 ? line : line.substring(0, hash);
    })
    .join('\n');

final _hdiutilCreate = RegExp(r'hdiutil\s+create');
final _hdiutilDetach = RegExp(r'hdiutil\s+detach');
final _retryLoop = RegExp(r'for\s+attempt\s+in\s+1\s+2\s+3');

/// Guards shared by AC1 and AC2 — the three protections every
/// `hdiutil create` site must carry after gh-2827.
void expectHdiutilBusyHardening(String script, {required String site}) {
  final firstCreate = script.indexOf(_hdiutilCreate);
  final firstDetach = script.indexOf(_hdiutilDetach);
  expect(
    firstCreate,
    isNot(-1),
    reason: '$site: no hdiutil create found — step layout drifted',
  );
  expect(
    firstDetach,
    isNot(-1),
    reason:
        '$site: never calls `hdiutil detach` — a stale mounted '
        '"Fa …" volume (or a stale image attached from the workspace '
        'tmp-fa*.dmg backing file) makes the attach inside '
        '`hdiutil create -srcfolder` fail instantly with '
        '"Resource busy" (gh-2827, 6/6 packaging attempts dead on '
        '2026-12-25). Clean stale state instead of failing.',
  );
  expect(
    firstDetach,
    lessThan(firstCreate),
    reason:
        '$site: the first `hdiutil detach` runs AFTER the first '
        '`hdiutil create` — the gh-2827 failure class hits on the '
        'FIRST attempt of a job (the stale mount predates the job), '
        'so cleanup must be proactive, not only between retries.',
  );

  expect(
    _retryLoop.hasMatch(script),
    isTrue,
    reason:
        '$site: `hdiutil create` is a bare single-attempt call — '
        'one transient EBUSY kills the whole release leg. Wrap it in '
        'a bounded retry loop with backoff (the codesign block in the '
        'same step already established the idiom: '
        '`for attempt in 1 2 3 4 5`).',
  );

  expect(
    script.contains('hdiutil info'),
    isTrue,
    reason:
        '$site: final failure exits without dumping `hdiutil '
        'info` — the blocking resource is host state invisible from '
        'CI; the diagnostics dump is what makes the next recurrence '
        'explainable from the log alone (gh-2827 RCA had to guess).',
  );
  expect(
    script.contains('mount'),
    isTrue,
    reason:
        '$site: final failure exits without dumping `mount` — '
        'stale volume detection depends on it.',
  );
}

void main() {
  test('AC1 — sandboxed "Package as DMG" cleans stale mounts, retries, '
      'diagnoses (gh-2827)', () {
    final script = stepScript('build-macos', 'Package as DMG');

    expectHdiutilBusyHardening(script, site: 'Package as DMG');

    // Proactive cleanup is an unconditional call, not only a retry-path
    // helper: a bare statement line invoking the cleanup.
    expect(
      RegExp(
        r'^\s*detach_stale_dmg_volumes\s*$',
        multiLine: true,
      ).hasMatch(script),
      isTrue,
      reason:
          'Package as DMG: the stale-volume cleanup is defined '
          'but never called before the first attempt — the gh-2827 '
          'stale mount predates the job, so an unconditional '
          '`detach_stale_dmg_volumes` call must precede the create.',
    );
  });

  test('AC2 — no-sandbox packaging site carries the same hardening '
      '(gh-2827)', () {
    final script = stepScript(
      'build-macos',
      'Build and package no-sandbox release',
    );

    expectHdiutilBusyHardening(
      script,
      site: 'Build and package no-sandbox release',
    );
    expect(
      RegExp(
        r'^\s*detach_stale_dmg_volumes\s*$',
        multiLine: true,
      ).hasMatch(script),
      isTrue,
      reason:
          'Build and package no-sandbox release: unconditional '
          'stale-volume cleanup call missing before the first '
          'attempt — this site runs in a separate step (cwd '
          'flutter_app/) and must not rely on the sandboxed step '
          'having cleaned up.',
    );
  });

  test('AC3 — packaging contract untouched (volnames, -ov UDRW, staging, '
      'convert)', () {
    final dmg = stepScript('build-macos', 'Package as DMG');
    expect(
      dmg.contains('-volname "Fa \$VERSION"'),
      isTrue,
      reason:
          'sandboxed DMG volname drifted — release assets and '
          'mount naming are contract',
    );
    expect(
      dmg.contains('-ov'),
      isTrue,
      reason: 'sandboxed create lost -ov overwrite',
    );
    expect(
      dmg.contains('-format UDRW'),
      isTrue,
      reason: 'sandboxed create no longer stages UDRW',
    );
    expect(
      dmg.contains('cp -R "\$APP_PATH"'),
      isTrue,
      reason: 'sandboxed staging copy drifted',
    );
    expect(
      dmg.contains('hdiutil convert "\$TMP_DMG" -format UDZO'),
      isTrue,
      reason: 'sandboxed UDZO convert drifted',
    );

    final nosb = stepScript(
      'build-macos',
      'Build and package no-sandbox release',
    );
    expect(
      nosb.contains('-volname "Fa \$VERSION (no sandbox)"'),
      isTrue,
      reason: 'no-sandbox DMG volname drifted',
    );
    expect(
      nosb.contains('tmp-fa-nosandbox.dmg'),
      isTrue,
      reason: 'no-sandbox tmp backing file name drifted',
    );
    expect(
      nosb.contains('cp -R "\$APP_PATH"'),
      isTrue,
      reason: 'no-sandbox staging copy drifted',
    );
    expect(
      nosb.contains('hdiutil convert "\$NO_DMGTMP" -format UDZO'),
      isTrue,
      reason: 'no-sandbox UDZO convert drifted',
    );
  });
}
