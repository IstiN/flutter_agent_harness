// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2896 — the v1.0.932 release train (build-macos run 52933052403)
// failed the "Size manifest + budget gate (mac zip)" step: the gh-2875
// dependency refresh (0d52f418, PR #2877: cupertino_http ^2.0.2 ->
// ^3.3.0 — the release-blocking iOS TestFlight SIGABRT fix,
// dart-lang/http#1894 — plus sqlite3 ^3.5.1 -> ^3.9.5 and the Tier-1
// batch across every manifest; gh-2878 fork sync aaf57c37 on top)
// shipped native-assets frameworks past the committed v1.0.917 floors
// (gh-2846 reseed, run 52239103490) — the gate's exact breaches:
//
//   GREW + 5.0%  Fa.app/Contents/Frameworks/App.framework/Versions/A/App
//                30776256 -> 32316000        (x64, a hair over the line)
//   GREW +36.3%  Fa.app/Contents/Frameworks/cupertino_http.framework/
//                Versions/A/cupertino_http  104208 -> 142064   (x64)
//   GREW + 7.1%  Fa.app/Contents/Frameworks/sqlite3.framework/Versions/
//                A/sqlite3                 1671040 -> 1789568  (arm64)
//
// Everything else stayed under budget (arm64 App +4.88%, cupertino_http
// arm64 +3.51%, objective_c +1.35% both arches, sqlite3 x64 +2.16%;
// one NEW row liquid_glass_render.frag 224352 = 0.2% of TOTAL, under
// the 5% share). Intentional shipped weight — the cupertino_http 3.x
// bump is the release-blocking SIGABRT fix, not revertible — so the
// gate's own documented remediation applies (the gh-2088 / gh-1820 /
// gh-1954 / gh-2030 / gh-2337 / gh-2846 reseed precedent): commit the
// reseeded floor from the failing run's artifact manifest.
//
// The zips again were NOT uploaded (the size-baselines-macos artifact
// carries the stale committed floors; the app zips are never attached
// on a red gate), so the authoritative evidence is the manifest table
// the gate itself printed into the run 52933052403 logs, byte-copied
// into the embedded manifests below (the exact `--reseed` output
// shape):
//   - arm64: 62 rows + TOTAL 116293892 (the gh-2896 reseed shape)
//   - x64:   61 rows + TOTAL 123267041
//
// gh-2918 reseed (the pin travels with the floor, the gh-2896
// precedent): the smart-turn asset (PR #2898, smart_turn_v3.onnx
// 8,679,182 B) ships on every platform; the v1.0.932 floors lacked the
// row, the v1.0.937 tag train red at `TOTAL-1P +7.5%/+7.1%` (run
// 53051985509, ci-red #2910) and PR #2911 reseeded after the fact.
// This tree carries the PRE-reseed shape — the floor is moved by the
// gh-2918 PR itself via the new PR-time projection's reseed
// (scripts/size_project_pr.py): one NEW tracked row per arch, TOTAL
// = the v1.0.932 shape + 8,679,182 (arm64 124,973,074 — +7.5% vs the
// v1.0.932 floor; x64 131,946,223 — +7.0%). test/
// ci_2918_pr_size_projection_test.dart pins the projection + the
// reseed byte-exactness; this file keeps pinning the floor-vs-artifact
// round trip at the new shape.
//
// This test pins both floors, two ways each (the gh-2337 structure):
//   1. the REAL gate (`scripts/size_manifest.py check`) run against the
//      REAL committed baseline and a fixture of the run's artifact shape
//      must go GREEN — before the reseed it exits 1 with the very
//      `GREW +36.3% 104208 -> 142064` / `GREW +5.0% 30776256 ->
//      32316000` / `GREW +7.1% 1671040 -> 1789568` regressions that red
//      the leg (the pre-recorded RED prediction);
//   2. a `--reseed` round-trip from the same fixture rewrites the
//      baseline BYTE-IDENTICAL to the committed file — the committed
//      floor stays the exact `--reseed` output shape for the shipped
//      artifact (no hand-massaged rows, no sort/format drift).
//
// gh-2896 reseed (the pin travels with the floor, the gh-2846
// precedent): the cupertino_http 3.3.0 / sqlite3 3.9.5 / App AOT rows
// above moved; the voice-onx rows are byte-identical to the v1.0.917
// shape (libonnxruntime.1.21.0.dylib arm64 31679008 / x64 35866048,
// silero_vad.onnx 2327524 — acked by MacosFaVoiceOnxRatchetTest in
// scripts/test_size_manifest.py, still green); the jsr 0.4.213 three.js
// rows are unchanged (1029324 / 990622 / 612752); the #1096 diet
// evictions hold (no wasm_run_flutter.framework / assets/wasm rows).
//
// Supersedes the v1.0.917 shape pin of gh-2846: that test pinned the
// v1.0.917 (voice-onx) shape byte-exactly and reds once the floor
// moves to this shape (the pin travels with the floor, per-ticket
// named).
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// The arm64 baseline the build-macos.yml mac-zip gate reads.
const arm64Baseline = 'scripts/size_budget/fa-macos-arm64.tsv';

/// The x64 baseline the same gate reads (`baseline_arch=x64` for the
/// x86_64 matrix leg).
const x64Baseline = 'scripts/size_budget/fa-macos-x64.tsv';

/// v1.0.932 arm64 zip TOTAL (run 52933052403 gate output, uncompressed
/// bytes — includes the sub-64 KiB payload below the manifest floor;
/// the gh-2896 reseed of the v1.0.917 floor 115035663).
const arm64ArtifactTotalBytes = 124973074;

/// v1.0.932 x86_64 zip TOTAL (same run, "Build macOS x86_64" gate; the
/// gh-2896 reseed of the v1.0.917 floor 121980767).
const x64ArtifactTotalBytes = 131946223;

/// The rows that breached the +5% per-line budget and red run
/// 52933052403, per baseline_arch — the gate's exact GREW lines
/// (old -> new bytes), the pre-recorded RED prediction.
const gh2896Breaches = <String, List<List<Object>>>{
  'arm64': [
    [
      'Fa.app/Contents/Frameworks/sqlite3.framework/Versions/A/sqlite3',
      1671040,
      1789568,
    ],
  ],
  'x64': [
    [
      'Fa.app/Contents/Frameworks/App.framework/Versions/A/App',
      30776256,
      32316000,
    ],
    [
      'Fa.app/Contents/Frameworks/cupertino_http.framework/Versions/A/'
          'cupertino_http',
      104208,
      142064,
    ],
  ],
};

/// The gate-printed manifest of the failing run's arm64 artifact
/// (run 52933052403, job "Build macOS arm64", the gh-2896
/// cupertino-http-3 shape): every row ≥ 64 KiB, path-sorted — the exact
/// `size_manifest.py --reseed` output shape.
const arm64ArtifactManifest = [
  [31373184, 'Fa.app/Contents/Frameworks/App.framework/Versions/A/App'],
  [
    119929,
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
    2327524,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/models/silero_vad.onnx',
  ],
  [
    8679182,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/models/smart_turn_v3.onnx',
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
    105920,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/liquid_glass_widgets/shaders/liquid_glass_geometry_blended.frag',
  ],
  [
    224352,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/liquid_glass_widgets/shaders/liquid_glass_render.frag',
  ],
  [
    14768848,
    'Fa.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/FlutterMacOS',
  ],
  [
    864880,
    'Fa.app/Contents/Frameworks/FlutterMacOS.framework/Versions/A/Resources/icudtl.dat',
  ],
  [
    127344,
    'Fa.app/Contents/Frameworks/OrderedSet.framework/Versions/A/OrderedSet',
  ],
  [
    141472,
    'Fa.app/Contents/Frameworks/cupertino_http.framework/Versions/A/cupertino_http',
  ],
  [
    2280288,
    'Fa.app/Contents/Frameworks/flutter_inappwebview_macos.framework/Versions/A/flutter_inappwebview_macos',
  ],
  [
    79552,
    'Fa.app/Contents/Frameworks/flutter_js.framework/Versions/A/flutter_js',
  ],
  [31679008, 'Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib'],
  [
    204896,
    'Fa.app/Contents/Frameworks/objective_c.framework/Versions/A/objective_c',
  ],
  [
    844320,
    'Fa.app/Contents/Frameworks/quickjs_bridge.framework/Versions/A/quickjs_bridge',
  ],
  [1789568, 'Fa.app/Contents/Frameworks/sqlite3.framework/Versions/A/sqlite3'],
  [18686976, 'Fa.app/Contents/MacOS/Fa'],
  [188792, 'Fa.app/Contents/Resources/Assets.car'],
  [124973074, 'TOTAL'],
];

/// The gate-printed manifest of the failing run's x86_64 artifact
/// (run 52933052403, job "Build macOS x86_64", the gh-2896
/// cupertino-http-3 shape).
const x64ArtifactManifest = [
  [32316000, 'Fa.app/Contents/Frameworks/App.framework/Versions/A/App'],
  [
    119929,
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
    2327524,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/models/silero_vad.onnx',
  ],
  [
    8679182,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/models/smart_turn_v3.onnx',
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
    105920,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/liquid_glass_widgets/shaders/liquid_glass_geometry_blended.frag',
  ],
  [
    224352,
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/packages/liquid_glass_widgets/shaders/liquid_glass_render.frag',
  ],
  [
    15497008,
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
    142064,
    'Fa.app/Contents/Frameworks/cupertino_http.framework/Versions/A/cupertino_http',
  ],
  [
    2311680,
    'Fa.app/Contents/Frameworks/flutter_inappwebview_macos.framework/Versions/A/flutter_inappwebview_macos',
  ],
  [35866048, 'Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib'],
  [
    205968,
    'Fa.app/Contents/Frameworks/objective_c.framework/Versions/A/objective_c',
  ],
  [
    932256,
    'Fa.app/Contents/Frameworks/quickjs_bridge.framework/Versions/A/quickjs_bridge',
  ],
  [1734448, 'Fa.app/Contents/Frameworks/sqlite3.framework/Versions/A/sqlite3'],
  [19829872, 'Fa.app/Contents/MacOS/Fa'],
  [188792, 'Fa.app/Contents/Resources/Assets.car'],
  [131946223, 'TOTAL'],
];

/// Builds a directory standing in for the run's artifact: one real
/// file (st_size is all `size_manifest.py` reads) per manifest row +
/// filler files (< the 64 KiB tracking floor, so they only move the
/// TOTAL) carrying the sub-floor payload the real zip had.
Directory buildArtifactFixture(
  int artifactTotalBytes,
  List<List<Object>> rows,
) {
  final dir = Directory.systemTemp.createTempSync('gh2817_artifact');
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

Map<String, int> readBaseline(String path) {
  final rows = <String, int>{};
  for (final line in File(path).readAsLinesSync()) {
    if (line.isEmpty) continue;
    final split = line.split('\t');
    rows[split[1]] = int.parse(split[0]);
  }
  return rows;
}

void main() {
  test('both mac arch baselines exist and carry a TOTAL row (gh-2896)', () {
    for (final path in [arm64Baseline, x64Baseline]) {
      final file = File(path);
      expect(
        file.existsSync(),
        isTrue,
        reason:
            '$path must be committed — the build-macos.yml gate reads it '
            'with --init-if-missing, so a missing floor silently arms '
            'nothing and the gate self-seeds transiently every run',
      );
      expect(
        readBaseline(path).containsKey('TOTAL'),
        isTrue,
        reason: '$path must carry a TOTAL row',
      );
    }
  });

  test('floors carry the gh-2875 refresh rows at their shipped sizes '
      '(gh-2896)', () {
    for (final spec in [
      (arch: 'arm64', path: arm64Baseline, rows: arm64ArtifactManifest),
      (arch: 'x64', path: x64Baseline, rows: x64ArtifactManifest),
    ]) {
      final floor = readBaseline(spec.path);
      for (final breach in gh2896Breaches[spec.arch]!) {
        final name = breach[0] as String;
        expect(
          floor[name],
          breach[2],
          reason:
              '$name moved ${breach[1]} -> ${breach[2]} in the gh-2875 '
              'dependency refresh (cupertino_http ^3.3.0 native-assets '
              'framework / sqlite3 ^3.9.5 / App AOT growth, the breach '
              'that red run 52933052403) — the committed floor in '
              '${spec.path} must carry the shipped size or the gate '
              're-reds the leg on the next publish',
        );
      }
    }
  });

  test('arm64 floor is the gh-2918 shape (63 rows + TOTAL 124973074, '
      'gh-2817 + gh-2846 + gh-2896 + gh-2918)', () {
    final rows = readBaseline(arm64Baseline);
    expect(
      rows['TOTAL'],
      arm64ArtifactTotalBytes,
      reason:
          "the committed arm64 floor must be the reseeded gh-2918 shape "
          "(the v1.0.932 gate-printed manifest + the smart_turn_v3.onnx "
          'row, projected by scripts/size_project_pr.py) — the growth is '
          "intentional, the gate's own reseed case",
    );
    expect(rows.length, 64, reason: '63 tracked rows + TOTAL');
    expect(
      rows.keys.where((k) => k.contains('js_widget_runtime/assets/three')),
      hasLength(3),
      reason: 'native + web bundles + three_r1.shaderbundle',
    );
  });

  test('x64 floor is the gh-2918 shape (62 rows + TOTAL 131946223, '
      'gh-2817 + gh-2846 + gh-2896 + gh-2918)', () {
    final rows = readBaseline(x64Baseline);
    expect(
      rows['TOTAL'],
      x64ArtifactTotalBytes,
      reason:
          'the committed x64 floor must be the reseeded gh-2918 shape '
          '(the v1.0.932 gate-printed manifest + the smart_turn_v3.onnx '
          'row, projected by scripts/size_project_pr.py)',
    );
    expect(rows.length, 63, reason: '62 tracked rows + TOTAL');
  });

  test('arm64 floor gates the v1.0.932 artifact shape green (gh-2896)', () {
    final artifact = buildArtifactFixture(
      arm64ArtifactTotalBytes,
      arm64ArtifactManifest,
    );
    final result = runGate(artifact: artifact, baselinePath: arm64Baseline);
    expect(
      result.exitCode,
      0,
      reason:
          'the committed arm64 floor must accept the shipped gh-2918 '
          'shape (v1.0.932 + smart_turn_v3.onnx) — the pre-reseed floor '
          'red runs 52933052403 (gh-2875) and 53051985509 (v1.0.937, '
          'the smart-turn NEW row) (intentional growth, '
          "the gate's own reseed case). Gate "
          'output:\n${result.stdout}\n${result.stderr}',
    );
    expect(result.stdout, contains('size budget OK'));
  });

  test('committed arm64 floor is the byte-exact --reseed output for that '
      'shape (gh-2896)', () {
    final artifact = buildArtifactFixture(
      arm64ArtifactTotalBytes,
      arm64ArtifactManifest,
    );
    final reseedDir = Directory.systemTemp.createTempSync(
      'gh2896_reseed_arm64',
    );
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
      File(arm64Baseline).readAsBytesSync(),
      reason:
          'the committed $arm64Baseline must be the byte-exact '
          '`--reseed` output for the shipped gh-2918 shape (63 rows '
          '≥ 64 KiB + TOTAL, path-sorted) — any hand-edit drift '
          'desyncs the floor from what the gate would have seeded',
    );
  });

  test('x64 floor gates the v1.0.932 artifact shape green (gh-2896)', () {
    final artifact = buildArtifactFixture(
      x64ArtifactTotalBytes,
      x64ArtifactManifest,
    );
    final result = runGate(artifact: artifact, baselinePath: x64Baseline);
    expect(
      result.exitCode,
      0,
      reason:
          'the committed x64 floor must accept the shipped gh-2918 '
          'shape (v1.0.932 + smart_turn_v3.onnx) — the pre-reseed '
          'floors red runs 52933052403 (`GREW +36.3% cupertino_http`) '
          'and 53051985509 (`TOTAL-1P +7.1%`, the smart-turn NEW row). '
          'Gate '
          'output:\n${result.stdout}\n${result.stderr}',
    );
    expect(result.stdout, contains('size budget OK'));
  });

  test('committed x64 floor is the byte-exact --reseed output for that '
      'shape (gh-2896)', () {
    final artifact = buildArtifactFixture(
      x64ArtifactTotalBytes,
      x64ArtifactManifest,
    );
    final reseedDir = Directory.systemTemp.createTempSync('gh2896_reseed_x64');
    addTearDown(() => reseedDir.deleteSync(recursive: true));
    final reseeded = '${reseedDir.path}/reseed.tsv';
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
          '`--reseed` output shape (62 rows ≥ 64 KiB + TOTAL, '
          'path-sorted)',
    );
  });
}
