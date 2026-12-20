// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2807 — the v1.0.899 tag train red twice off ONE root cause: the
// build-macos child (run 50646681873, job "Build macOS x86_64") failed
// the "Size manifest + budget gate (mac zip)" step on the stale app
// floors the jsr 0.4.213 three.js bump left behind —
//   GREW + 14.5%  .../packages/js_widget_runtime/assets/three/
//                 jsr_three_native.js   898758 -> 1029324
//   GREW + 15.2%  .../packages/js_widget_runtime/assets/three/
//                 jsr_three_web.js      859983 -> 990622
// → the parent pre-stage wait expired (rc 1, "the set cannot land
// inside this train's window"), the train published WITHOUT the macOS
// app set, and the gh-2718 gate red fail-closed (published releases are
// immutable for fa-* assets, gh-2042 — the next green train re-ships).
//
// Why stale: the jsr 0.4.213 upgrade ships larger THREE r186-era
// bundles (byte-verified against pub
// js_widget_runtime-0.4.213.tar.gz: native 1029324 B, web 990622 B,
// test/assets copy 990622 B, three_r1.shaderbundle 612752 B unchanged),
// but only the EXTENSION floor had been reseeded (fa-extension.tsv +
// ci_2030 already carry 1029324/990622). The app floors (gh-2337 pin)
// still carried the pre-bump 898758/859983. Intentional growth → the
// gate's own documented remediation (the gh-2088 / gh-1820 / gh-1954 /
// gh-2030 / gh-2337 reseed precedent): commit the reseeded floor.
//
// Floor evidence, per file:
//   fa-macos-x64.tsv   — the gate's byte-exact `--reseed` output for the
//     FAILING run's authoritative manifest table (59 rows ≥ 64 KiB +
//     TOTAL, printed by the gate itself into run 50646681873 and pinned
//     below as [x64ArtifactManifest]). The reseed also bakes in the
//     in-budget drift that run showed on unrelated rows (App AOT
//     +4.5%, OrderedSet −16 B, flutter_inappwebview_macos −496 B,
//     Fa binary +17888 B, TOTAL 81153036 -> 82733407) — the floor is
//     what the gate would have seeded, nothing hand-massaged.
//   fa-macos-arm64.tsv — no real v1.0.899 arm64 artifact exists (the
//     arm64 app leg never ran in that train), so the floor keeps its
//     last-known-good rows and only the jsr-verified rows move
//     (TOTAL 78493725 -> 78754930, +261205 = the two asset deltas).
//   fa-ios.tsv         — same bump-only shape, PLUS the iOS-shipped
//     test/assets/jsr_three_web.js copy (859983 -> 990622; the mac zips
//     prune packages/js_widget_runtime/test, the IPA does not):
//     TOTAL 126912728 -> 127304572 (+391844 = 3 × asset deltas).
//
// This test pins all three floors:
//   1. the REAL gate (`scripts/size_manifest.py check`) against the
//     REAL committed x64 floor and the failing run's manifest table
//     must go GREEN — before the reseed it exits 1 with the very two
//     GREW lines above;
//   2. a `--reseed` round-trip from that table rewrites the x64 floor
//     BYTE-IDENTICAL to the committed file (no hand-massaged rows, no
//     sort/format drift);
//   3. a REGRESSION pin: reverting the jsr rows to the stale
//     pre-bump sizes must RED the gate against the same table — the
//     gh-2807 failure mode can never silently come back;
//   4. arm64 + iOS floor coherence: TOTAL rows, jsr rows at the
//     jsr-verified sizes, and the shipped artifact shape gates green.
//
// Supersedes test/ci_2337_macos_size_floor_test.dart: that test pinned
// the v1.0.756 shape byte-exactly and reds once the floor moves to this
// shape (the pin travels with the floor, per-ticket named).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The baselines the build-macos.yml mac-zip gate (x64/arm64) and the
/// build-mobile.yml IPA gate (iOS) read.
const x64Baseline = 'scripts/size_budget/fa-macos-x64.tsv';
const arm64Baseline = 'scripts/size_budget/fa-macos-arm64.tsv';
const iosBaseline = 'scripts/size_budget/fa-ios.tsv';

/// v1.0.899 x86_64 zip TOTAL (run 50646681873 gate-printed manifest,
/// uncompressed bytes — includes the sub-64 KiB payload below the
/// manifest floor).
const x64ArtifactTotalBytes = 82733407;

/// The pre-reseed (gh-2337-era) x64 floor TOTAL — the stale value the
/// v1.0.899 artifact grew past on the jsr rows.
const x64StaleFloorTotalBytes = 81153036;

/// The jsr 0.4.213 three.js bundle sizes (pub byte-verified; the gate
/// printed the same numbers for the x64 zip).
const jsrNativeBytes = 1029324;
const jsrWebBytes = 990622;

/// The stale pre-bump jsr row sizes the gh-2807 regression pin reverts
/// to.
const jsrStaleNativeBytes = 898758;
const jsrStaleWebBytes = 859983;

/// The gate-printed manifest of the failing run's x64 artifact (run
/// 50646681873, job "Build macOS x86_64", step "Size manifest + budget
/// gate (mac zip)"): every row ≥ 64 KiB + TOTAL, `<bytes>\t<path>`,
/// path-sorted — the exact `size_manifest.py --reseed` output shape.
const x64ArtifactManifest = [
  [29855712, 'Fa.app/Contents/Frameworks/App.framework/Versions/A/App'],
  [
    119881,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/NOTICES.Z',
  ],
  [
    90384,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Geist-Bold.ttf',
  ],
  [
    90360,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Geist-ExtraBold.ttf',
  ],
  [
    90388,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Geist-Medium.ttf',
  ],
  [
    90344,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Geist-Regular.ttf',
  ],
  [
    90460,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Geist-SemiBold.ttf',
  ],
  [
    101980,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/GeistMono-Medium.ttf',
  ],
  [
    101868,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/GeistMono-Regular.ttf',
  ],
  [
    101888,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/GeistMono-SemiBold.ttf',
  ],
  [
    137784,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexMono-Bold.ttf',
  ],
  [
    136704,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexMono-Medium.ttf',
  ],
  [
    135580,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexMono-Regular.ttf',
  ],
  [
    140216,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexMono-SemiBold.ttf',
  ],
  [
    218136,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexSans-Bold.ttf',
  ],
  [
    218256,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexSans-Medium.ttf',
  ],
  [
    218076,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexSans-Regular.ttf',
  ],
  [
    218240,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/IBMPlexSans-SemiBold.ttf',
  ],
  [
    420428,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Inter-Bold.ttf',
  ],
  [
    344000,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Inter-ExtraBold.ttf',
  ],
  [
    417300,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Inter-Medium.ttf',
  ],
  [
    411640,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Inter-Regular.ttf',
  ],
  [
    419744,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Inter-SemiBold.ttf',
  ],
  [
    274096,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/JetBrainsMono-Bold.ttf',
  ],
  [
    115032,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/JetBrainsMono-ExtraBold.ttf',
  ],
  [
    115212,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/JetBrainsMono-Medium.ttf',
  ],
  [
    270224,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/JetBrainsMono-Regular.ttf',
  ],
  [
    115084,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/JetBrainsMono-SemiBold.ttf',
  ],
  [
    97424,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Manrope-Bold.ttf',
  ],
  [
    98056,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Manrope-ExtraBold.ttf',
  ],
  [
    97536,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Manrope-Medium.ttf',
  ],
  [
    97436,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Manrope-Regular.ttf',
  ],
  [
    97584,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/Manrope-SemiBold.ttf',
  ],
  [
    96468,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/PlusJakartaSans-Bold.ttf',
  ],
  [
    96480,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/PlusJakartaSans-ExtraBold.ttf',
  ],
  [
    96600,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/PlusJakartaSans-Medium.ttf',
  ],
  [
    96572,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/PlusJakartaSans-Regular.ttf',
  ],
  [
    96596,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/PlusJakartaSans-SemiBold.ttf',
  ],
  [
    88256,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/SpaceGrotesk-Bold.ttf',
  ],
  [
    88328,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/SpaceGrotesk-Medium.ttf',
  ],
  [
    88300,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/SpaceGrotesk-Regular.ttf',
  ],
  [
    88216,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/fonts/SpaceGrotesk-SemiBold.ttf',
  ],
  [
    82244,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/flutter_inappwebview/assets/t_rex_runner/t-rex.html',
  ],
  [
    89344,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/flutter_inappwebview_web/assets/web/web_support.js',
  ],
  [
    1029324,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/js_widget_runtime/assets/three/jsr_three_native.js',
  ],
  [
    990622,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/js_widget_runtime/assets/three/jsr_three_web.js',
  ],
  [
    612752,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/js_widget_runtime/assets/three/three_r1.shaderbundle',
  ],
  [
    721160,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/liquid_glass_widgets/shaders/liquid_glass_geometry_blended.frag',
  ],
  [
    15496944,
    'Fa.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS',
  ],
  [
    864880,
    'Fa.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/Resources/icudtl.dat',
  ],
  [
    99488,
    'Fa.app/Contents/Frameworks/OrderedSet.framework/Versions/A/OrderedSet',
  ],
  [
    104208,
    'Fa.app/Contents/Frameworks/cupertino_http.framework/Versions/A/cupertino_http',
  ],
  [
    2311680,
    'Fa.app/Contents/Frameworks/flutter_inappwebview_macos.framework/Versions/A/flutter_inappwebview_macos',
  ],
  [
    203232,
    'Fa.app/Contents/Frameworks/objective_c.framework/Versions/A/objective_c',
  ],
  [
    932256,
    'Fa.app/Contents/Frameworks/quickjs_bridge.framework/Versions/A/quickjs_bridge',
  ],
  [1697776, 'Fa.app/Contents/Frameworks/sqlite3.framework/Versions/A/sqlite3'],
  [19701952, 'Fa.app/Contents/MacOS/Fa'],
  [188792, 'Fa.app/Contents/Resources/Assets.car'],
  [82733407, 'TOTAL'],
];

/// Builds a directory artifact with the given shape: one sparse file
/// (st_size is all `size_manifest.py` reads) per manifest row + filler
/// files (< the 64 KiB tracking floor, so they only move the TOTAL)
/// carrying the sub-floor payload the real zip had.
Directory buildArtifactFixture(List<List<Object>> rows) {
  final dir = Directory.systemTemp.createTempSync('gh2807_artifact');
  addTearDown(() => dir.deleteSync(recursive: true));
  var trackedSum = 0;
  for (final row in rows) {
    if (row[1] == 'TOTAL') continue;
    writeSparseFile(File('${dir.path}/${row[1] as String}'), row[0] as int);
    trackedSum += row[0] as int;
  }
  // Sub-floor payload: TOTAL − Σ(tracked rows), spread over files each
  // below the 64 KiB manifest floor.
  final total = rows.singleWhere((r) => r[1] == 'TOTAL')[0] as int;
  final fillerBytes = total - trackedSum;
  expect(fillerBytes, greaterThanOrEqualTo(0));
  const fillerChunk = 62183;
  final fillerCount = (fillerBytes / fillerChunk).ceil();
  for (var i = 0; i < fillerCount; i++) {
    final last = i == fillerCount - 1;
    writeSparseFile(
      File(
        '${dir.path}/Fa.app/Contents/Resources/_sub_floor_payload/'
        'filler_$i.bin',
      ),
      last ? fillerBytes - fillerChunk * (fillerCount - 1) : fillerChunk,
    );
  }
  return dir;
}

/// The committed baseline rows as `<bytes, path>` pairs, TOTAL last.
List<List<Object>> baselineRows(String path) =>
    File(path).readAsLinesSync().where((l) => l.isNotEmpty).map((l) {
      final split = l.split('\t');
      return [int.parse(split[0]), split[1]];
    }).toList();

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
  List<String> extraArgs = const [],
}) => Process.runSync(
  'python3',
  [
    'scripts/size_manifest.py',
    'check',
    artifact.path,
    '--baseline',
    baselinePath,
    if (reseed) '--reseed',
    ...extraArgs,
  ],
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

void main() {
  test('all three app size floors exist and carry a TOTAL row (gh-2807)', () {
    for (final path in [x64Baseline, arm64Baseline, iosBaseline]) {
      final file = File(path);
      expect(
        file.existsSync(),
        isTrue,
        reason:
            '$path must be committed — the build gates read it with '
            '--init-if-missing, so a missing floor silently arms nothing '
            'and the gate self-seeds transiently every run',
      );
      final total = baselineRows(path).map((r) => r[1]).contains('TOTAL');
      expect(total, isTrue, reason: '$path must carry a TOTAL row');
    }
  });

  test('x64 floor gates the v1.0.899 artifact shape green (gh-2807)', () {
    final artifact = buildArtifactFixture(x64ArtifactManifest);
    final result = runGate(artifact: artifact, baselinePath: x64Baseline);
    expect(
      result.exitCode,
      0,
      reason:
          'the committed x64 floor must accept the shipped v1.0.899 '
          'shape — run 50646681873 red the leg with `GREW +14.5% '
          'jsr_three_native.js 898758 -> 1029324` + `GREW +15.2% '
          'jsr_three_web.js 859983 -> 990622` (intentional jsr 0.4.213 '
          'growth, the gate\'s own reseed case). Gate output:\n'
          '${result.stdout}\n${result.stderr}',
    );
    expect(result.stdout, contains('size budget OK'));
  });

  test('committed x64 floor is the byte-exact --reseed output for that shape '
      '(gh-2807)', () {
    final artifact = buildArtifactFixture(x64ArtifactManifest);
    final reseedDir = Directory.systemTemp.createTempSync('gh2807_reseed_x64');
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
      File(x64Baseline).readAsBytesSync(),
      reason:
          'the committed $x64Baseline must be the byte-exact '
          '`--reseed` output for the shipped v1.0.899 shape (59 rows '
          '≥ 64 KiB + TOTAL, path-sorted) — any hand-edit drift '
          'desyncs the floor from what the gate would have seeded',
    );
  });

  test('reverting the jsr rows to the stale sizes REDS the gate on the '
      'v1.0.899 shape (gh-2807 regression pin)', () {
    final artifact = buildArtifactFixture(x64ArtifactManifest);
    final reseedDir = Directory.systemTemp.createTempSync('gh2807_stale_x64');
    addTearDown(() => reseedDir.deleteSync(recursive: true));
    final stale = '${reseedDir.path}/stale.tsv';
    final rebuilt = baselineRows(x64Baseline)
        .map((row) {
          final name = (row[1] as String).split('/').last;
          if (name == 'jsr_three_native.js') {
            return [jsrStaleNativeBytes, row[1]];
          }
          if (name == 'jsr_three_web.js') return [jsrStaleWebBytes, row[1]];
          return row;
        })
        .map((row) => '${row[0]}\t${row[1]}')
        .join('\n');
    File(stale).writeAsStringSync('$rebuilt\n');
    final result = runGate(artifact: artifact, baselinePath: stale);
    expect(result.exitCode, 1);
    expect(result.stdout, contains('size budget regression'));
    expect(result.stdout, contains('jsr_three_native.js'));
    expect(result.stdout, contains('jsr_three_web.js'));
  });

  test('arm64 floor carries the jsr-verified rows on its last-known-good '
      'shape (gh-2807)', () {
    final rows = baselineRows(arm64Baseline);
    final byPath = {for (final r in rows) r[1] as String: r[0] as int};
    expect(
      byPath['TOTAL'],
      78754930,
      reason:
          '78493725 + 261205 — the two jsr asset deltas; no other '
          'row moves (no real v1.0.899 arm64 artifact exists to reseed '
          'from)',
    );
    expect(byPath.length, 60, reason: '59 tracked rows + TOTAL');
    final three = byPath.keys
        .where((k) => k.contains('js_widget_runtime/assets/three'))
        .toList();
    expect(three, hasLength(3));
    expect(
      byPath[three.firstWhere((k) => k.endsWith('jsr_three_native.js'))],
      jsrNativeBytes,
    );
    expect(
      byPath[three.firstWhere((k) => k.endsWith('jsr_three_web.js'))],
      jsrWebBytes,
    );
    // The shipped (baseline-derived) shape must gate green.
    final artifact = buildArtifactFixture(rows);
    final result = runGate(artifact: artifact, baselinePath: arm64Baseline);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('size budget OK'));
  });

  test('iOS floor carries the jsr-verified rows incl. the shipped test '
      'asset copy (gh-2807)', () {
    final rows = baselineRows(iosBaseline);
    final byPath = {for (final r in rows) r[1] as String: r[0] as int};
    expect(byPath['TOTAL'], 127304572, reason: '126912728 + 391844');
    final assetPrefix =
        'Payload/Runner.app/Frameworks/App.framework/flutter_assets/';
    expect(
      byPath['${assetPrefix}packages/js_widget_runtime/assets/three/'
          'jsr_three_native.js'],
      jsrNativeBytes,
    );
    expect(
      byPath['${assetPrefix}packages/js_widget_runtime/assets/three/'
          'jsr_three_web.js'],
      jsrWebBytes,
    );
    expect(
      byPath['${assetPrefix}packages/js_widget_runtime/test/assets/'
          'jsr_three_web.js'],
      jsrWebBytes,
      reason:
          'the IPA ships the pub package test fixture copy — the '
          'mac zips prune packages/js_widget_runtime/test, the IPA does '
          'not (build-mobile.yml has no such prune)',
    );
    // The shipped (baseline-derived) shape must gate green under the
    // exact build-mobile.yml invocation (same --forbid list).
    final artifact = buildArtifactFixture(rows);
    final result = runGate(
      artifact: artifact,
      baselinePath: iosBaseline,
      extraArgs: const [
        '--forbid',
        r'^Symbols/',
        '--forbid',
        r'coach_anny\.glb$',
      ],
    );
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    expect(result.stdout, contains('size budget OK'));
  });
}
