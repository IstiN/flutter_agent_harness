// gh-2794 UT-1/2/3 — the extension release-version resolver
// (scripts/ext_release_version.py), exercised WITHOUT IO: the git
// describe string and the release tag are INJECTED via flags, so every
// rule below is a pure function of its inputs.
//
// Matrix (ticket test plan UT-1/2/3): exact tag parsing; commits-ahead
// mapping; zero components; four-component maximum; malformed tags;
// missing input; integer overflow; dirty describe; deterministic
// repeated builds. E4 (published floor) and E6 (metadata carries only
// tags/counts/commit ids/dirty state — never tokens, paths or diff
// contents) are asserted here too.
//
// Same subprocess pattern as package_shape_guard_test.dart (python3
// probe → clean skip when absent). Default gate: no git, no network.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The resolver script under test (repo-root relative).
const resolverScript = 'scripts/ext_release_version.py';

/// Chrome's manifest `version` contract: one to four dot-separated
/// non-negative integers, each ≤ 65535 (developer.chrome.com manifest
/// reference). Everything the resolver emits as `version` must match.
final chromeVersion = RegExp(r'^\d{1,5}(\.\d{1,5}){0,3}$');

void main() {
  // python3 probe — skip the whole file cleanly when absent (the build
  // script hard-requires python3; a machine without it never packages).
  try {
    final probe = Process.runSync('python3', ['--version']);
    if (probe.exitCode != 0) throw StateError('python3 unusable');
  } on Object {
    test('python3 not on PATH — ext_release_version suite skips', () {
      print('skip: python3 not on PATH');
    }, skip: 'python3 not on PATH');
    return;
  }

  final repoRoot = _repoRoot();

  /// Run the resolver with injected inputs (no git, no IO beyond the
  /// script file itself).
  ProcessResult run(List<String> args) => Process.runSync('python3', [
    resolverScript,
    ...args,
  ], workingDirectory: repoRoot);

  /// stdout parsed into the key=value lines the build script consumes.
  Map<String, String> fields(ProcessResult res) => {
    for (final line in (res.stdout as String).trim().split('\n'))
      if (line.contains('=')) ...{
        line.substring(0, line.indexOf('=')): line.substring(
          line.indexOf('=') + 1,
        ),
      },
  };

  void expectFail(ProcessResult res, String because) {
    expect(res.exitCode, isNot(0), reason: because);
    expect(
      '${res.stdout}${res.stderr}',
      isNotEmpty,
      reason: 'failures must name the offending value, not die silently',
    );
  }

  group('UT-1: release input (authoritative, strict)', () {
    test('AC1: v1.0.78 → Chrome version exactly 1.0.78', () {
      final res = run([
        '--release',
        'v1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
      final f = fields(res);
      expect(f['version'], '1.0.78');
      expect(f['version_name'], 'v1.0.78');
    });

    test('a tag without the v prefix resolves to the same version', () {
      final res = run([
        '--release',
        '1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
      expect(fields(res)['version'], '1.0.78');
    });

    test('E2: zero-valued components are valid Chrome versions', () {
      final res = run([
        '--release',
        'v0.0.0',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
      expect(fields(res)['version'], '0.0.0');
    });

    test('one component is a valid Chrome version (v65535 boundary)', () {
      final res = run([
        '--release',
        'v65535',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
      expect(fields(res)['version'], '65535');
    });

    test('missing/empty release input fails loud (never 0.3.0)', () {
      expectFail(run(['--release', '']), 'empty release input');
      final out =
          '${run(['--release', '']).stdout}'
          '${run(['--release', '']).stderr}';
      expect(out, isNot(contains('0.3.0')));
    });

    test(
      'E1: a release leg with an unavailable describe (empty string, the '
      'documented injection-seam value) fails loud — it cannot prove its '
      'tree state',
      () {
        // RED prediction: resolve()'s release branch guards
        // `if describe is None:` only, so the documented unavailable
        // value '' slips through and the leg exits 0 claiming a
        // release identity it cannot verify (gh-2794 rework thread 1).
        final res = run(['--release', 'v1.0.78', '--describe', '']);
        expectFail(res, 'unprovable tree state must fail the release leg');
        expect(res.stderr, contains('cannot prove its tree state'));
      },
    );

    test('malformed tags fail: letters, signs, empty/double dots', () {
      for (final bad in [
        'v1.0.x',
        'v1..0',
        'v1.0.',
        '.1.0',
        'v-1.0',
        'v1.0-beta',
        'v 1.0',
        'beta',
        'v1.0.78 extra',
      ]) {
        expectFail(run(['--release', bad]), 'malformed tag: $bad');
      }
    });

    test('overflow fails: five components and >65535 components', () {
      expectFail(run(['--release', 'v1.0.78.5.2']), 'five components');
      expectFail(run(['--release', 'v1.0.70000']), 'component > 65535');
      expectFail(run(['--release', 'v65536']), 'single comp > 65535');
    });
  });

  group('UT-2: development identity from git describe (injected)', () {
    test('AC3: v1.0.78-5-g<sha> → 1.0.78.5, describe kept as diagnostic', () {
      final res = run(['--describe', 'v1.0.78-5-gabc1234']);
      expect(res.exitCode, 0, reason: res.stderr);
      final f = fields(res);
      expect(f['version'], '1.0.78.5');
      expect(f['version_name'], 'v1.0.78-5-gabc1234');
    });

    test('E2: exact tag describe never gains a spurious fourth component', () {
      final res = run(['--describe', 'v1.0.78-0-gabc1234']);
      expect(res.exitCode, 0, reason: res.stderr);
      final f = fields(res);
      expect(f['version'], '1.0.78');
      expect(f['version'], isNot(contains('.0.5')));
    });

    test(
      'dirty exact-tag describe keeps the numeric identity, marks dirty',
      () {
        final res = run(['--describe', 'v1.0.78-0-gabc1234-dirty']);
        expect(res.exitCode, 0, reason: res.stderr);
        final f = fields(res);
        expect(f['version'], '1.0.78');
        expect(f['version_name'], contains('dirty'));
      },
    );

    test('dirty ahead-of-tag describe maps to tag.n and marks dirty', () {
      final res = run(['--describe', 'v1.0.78-5-gabc1234-dirty']);
      expect(res.exitCode, 0, reason: res.stderr);
      final f = fields(res);
      expect(f['version'], '1.0.78.5');
      expect(f['version_name'], contains('dirty'));
    });

    test('E3: a later commit cannot produce the same version (n maps)', () {
      final a = fields(run(['--describe', 'v1.0.78-5-gabc1234']));
      final b = fields(run(['--describe', 'v1.0.78-6-gdef5678']));
      expect(a['version'], '1.0.78.5');
      expect(b['version'], '1.0.78.6');
      expect(a['version'], isNot(b['version']));
    });

    test('prerelease (non-numeric) tag in a describe fails loud — the repo '
        'tags strictly vX.Y.Z and a numeric Chrome version is mandatory', () {
      expectFail(
        run(['--describe', 'v1.0.78-rc1-2-gabc1234']),
        'prerelease tag cannot map to a numeric Chrome version',
      );
    });

    test('E1: describe unavailable (shallow/no tags) → declared fallback '
        'with the reason, not 0.3.0', () {
      final res = run(['--describe', '']);
      expect(res.exitCode, 0, reason: res.stderr);
      final f = fields(res);
      expect(f['version'], '0.0.0');
      expect(f['fallback_reason'] ?? f['version_name'], isNotEmpty);
      final everything = '${res.stdout}${res.stderr}';
      expect(everything, isNot(contains('0.3.0')));
    });

    test('unparseable describe fails loud (ambiguous metadata)', () {
      expectFail(run(['--describe', 'garbage']), 'no tag-N-gSHA shape');
      expectFail(
        run(['--describe', 'v1.0.78-gabc1234']),
        'missing commits-ahead count',
      );
    });

    test('invalid nearest tag in a dev describe fails loud', () {
      expectFail(
        run(['--describe', 'notaversion-2-gabc1234']),
        'non-numeric nearest tag',
      );
    });

    test('overflow: four-component tag + commits ahead exceeds Chrome max', () {
      expectFail(
        run(['--describe', 'v1.2.3.4-2-gabc1234']),
        'tag.n would be five components',
      );
    });
  });

  group('UT-3: determinism, dirty release, E4 floor, E6 hygiene', () {
    test('identical inputs produce byte-identical outputs (E3)', () {
      final a = run(['--describe', 'v1.0.78-5-gabc1234']);
      final b = run(['--describe', 'v1.0.78-5-gabc1234']);
      expect(a.stdout, b.stdout);
      final c = run([
        '--release',
        'v1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      final d = run([
        '--release',
        'v1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(c.stdout, d.stdout);
    });

    test('AC4: dirty tree + release input fails loud, never ships', () {
      final res = run([
        '--release',
        'v1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234-dirty',
      ]);
      expectFail(res, 'a release must not ship a dirty tree');
      final out = '${res.stdout}${res.stderr}';
      expect(out, isNot(contains('0.3.0')));
      expect(
        out.toLowerCase(),
        contains('dirty'),
        reason: 'the failure names the dirty state (no file names)',
      );
    });

    test('E4: --published-floor rejects a downgrade, accepts an increment', () {
      expectFail(
        run([
          '--release',
          'v1.0.77',
          '--published-floor',
          '1.0.78',
          '--describe',
          'v1.0.78-0-gabc1234',
        ]),
        '1.0.77 < floor 1.0.78',
      );
      final ok = run([
        '--release',
        'v1.0.79',
        '--published-floor',
        '1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(ok.exitCode, 0, reason: ok.stderr);
      final equal = run([
        '--release',
        'v1.0.78',
        '--published-floor',
        '1.0.78',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(equal.exitCode, 0, reason: equal.stderr);
    });

    test('E4: no floor given → no comparison is fabricated', () {
      final res = run([
        '--release',
        'v1.0.77',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
    });

    test('E6: version metadata is tags/counts/sha/dirty only — no paths, '
        'no key material, no diff content', () {
      final cases = [
        run(['--release', 'v1.0.78', '--describe', 'v1.0.78-0-gabc1234']),
        run(['--describe', 'v1.0.78-5-gabc1234']),
        run(['--describe', 'v1.0.78-0-gabc1234-dirty']),
        run(['--describe', '']),
      ];
      for (final res in cases) {
        expect(res.exitCode, 0, reason: res.stderr);
        final f = fields(res);
        expect(
          chromeVersion.hasMatch(f['version']!),
          isTrue,
          reason: 'version must be pure Chrome numeric: ${f['version']}',
        );
        for (final value in f.values) {
          expect(
            value.contains('/'),
            isFalse,
            reason: 'no path separators in: $value',
          );
          expect(
            value.contains(r'\'),
            isFalse,
            reason: 'no path separators in: $value',
          );
          expect(value.contains('BEGIN'), isFalse, reason: 'no key material');
          expect(value.contains('password'), isFalse, reason: 'no tokens');
        }
      }
    });

    test('--json emits the same identity machine-readable', () {
      final res = run([
        '--release',
        'v1.0.78',
        '--json',
        '--describe',
        'v1.0.78-0-gabc1234',
      ]);
      expect(res.exitCode, 0, reason: res.stderr);
      final obj = jsonDecode(res.stdout as String) as Map<String, dynamic>;
      expect(obj['version'], '1.0.78');
      expect(obj['version_name'], 'v1.0.78');
      expect(obj['source'], 'release');
    });
  });
}

/// The repo root (dart test runs with the package root as CWD): the
/// nearest ancestor owning pubspec.yaml + scripts/.
String _repoRoot() {
  var dir = Directory.current.resolveSymbolicLinksSync();
  for (var i = 0; i < 6; i++) {
    if (File('$dir/pubspec.yaml').existsSync() &&
        Directory('$dir/scripts').existsSync()) {
      return dir;
    }
    dir = '$dir/..';
  }
  throw StateError(
    'repo root (pubspec.yaml + scripts/) not found above '
    '${Directory.current.path}',
  );
}
