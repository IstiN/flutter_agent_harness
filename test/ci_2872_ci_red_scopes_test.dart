// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found in
// the LICENSE file.

/// gh-2872 — UT-CIRED-SELECTOR-* / UT-CIRED-SCOPE-MARKER-*: the scope
/// classifier and marker writer helpers in scripts/ci_red_scopes.sh.
///
/// The release-train circuit breaker needs ONE normalization table shared by
/// the writer (ci-red-report turns failed/cancelled job rows into normalized
/// scopes embedded in the hidden `fa-ci-red-scopes` marker) and the reader
/// (the ci-red-gate preflight + legacy fallback). Pinned here:
///   SEL-1  name rules → scopes: macOS legs (both gh-2718 shapes), windows
///          installer, linux rows, web SPA, extension, provenance signing,
///          publish/vpinned/installer-smoke, quality gate;
///   SEL-2  runner-label hints apply ONLY when the name is ambiguous — the
///          `Build native binaries` matrix rows (macos-m5 / windows-latest /
///          ubuntu-*) resolve per platform while named web/extension jobs on
///          ubuntu runners never become `linux`;
///   SEL-3  unknown names yield NO scope (fail-open — never guess a
///          platform; E1/E7: no false `publish`-only or cross-platform leak);
///   SEL-4  scopes are independent and deduped across rows (a train that
///          lost both mac rows still reports ["macos"] once);
///   SEL-5  filter-scopes whitelists a marker's scope array and warns on
///          unknown entries (E7: no arbitrary issue text becomes a scope);
///   SEL-6  the marker writer emits the stable hidden HTML comment with
///          valid JSON (scopes/run/jobs), stable shape for the parser.
/// Shell-level contract mirrors the release_train_gate.sh harness style.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _script = '${Directory.current.path}/scripts/ci_red_scopes.sh';

List<String> _runLines(String mode, List<String> args) {
  final r = Process.runSync(
    'bash',
    [_script, mode, ...args],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  return [r.stdout.toString(), r.stderr.toString(), '${r.exitCode}'];
}

String _stdoutOf(String mode, List<String> args) {
  // Process.runSync has no stdin pipe — stdin-shaped payloads go through
  // the script's optional trailing-argument form (same parser).
  final r = Process.runSync(
    'bash',
    [_script, mode, ...args],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
  return r.stdout.toString().trim();
}

void main() {
  test('script exists with the exec bit', () {
    final f = File(_script);
    expect(f.existsSync(), isTrue, reason: 'scripts/ci_red_scopes.sh missing');
    expect(f.statSync().modeString()[2], 'x');
  });

  group('SEL-1 — name rules', () {
    test(
      'macOS: the gh-2718 pre-stage wait and the release gate both → macos',
      () {
        expect(
          _stdoutOf('classify-row', ['macOS app set (pre-stage wait)']),
          'macos',
        );
        expect(
          _stdoutOf('classify-row', [
            'macOS app set on the release (gh-2718 gate)',
          ]),
          'macos',
        );
      },
    );

    test('windows / linux / web / extension names', () {
      expect(_stdoutOf('classify-row', ['Build Windows installer']), 'windows');
      expect(_stdoutOf('classify-row', ['Build web SPA bundle']), 'web');
      expect(
        _stdoutOf('classify-row', ['Build Chrome extension (release)']),
        'extension',
      );
    });

    test('publication path names', () {
      expect(
        _stdoutOf('classify-row', ['Sign release checksums']),
        'provenance',
      );
      expect(_stdoutOf('classify-row', ['Publish to pub.dev']), 'publish');
      expect(_stdoutOf('classify-row', ['Advance vpinned marker']), 'publish');
      expect(_stdoutOf('classify-row', ['Installer smoke']), 'publish');
    });

    test('quality gate', () {
      expect(_stdoutOf('classify-row', ['Quality gate']), 'quality-gate');
    });

    test('classification is case-insensitive', () {
      expect(
        _stdoutOf('classify-row', ['MACOS APP SET (PRE-STAGE WAIT)']),
        'macos',
      );
    });
  });

  group('SEL-2 — runner-label hints only for ambiguous names', () {
    test('binaries rows resolve via labels, never cross-platform', () {
      expect(
        _stdoutOf('classify-row', [
          'Build native binaries',
          'self-hosted,macos-m5',
        ]),
        'macos',
      );
      expect(
        _stdoutOf('classify-row', ['Build native binaries', 'windows-latest']),
        'windows',
      );
      expect(
        _stdoutOf('classify-row', ['Build native binaries', 'ubuntu-latest']),
        'linux',
      );
      expect(
        _stdoutOf('classify-row', [
          'Build native binaries',
          'ubuntu-24.04-arm',
        ]),
        'linux',
      );
    });

    test('named jobs on ubuntu runners never leak into linux', () {
      // The web bundle and the extension leg run on ubuntu — a label hint
      // after a name hit must not re-classify them (E1-class leak).
      expect(
        _stdoutOf('classify-row', ['Build web SPA bundle', 'ubuntu-latest']),
        'web',
      );
      expect(
        _stdoutOf('classify-row', [
          'Build Chrome extension (release)',
          'ubuntu-latest',
        ]),
        'extension',
      );
      expect(
        _stdoutOf('classify-row', [
          'macOS app set (pre-stage wait)',
          'ubuntu-latest',
        ]),
        'macos',
      );
    });
  });

  group('SEL-3 — unknown names fail open', () {
    test('no scope for test/telemetry/unknown legs', () {
      for (final name in <String>[
        'Release asset smoke (landing links + required set)',
        'Train draft lifecycle guard',
        'Integration (SDK + PTY smoke)',
        'Step timings',
        'Watchdog',
        'Some brand new leg',
        '',
      ]) {
        expect(
          _stdoutOf('classify-row', [name]),
          isEmpty,
          reason: '"$name" must not map to any scope (fail-open)',
        );
      }
    });

    test('no scope for unknown names even WITH runner labels '
        '(production shape: the writer always supplies labels — review '
        'PRRT_kwDOTXdlLc7KtNjH: the old fallback guessed ubuntu → linux)', () {
      final rows = jsonEncode([
        {'n': 'Watchdog (degraded-runner retrigger)', 'l': 'ubuntu-latest'},
        {'n': 'Per-step timing telemetry', 'l': 'ubuntu-latest'},
        {
          'n': 'Release asset smoke (landing links + required set)',
          'l': 'ubuntu-latest',
        },
        {'n': 'Train draft lifecycle guard', 'l': 'ubuntu-latest'},
        {'n': 'Core tests (shard 2/4)', 'l': 'ubuntu-24.04-arm'},
        {'n': 'Build web (debug)', 'l': 'ubuntu-latest'},
        {'n': 'Some brand new leg', 'l': 'macos-m5'},
      ]);
      expect(
        _stdoutOf('rows-to-scopes', [rows]),
        '[]',
        reason:
            'label hints are allowlisted to the ambiguous matrix '
            'names only — an unmatched name stays unknown',
      );
      for (final pair in <List<String>>[
        <String>['Watchdog (degraded-runner retrigger)', 'ubuntu-latest'],
        <String>['Core tests (shard 2/4)', 'ubuntu-24.04-arm'],
        <String>['Some brand new leg', 'windows-latest'],
      ]) {
        expect(
          _stdoutOf('classify-row', pair),
          isEmpty,
          reason: '"${pair[0]}" + labels "${pair[1]}" must stay unknown',
        );
      }
    });

    test('label hints still resolve the AMBIGUOUS matrix name '
        '(Build native binaries — the allowlist), for every os', () {
      expect(
        _stdoutOf('rows-to-scopes', [
          jsonEncode([
            {'n': 'Build native binaries', 'l': 'self-hosted,macos-m5'},
            {'n': 'Build native binaries', 'l': 'windows-latest'},
            {'n': 'Build native binaries', 'l': 'ubuntu-latest'},
          ]),
        ]),
        '["macos","windows","linux"]',
        reason:
            'first-seen dedupe order (the SEL-4 pin), one scope per '
            'os resolved via the allowlisted ambiguous name',
      );
    });
  });

  group('SEL-4 — rows-to-scopes dedupes and unions', () {
    test('two mac rows + one windows row → [macos, windows]', () {
      final rows = jsonEncode([
        {'n': 'Build native binaries', 'l': 'self-hosted,macos-m5'},
        {'n': 'Build native binaries', 'l': 'self-hosted,macos-m5'},
        {'n': 'Build Windows installer', 'l': 'ubuntu-latest'},
      ]);
      expect(_stdoutOf('rows-to-scopes', [rows]), '["macos","windows"]');
    });

    test('names-to-scopes (legacy fallback input shape)', () {
      final names = [
        'macOS app set (pre-stage wait)',
        'macOS app set on the release (gh-2718 gate)',
      ].join('\n');
      expect(_stdoutOf('names-to-scopes', [names]), '["macos"]');
    });

    test('unclassifiable rows yield an empty array', () {
      expect(
        _stdoutOf('names-to-scopes', ['Integration (SDK + PTY smoke)']),
        '[]',
      );
    });
  });

  group('SEL-5 — filter-scopes whitelists (E7)', () {
    test('unknown scopes are dropped with a warning', () {
      final out = _runLines('filter-scopes', [
        '["macos","deploy-keys","linux"]',
      ]);
      expect(out[2], '0');
      expect(jsonDecode(out[0]), ['macos', 'linux']);
      expect(out[1], contains('deploy-keys'));
    });

    test('malformed JSON yields an empty array + warning', () {
      final out = _runLines('filter-scopes', ['not json at all']);
      expect(out[2], '0', reason: 'the filter never reddens its caller');
      expect(jsonDecode(out[0]), isEmpty);
      expect(out[1], isNotEmpty);
    });

    test('whitelist is the canonical scope table', () {
      expect(_stdoutOf('whitelist', []).split('\n'), [
        'macos',
        'windows',
        'linux',
        'web',
        'extension',
        'provenance',
        'publish',
        'quality-gate',
      ]);
    });
  });

  group('SEL-6 — marker writer', () {
    test('emits the hidden HTML comment with valid JSON payload', () {
      final marker = _stdoutOf('marker', [
        '["macos"]',
        '52688137435',
        '["macOS app set (pre-stage wait)"]',
      ]);
      expect(marker, startsWith('<!-- fa-ci-red-scopes '));
      expect(marker, endsWith(' -->'));
      final payload = RegExp(
        r'^<!-- fa-ci-red-scopes (.*) -->$',
      ).firstMatch(marker)![1]!;
      final obj = jsonDecode(payload) as Map<String, dynamic>;
      expect(obj['scopes'], ['macos']);
      expect(obj['run'], 52688137435);
      expect(obj['jobs'], ['macOS app set (pre-stage wait)']);
    });

    test('multiple scopes stay inside one marker line', () {
      final marker = _stdoutOf('marker', ['["macos","windows"]', '42', '[]']);
      expect(marker.split('\n'), hasLength(1));
      expect(marker, contains('fa-ci-red-scopes'));
    });
  });
}
