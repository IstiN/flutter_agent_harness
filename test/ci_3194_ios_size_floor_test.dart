// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-3194 — the daily-publish testflight leg (run 53253795843, job
// "Build iOS IPA", step "Size manifest ratchet + wasm keep-set (#1331)")
// failed the iOS size budget with per-line regressions, exit code 1:
//
//   GREW    +   5.4%  Payload/Runner.app/Frameworks/App.framework/App
//                     32992992 -> 34759776
//   GREW    +   7.2%  Payload/Runner.app/Frameworks/sqlite3.framework/
//                     sqlite3  1648704 -> 1767952
//
// Root cause: the gh-2875 native-assets dependency refresh (cupertino_http
// ^2.0.2 -> ^3.3.0, sqlite3 ^3.5.1 -> ^3.9.5, Tier-1 batch + App AOT
// growth) grew the App.framework AOT image and the native-assets
// sqlite3 framework past the committed iOS floors, and the iOS floor
// never carried that reseed — gh-2896 rewrote the macOS floors only
// (fa-macos-arm64/-x64: same driver, mac arm64 sqlite3 +7.1%), and the
// gh-2918 iOS projection reseeded the smart_turn_v3.onnx NEW row without
// the App/sqlite3 deltas. The failing leg built exactly this commit
// (run head 579665f == the committed floor's HEAD, 0 commits between),
// so the growth is in the committed state, not a later drift. The
// gh-2875 shape also ships two rows the floor never tracked: the
// cupertino_http 3.x code-asset framework (142080 bytes, NEW row) and
// the liquid_glass_widgets liquid_glass_render.frag shader (130472,
// NEW row) — both admitted under the 5% NEW-line share, no breach.
// TOTAL moves +1.0% (158542244 -> 160129377) — only per-line rows
// breach. The ticket's quoted "error signature" (`$ASSET missing from
// the IPA ...`) is the ANSI-echoed STEP SOURCE, not the failure: the
// wasm keep-set loop runs after the ratchet and never executed
// (`set -euo pipefail` stopped on the ratchet's exit 1); all four
// keep-set rows are present in the failing artifact and ship unchanged.
//
// Intentional growth (the same accepted bump the macOS floors already
// reseeded, gh-2896) → the gate's own documented remediation (the
// gh-2088 / gh-2030 / gh-2337 / gh-2505 / gh-2815 / gh-2826 / gh-2896
// reseed precedent): commit the reseeded floor, from the REAL failing
// artifact (ios-ipa of run 53253795843), not a hand projection. This
// test pins the new floors, two ways each (the gh-2815 structure):
//   1. the REAL gate (`scripts/size_manifest.py check`) run against the
//      REAL committed baseline and a fixture of the failing run's
//      artifact shape (the observed gh-2875 bytes at the committed
//      paths) must go GREEN — before the reseed it exits 1 with the
//      exact `GREW +5.4% ... 32992992 -> 34759776` and
//      `GREW +7.2% ... 1648704 -> 1767952` lines the leg printed;
//   2. a `--reseed` round-trip from the same fixture rewrites the
//      baseline BYTE-IDENTICAL to the committed file — the committed
//      floor stays the exact `--reseed` output shape for the shipped
//      artifact (no hand-massaged rows, no sort/format drift).
//
// Supersedes test/ci_2815_ios_size_floor_test.dart: that test pinned
// the gh-2815/gh-2826/gh-2918 shape (TOTAL 158542244) byte-exactly and
// reds once the floor moves to this shape (the pin travels with the
// floor, per-ticket named — gh-2815's own supersession of
// test/ci_2337_macos_size_floor_test.dart). The old-shape artifact
// still gates green against the new floor (shrinkage is an improvement,
// the ratchet's own semantics), so no coverage is lost: this file
// re-pins the jsr 0.4.213 bundle rows as no-op guards (the gh-2826
// precedent) and owns the iOS pin now.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The baseline the build-mobile.yml iOS gate reads (#1331).
const iosBaseline = 'scripts/size_budget/fa-ios.tsv';

/// Observed fa.ipa manifest, ios-ipa artifact of run 53253795843 (the
/// failing leg's own upload — byte-verified against the gate's GREW
/// output in the leg log).
const observedAppBytes = 34759776;
const observedSqlite3Bytes = 1767952;
const observedCupertinoHttpBytes = 142080;
const observedLiquidGlassRenderBytes = 130472;

/// iOS artifact TOTAL of the shipped shape: the committed gh-2918
/// floor's TOTAL 158,542,244 + App +1,766,784 + sqlite3 +119,248 +
/// NOTICES −4 + liquid_glass_geometry_blended.frag −610,784 +
/// objective_c +2,768 + Runner −6,480 + CodeResources +2,006 +
/// NEW cupertino_http.framework 142,080 + NEW liquid_glass_render.frag
/// 130,472 = 160,129,377 — the committed floor's TOTAL row (the pin
/// travels with the floor, the gh-2817 macOS precedent).
const iosNewTotalBytes = 160129377;

/// js_widget_runtime 0.4.213 bundle sizes — unchanged by this reseed,
/// re-pinned as the no-op guard (the gh-2826 precedent).
const jsr213WebBytes = 990622;
const jsr213NativeBytes = 1029324;

const appRow = 'Payload/Runner.app/Frameworks/App.framework/App';
const sqlite3Row = 'Payload/Runner.app/Frameworks/sqlite3.framework/sqlite3';
const cupertinoHttpRow =
    'Payload/Runner.app/Frameworks/cupertino_http.framework/cupertino_http';
const liquidGlassRenderRow =
    'Payload/Runner.app/Frameworks/App.framework/flutter_assets/packages/'
    'liquid_glass_widgets/shaders/liquid_glass_render.frag';

/// Builds a directory artifact with the failing run's shape: the
/// committed baseline rows, with the App/sqlite3 rows overridden to the
/// observed gh-2875 bytes and the two never-tracked NEW rows added at
/// the observed sizes (the jsr overrides stay as the no-op guard) —
/// plus filler files (< the 64 KiB tracking floor) carrying the
/// sub-floor payload so the fixture TOTAL matches the shipped artifact.
Directory buildArtifactFixture(int artifactTotalBytes, String baselinePath) {
  // Override-or-add semantics: the observed bytes replace their floor
  // rows, and the two gh-2875 rows the PRE-reseed floor never tracked
  // (NEW rows, admitted under the 5% NEW-line share — part of the
  // shape, no breach) materialize when the floor lacks them. A map
  // keeps the fixture exact on both sides of the reseed (a duplicate
  // add would double-count trackedSum and skew the fixture TOTAL).
  final rows = <String, int>{};
  for (final line in File(
    baselinePath,
  ).readAsLinesSync().where((l) => l.isNotEmpty)) {
    final split = line.split('\t');
    if (split[1] == 'TOTAL') continue;
    rows[split[1]] = int.parse(split[0]);
  }
  rows[appRow] = observedAppBytes;
  rows[sqlite3Row] = observedSqlite3Bytes;
  rows[cupertinoHttpRow] = observedCupertinoHttpBytes;
  rows[liquidGlassRenderRow] = observedLiquidGlassRenderBytes;
  for (final key in rows.keys.toList()) {
    if (key.endsWith('jsr_three_web.js')) {
      rows[key] = jsr213WebBytes;
    } else if (key.endsWith('jsr_three_native.js')) {
      rows[key] = jsr213NativeBytes;
    }
  }
  final dir = Directory.systemTemp.createTempSync('gh3194_artifact');
  addTearDown(() => dir.deleteSync(recursive: true));
  var trackedSum = 0;
  for (final entry in rows.entries) {
    writeSparseFile(File('${dir.path}/${entry.key}'), entry.value);
    trackedSum += entry.value;
  }
  // Sub-floor payload: TOTAL − Σ(tracked rows), spread over files each
  // below the 64 KiB manifest floor.
  final fillerBytes = artifactTotalBytes - trackedSum;
  expect(fillerBytes, greaterThanOrEqualTo(0));
  const fillerChunk = 62183;
  final fillerCount = (fillerBytes / fillerChunk).ceil();
  final fillerRoot =
      '${dir.path}/Payload/Runner.app/Frameworks/App.framework/'
      'flutter_assets/_sub_floor_payload';
  for (var i = 0; i < fillerCount; i++) {
    final last = i == fillerCount - 1;
    writeSparseFile(
      File('$fillerRoot/filler_$i.bin'),
      last ? fillerBytes - fillerChunk * (fillerCount - 1) : fillerChunk,
    );
  }
  return dir;
}

/// A file of exactly [size] bytes (sparse: truncate extends with zeros —
/// `stat().st_size` is the only thing the gate reads).
void writeSparseFile(File file, int size) {
  file.parent.createSync(recursive: true);
  final raf = file.openSync(mode: FileMode.write);
  try {
    raf.truncateSync(size);
  } finally {
    raf.closeSync();
  }
}

ProcessResult runGate({
  required Directory artifact,
  required String baselinePath,
  bool reseed = false,
}) => Process.runSync(
  'python3',
  [
    'scripts/size_manifest.py',
    'check',
    artifact.path,
    '--baseline',
    baselinePath,
    if (reseed) '--reseed',
  ],
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

void main() {
  test('the iOS floor exists and carries a TOTAL row (gh-3194)', () {
    for (final path in [iosBaseline]) {
      final file = File(path);
      expect(
        file.existsSync(),
        isTrue,
        reason:
            '$path must be committed — the gates read it directly, a '
            'missing floor breaks the leg outright',
      );
      final total = file
          .readAsLinesSync()
          .where((l) => l.isNotEmpty)
          .map((l) => l.split('\t')[1])
          .contains('TOTAL');
      expect(total, isTrue, reason: '$path must carry a TOTAL row');
    }
  });

  test('the committed iOS floor pins the gh-2875 native-assets shape '
      '(gh-3194)', () {
    for (final path in [iosBaseline]) {
      final rows = <String, int>{};
      for (final line in File(path).readAsLinesSync()) {
        if (line.isEmpty) continue;
        final split = line.split('\t');
        rows[split[1]] = int.parse(split[0]);
      }
      expect(
        rows[appRow],
        observedAppBytes,
        reason:
            '$path must pin the gh-2875 App AOT size — the pre-refresh '
            'floor (32992992) reds the leg with `GREW +5.4% ... '
            '32992992 -> 34759776` (run 53253795843)',
      );
      expect(
        rows[sqlite3Row],
        observedSqlite3Bytes,
        reason:
            '$path must pin the sqlite3 3.9.5 native-assets framework — '
            'the 3.5.1 floor (1648704) breaches at +7.2%, past the +5% '
            'budget (the same driver gh-2896 reseeded on macOS)',
      );
      expect(
        rows[cupertinoHttpRow],
        observedCupertinoHttpBytes,
        reason:
            'cupertino_http 3.x ships its code asset as a framework row '
            'the pre-gh-2875 floor never tracked',
      );
      expect(
        rows[liquidGlassRenderRow],
        observedLiquidGlassRenderBytes,
        reason:
            'the liquid_glass_widgets render shader ships as a row the '
            'pre-gh-2875 floor never tracked',
      );
      final jsrRows =
          rows.keys.where((k) => k.contains('js_widget_runtime')).toList()
            ..sort();
      expect(
        rows[jsrRows.firstWhere((k) => k.endsWith('jsr_three_web.js'))],
        jsr213WebBytes,
        reason:
            'the gh-2815 jsr 0.4.213 pin travels with the floor '
            '(no-op guard, gh-2826 precedent)',
      );
      expect(
        rows[jsrRows.firstWhere((k) => k.endsWith('jsr_three_native.js'))],
        jsr213NativeBytes,
        reason:
            'the gh-2815 jsr 0.4.213 pin travels with the floor '
            '(no-op guard, gh-2826 precedent)',
      );
    }
  });

  test('iOS floor gates the gh-2875 artifact shape green (gh-3194)', () {
    final artifact = buildArtifactFixture(iosNewTotalBytes, iosBaseline);
    final result = runGate(artifact: artifact, baselinePath: iosBaseline);
    expect(
      result.exitCode,
      0,
      reason:
          'the committed iOS floor must accept the shipped gh-2875 '
          'shape — run 53253795843 red the leg with `GREW +5.4% ... '
          '32992992 -> 34759776` + `GREW +7.2% ... 1648704 -> 1767952` '
          '(intentional dependency refresh, the gate\'s own reseed '
          'case; the macOS floors already carry the same bytes, '
          'gh-2896). Gate output:\n${result.stdout}\n${result.stderr}',
    );
    expect(result.stdout, contains('size budget OK'));
    // The wasm keep-set loop the failed step never reached: the four
    // runtime rows are on the floor and in the fixture, so a green
    // ratchet means the keep-set greps pass too.
    for (final wasm in [
      'python.wasm',
      'qjs.wasm',
      'coreutils.wasm',
      'lua.wasm',
    ]) {
      expect(
        result.stdout,
        contains('assets/wasm/$wasm'),
        reason:
            'the js-apps WASM runtime must always ship (owner '
            'directive, #1331)',
      );
    }
  });

  test('committed iOS floor is the byte-exact --reseed output for that shape '
      '(gh-3194)', () {
    final artifact = buildArtifactFixture(iosNewTotalBytes, iosBaseline);
    final reseedDir = Directory.systemTemp.createTempSync('gh3194_reseed_ios');
    addTearDown(() => reseedDir.deleteSync(recursive: true));
    final reseeded = '${reseedDir.path}/reseed.tsv';
    // --reseed requires an EXISTING baseline file to overwrite; the old
    // content is irrelevant (it rewrites from the artifact manifest).
    File(reseeded).writeAsStringSync('0\tseed\n0\tTOTAL\n');
    final result = runGate(
      artifact: artifact,
      baselinePath: reseeded,
      reseed: true,
    );
    expect(result.exitCode, 0, reason: '${result.stdout}');
    expect(
      File(reseeded).readAsBytesSync(),
      File(iosBaseline).readAsBytesSync(),
      reason:
          'the committed $iosBaseline must be the byte-exact '
          '`--reseed` output for the shipped shape (rows '
          'path-sorted, TOTAL 160,129,377 — the gh-2875 '
          'native-assets refresh reseed on top of the gh-2918 '
          'smart_turn shape) — any hand-edit drift '
          'desyncs the floor from what the gate would have seeded',
    );
  });
}
