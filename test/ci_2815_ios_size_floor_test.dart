// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2815 — the daily-publish testflight leg (run 50735101506, job
// "Build iOS IPA", step "Size manifest ratchet + wasm keep-set (#1331)")
// failed the iOS size budget with per-line regressions, exit code 1:
//
//   GREW    +  15.2%  Payload/Runner.app/Frameworks/App.framework/
//                     flutter_assets/packages/js_widget_runtime/assets/
//                     three/jsr_three_web.js  859983 -> 990622
//   GREW    +  15.2%  Payload/.../flutter_assets/packages/js_widget_runtime/
//                     test/assets/jsr_three_web.js  859983 -> 990622
//
// Root cause: flutter_app/pubspec.yaml pins js_widget_runtime 0.4.213.
// That release ships the three.js renderer bundles bigger than the
// 0.4.208 shapes the floors were seeded from (pub.dev archives,
// byte-verified): jsr_three_web.js 859,983 → 990,622 (+15.2%, the
// assets/ copy AND the test/assets/ copy the iOS IPA bundles),
// jsr_three_native.js 898,758 → 1,029,324 (+14.5% — it sorts BEFORE the
// two web rows in the gate's path-sorted failure output, so its GREW
// line sits inside the ticket excerpt's `[...]` trim), three_r1.
// shaderbundle 612,752 unchanged. The extension floor was already
// reseeded (fa-extension.tsv + test/ci_2030 pin the exact 0.4.213
// bytes) — the iOS floor (scripts/size_budget/fa-ios.tsv, 3 stale rows)
// and the macOS floors (fa-macos-arm64.tsv / fa-macos-x64.tsv, 2 stale
// rows each) were missed. TOTAL growth is +391,844 B (+0.31%) — only
// per-line rows breach. The ticket's quoted "error signature" (`$ASSET
// missing from the IPA ...`) is the ANSI-echoed STEP SOURCE, not the
// failure: the wasm keep-set loop runs after the ratchet and never
// executed (`set -euo pipefail` stopped on the ratchet's exit 1); all
// four keep-set rows are present in fa-ios.tsv and ship unchanged.
//
// Intentional growth (the same accepted bump the extension floor
// reseeded) → the gate's own documented remediation (the gh-2088 /
// gh-1820 / gh-1954 / gh-2030 / gh-2337 reseed precedent): commit the
// reseeded floor. This test pins the new floors, two ways each (the
// gh-2337 structure):
//   1. the REAL gate (`scripts/size_manifest.py check`) run against the
//      REAL committed baseline and a fixture of the failing run's
//      artifact shape (the new jsr 0.4.213 sizes at the committed
//      paths) must go GREEN — before the reseed it exits 1 with the
//      exact `GREW +15.2% ... 859983 -> 990622` lines the leg printed;
//   2. a `--reseed` round-trip from the same fixture rewrites the
//      baseline BYTE-IDENTICAL to the committed file — the committed
//      floor stays the exact `--reseed` output shape for the shipped
//      artifact (no hand-massaged rows, no sort/format drift).
//
// gh-2826 reseed (the pin travels with the floor): the gh-2813
// voice2voice merge deliberately reseed the floor again —
// onnxruntime-c/-objc 1.23.0 static pods link into the Runner
// executable (10178400 -> 28815088, +183.1%) and the silero_vad.onnx
// VAD model asset ships in flutter_assets (+2327524, NEW row), so
// scripts/size_budget/fa-ios.tsv is now the gh-2826 shape (run
// 51731489696, TOTAL 149863062). The jsr 0.4.213 bundle rows are
// byte-identical in that reseed (the overrides below stay as the
// no-op guard), the fixture TOTAL travels with the floor const below,
// and the
// gh-2826 row-level ack (Runner/App/silero keep-set) is pinned by
// IosFaVoiceOnxRatchetTest in scripts/test_size_manifest.py.
//
// Supersedes test/ci_2337_macos_size_floor_test.dart: that test pinned
// the v1.0.756 (jsr 0.4.208) shape byte-exactly and reds once the floor
// moves to this shape (the pin travels with the floor, per-ticket
// named — gh-2337's own supersession of test/ci_2088_macos_arm64_size_
// floor_test.dart). The old-shape artifact still gates green against
// the new floor (shrinkage is an improvement, the ratchet's own
// semantics), so no coverage is lost: this file pins the iOS floor
// two ways — the floor ci_2337 never covered. The macOS floors this
// file's first revision also pinned were reseeded again by gh-2817
// (their TOTALs moved past the shapes seeded here) and that ticket's
// test/ci_2817_macos_size_floor_test.dart owns the macOS pins now —
// the pin travels with the floor, so the macOS coverage moved with it.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The baseline the build-mobile.yml iOS gate reads (#1331).
const iosBaseline = 'scripts/size_budget/fa-ios.tsv';

/// js_widget_runtime 0.4.213 bundle sizes (pub.dev archive
/// js_widget_runtime-0.4.213.tar.gz, `stat -c %s` byte-verified, and
/// equal to the gate's own GREW output in run 50735101506).
const jsr213WebBytes = 990622;
const jsr213NativeBytes = 1029324;

/// iOS artifact TOTAL of the shipped shape: 149,863,062 (the gh-2826
/// voice/ONX reseed — 127,304,572 jsr 0.4.213 + 18,636,688 Runner +
/// 2,327,524 silero_vad.onnx + 1,568,640 App voice code + smaller rows)
/// + 8,679,182 (the gh-2918 smart_turn_v3.onnx NEW row — the
/// v1.0.937 break's asset, projected + reseeded pre-merge) =
/// 158,542,244 — the committed floor's TOTAL row (the pin travels with
/// the floor, the gh-2817 macOS precedent).
const iosNewTotalBytes = 158542244;

/// Builds a directory artifact with the failing run's shape: the
/// committed baseline rows, with every `js_widget_runtime/.../three/`
/// row overridden to the jsr 0.4.213 byte sizes — plus filler files
/// (< the 64 KiB tracking floor) carrying the sub-floor payload so the
/// fixture TOTAL matches the shipped artifact.
Directory buildArtifactFixture(int artifactTotalBytes, String baselinePath) {
  final rows = File(baselinePath)
      .readAsLinesSync()
      .where((l) => l.isNotEmpty)
      .map((l) {
        final split = l.split('\t');
        var size = int.parse(split[0]);
        final name = split[1];
        if (name.endsWith('jsr_three_web.js')) {
          size = jsr213WebBytes;
        } else if (name.endsWith('jsr_three_native.js')) {
          size = jsr213NativeBytes;
        }
        return [size, name];
      })
      .toList();
  final dir = Directory.systemTemp.createTempSync('gh2815_artifact');
  addTearDown(() => dir.deleteSync(recursive: true));
  var trackedSum = 0;
  for (final row in rows) {
    if (row[1] == 'TOTAL') continue;
    writeSparseFile(File('${dir.path}/${row[1] as String}'), row[0] as int);
    trackedSum += row[0] as int;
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
  test('the iOS floor exists and carries a TOTAL row (gh-2815)', () {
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

  test(
    'the committed iOS floor pins the jsr 0.4.213 bundle rows (gh-2815)',
    () {
      for (final path in [iosBaseline]) {
        final rows = <String, int>{};
        for (final line in File(path).readAsLinesSync()) {
          if (line.isEmpty) continue;
          final split = line.split('\t');
          rows[split[1]] = int.parse(split[0]);
        }
        final jsrRows =
            rows.keys.where((k) => k.contains('js_widget_runtime')).toList()
              ..sort();
        expect(
          rows[jsrRows.firstWhere((k) => k.endsWith('jsr_three_web.js'))],
          jsr213WebBytes,
          reason:
              '$path must pin the js_widget_runtime 0.4.213 web bundle '
              'size — the 0.4.208 floor (859983) reds every iOS/macOS '
              'leg with `GREW +15.2% ... 859983 -> 990622` '
              '(run 50735101506)',
        );
        expect(
          rows[jsrRows.firstWhere((k) => k.endsWith('jsr_three_native.js'))],
          jsr213NativeBytes,
          reason:
              '$path must pin the js_widget_runtime 0.4.213 native '
              'bundle size — the 0.4.208 floor (898758) breaches at '
              '+14.5%, past the +5% budget',
        );
        expect(
          rows[jsrRows.firstWhere((k) => k.endsWith('three_r1.shaderbundle'))],
          612752,
          reason: 'the R1 shader bundle is unchanged by the bump',
        );
      }
    },
  );

  test('iOS floor gates the jsr 0.4.213 artifact shape green (gh-2815)', () {
    final artifact = buildArtifactFixture(iosNewTotalBytes, iosBaseline);
    final result = runGate(artifact: artifact, baselinePath: iosBaseline);
    expect(
      result.exitCode,
      0,
      reason:
          'the committed iOS floor must accept the shipped jsr 0.4.213 '
          'shape — run 50735101506 red the leg with `GREW +15.2% ... '
          '859983 -> 990622` (intentional jsr bump, the gate\'s own '
          'reseed case; the extension floor already carries the same '
          'bytes). Gate output:\n${result.stdout}\n${result.stderr}',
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
      '(gh-2815)', () {
    final artifact = buildArtifactFixture(iosNewTotalBytes, iosBaseline);
    final reseedDir = Directory.systemTemp.createTempSync('gh2815_reseed_ios');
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
          'path-sorted, TOTAL 158,542,244 — the gh-2918 '
          'smart_turn_v3.onnx reseed on top of the gh-2826 voice/ONX '
          'shape) — any hand-edit drift '
          'desyncs the floor from what the gate would have seeded',
    );
  });
}
