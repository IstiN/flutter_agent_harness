// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// gh-2918 — PR-time size-budget projection guard.
//
// v1.0.937 (run 53051985509, ci-red #2910): PR #2898 added
// `flutter_app/assets/models/smart_turn_v3.onnx` (8,679,182 B). Pre-merge
// CI had no macOS/iOS size-floor projection, so the PR merged green and
// the next tag train red at `Size manifest + budget gate (mac zip)` on
// both arches:
//
//   arm64: TOTAL-1P +7.5%  116293892 -> 125055694
//   x64:   TOTAL-1P +7.1%  123267041 -> 132014685
//
// (plus, per the gate semantics, the NEW line 8,679,182 B > 5% of the
// first-party TOTAL). PR #2911 reseeded the floors afterwards — the
// remediation, not the prevention. The v1.0.932 floors in THIS tree are
// still the pre-reseed shape (no smart_turn rows), i.e. the break is
// live until the floors are consciously reseeded.
//
// This test pins the fix:
//
//   AC1  `scripts/size_project_pr.py` projects each committed floor
//        (fa-macos-arm64 / fa-macos-x64 / fa-ios) from the PR's file
//        deltas and runs the REAL `scripts/size_manifest.py check` gate
//        on the projected manifest — the v1.0.937 asset addition must
//        FAIL the projection with the TOTAL-1P + NEW-line breaches until
//        the floors are reseeded (RED guard), and PASS after the
//        committed reseed;
//   AC2  mapping units: declared flutter_app assets (pubspec `assets:`
//        files AND directory entries) map to the per-family
//        flutter_assets subtree; undeclared/never-shipped files are not
//        projected; non-projectable code deltas produce an explicit
//        coverage note and pass;
//   AC3  gate semantics ride the real gate: +4% passes, +6% fails,
//        NEW-line share boundary, sub-64 KiB noise ignored, removals
//        improve;
//   AC4  the committed floors are the byte-exact reseed output for the
//        projected shape (no hand-massaged rows — the gh-2896/gh-2817
//        floor-pin pattern);
//   AC5  workflow shape: the `app-size-projection` leg exists in ci.yml,
//        path-triggered on the ticket's path set for pull_request + SM
//        validation dispatches (fail-safe), wired into quality-gate as a
//        platform-class blocking check; the tag-train build-macos.yml
//        `size_manifest.py check` gate stays intact; the ci.yml
//        `build-macos` (debug) compile-proof leg stays path-triggered
//        and blocking (required behavior 2 — pinned, not duplicated).
//
// Pre-recorded RED prediction (TDD): before the production change the
// test fails at the projection site with ProcessException naming the
// missing `scripts/size_project_pr.py` (the production symbol does not
// exist), and the AC5 workflow-shape asserts fail on the missing
// `app-size-projection` job. Any other first failure is not RED.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// The baselines the projection gates (gh-2918 scope: the three floors
/// whose inputs are derivable without a full build — declared assets
/// bundle byte-identically into every flutter_assets subtree).
const arm64Baseline = 'scripts/size_budget/fa-macos-arm64.tsv';
const x64Baseline = 'scripts/size_budget/fa-macos-x64.tsv';
const iosBaseline = 'scripts/size_budget/fa-ios.tsv';

/// The projection gate tool (the production symbol of this fix).
const projectionScript = 'scripts/size_project_pr.py';

/// v1.0.937 (gh-2897/#2898): the smart-turn ONNX scorer asset.
const smartTurnRepoPath = 'flutter_app/assets/models/smart_turn_v3.onnx';
const smartTurnBytes = 8679182;

/// Where a declared flutter_app asset lands in each artifact family's
/// manifest (byte-identical flutter_assets bundle copies).
const macosFlutterAssetsPrefix =
    'Fa.app/Contents/Frameworks/App.framework/Versions/A/Resources/'
    'flutter_assets';
const iosFlutterAssetsPrefix =
    'Payload/Runner.app/Frameworks/App.framework/flutter_assets';

/// Pre-reseed (v1.0.932) first-party TOTALs — the values the v1.0.937
/// tag train compared against (run 53051985509 gate output).
const preReseedTotals = <String, int>{
  arm64Baseline: 116293892,
  x64Baseline: 123267041,
  iosBaseline: 149863062,
};

String read(String path) => File(path).readAsStringSync();
YamlMap jobsOf(String workflowPath) =>
    loadYaml(read(workflowPath))['jobs'] as YamlMap;

/// One delta row of the `--delta-file` format: `<status>\t<size>\t<path>`
/// (head-side size for A/M, base-side size for D).
final class Delta {
  final String status;
  final int size;
  final String path;
  const Delta(this.status, this.size, this.path);
}

/// Runs the projection tool with [args] from the repo root.
ProcessResult runProjection(List<String> args) => Process.runSync(
  'python3',
  [projectionScript, ...args],
  stdoutEncoding: utf8,
  stderrEncoding: utf8,
);

/// Writes a `--delta-file` for [rows] and returns its path.
String writeDeltaFile(List<Delta> rows) {
  final dir = Directory.systemTemp.createTempSync('gh2918_delta');
  addTearDown(() => dir.deleteSync(recursive: true));
  final file = File('${dir.path}/delta.tsv');
  file.writeAsStringSync(
    '${rows.map((r) => '${r.status}\t${r.size}\t${r.path}').join('\n')}\n',
  );
  return file.path;
}

/// A baseline manifest row parsed from a committed floor TSV.
final class FloorRow {
  final int bytes;
  final String name;
  const FloorRow(this.bytes, this.name);
}

List<FloorRow> readFloor(String path) =>
    readAsFloor(File(path).readAsLinesSync());

List<FloorRow> readAsFloor(List<String> lines) => [
  for (final line in lines)
    if (line.trim().isNotEmpty)
      (() {
        final split = line.split('\t');
        return FloorRow(int.parse(split[0]), split[1]);
      })(),
];

/// Reconstructs the PRE-reseed floor shape from the committed floor by
/// stripping the smart_turn rows the gh-2918 reseed added (exactly the
/// inverse of the reseed — pinned byte-exact by the AC4 round-trip).
/// Before the reseed lands this is the identity (the committed floor IS
/// the pre-reseed shape — the live v1.0.937 break).
({List<FloorRow> rows, int stripped}) stripSmartTurnRows(String path) {
  final rows = readFloor(path);
  final kept = <FloorRow>[];
  var stripped = 0;
  for (final row in rows) {
    if (row.name != 'TOTAL' &&
        row.name.endsWith('assets/models/smart_turn_v3.onnx')) {
      stripped += row.bytes;
    } else {
      kept.add(row);
    }
  }
  return (
    rows: [
      for (final r in kept)
        r.name == 'TOTAL' ? FloorRow(r.bytes - stripped, r.name) : r,
    ],
    stripped: stripped,
  );
}

/// Materializes [rows] as a floor TSV file (sorted, TOTAL included).
/// The temp file carries [namedAfter]'s basename — `family_of` resolves
/// the projection family from the file name, like the committed floors.
String writeFloor(List<FloorRow> rows, {String? namedAfter}) {
  final dir = Directory.systemTemp.createTempSync('gh2918_floor');
  addTearDown(() => dir.deleteSync(recursive: true));
  final sorted = [...rows]..sort((a, b) => a.name.compareTo(b.name));
  final name = namedAfter == null ? 'floor.tsv' : namedAfter.split('/').last;
  final file = File('${dir.path}/$name');
  file.writeAsStringSync(
    '${sorted.map((r) => '${r.bytes}\t${r.name}').join('\n')}\n',
  );
  return file.path;
}

void main() {
  final ciBody = read('.github/workflows/ci.yml');
  final ciJobs = jobsOf('.github/workflows/ci.yml');
  final macosBody = read('.github/workflows/build-macos.yml');
  final macosJobs = jobsOf('.github/workflows/build-macos.yml');

  group('AC2 — PR deltas map to shipped artifact paths', () {
    test('the projection tool exists', () {
      expect(
        File(projectionScript).existsSync(),
        isTrue,
        reason: '$projectionScript is the production symbol of gh-2918',
      );
    });

    test('a declared flutter_app asset maps into both flutter_assets '
        'subtrees', () {
      for (final spec in [
        (baseline: arm64Baseline, prefix: macosFlutterAssetsPrefix),
        (baseline: x64Baseline, prefix: macosFlutterAssetsPrefix),
        (baseline: iosBaseline, prefix: iosFlutterAssetsPrefix),
      ]) {
        final out = Directory.systemTemp.createTempSync('gh2918_proj');
        addTearDown(() => out.deleteSync(recursive: true));
        final delta = writeDeltaFile([
          Delta('A', smartTurnBytes, smartTurnRepoPath),
        ]);
        final result = runProjection([
          'project',
          '--baseline',
          spec.baseline,
          '--delta-file',
          delta,
          '--out',
          out.path,
        ]);
        expect(
          result.exitCode,
          0,
          reason:
              'project failed for ${spec.baseline}:\n'
              '${result.stdout}\n${result.stderr}',
        );
        final shipped = File(
          '${out.path}/${spec.prefix}/assets/models/smart_turn_v3.onnx',
        );
        expect(
          shipped.existsSync(),
          isTrue,
          reason:
              'the declared asset must project to the ${spec.baseline} '
              'manifest path (byte-identical flutter_assets copy)',
        );
        expect(shipped.lengthSync(), smartTurnBytes);
      }
    });

    test('a pubspec directory asset entry expands (assets/fonts/)', () {
      final out = Directory.systemTemp.createTempSync('gh2918_font');
      addTearDown(() => out.deleteSync(recursive: true));
      // assets/fonts/ is a directory entry in flutter_app/pubspec.yaml —
      // any file under it ships (the manifest's Geist/Inter/... rows).
      const font = 'flutter_app/assets/fonts/Probe-ExtraBold.ttf';
      final delta = writeDeltaFile([Delta('A', 90384, font)]);
      final result = runProjection([
        'project',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
        '--out',
        out.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(
        File(
          '${out.path}/$macosFlutterAssetsPrefix'
          '/assets/fonts/Probe-ExtraBold.ttf',
        ).existsSync(),
        isTrue,
        reason: 'a file under a declared directory entry must project',
      );
    });

    test('an undeclared file under assets/ is not projected (warned)', () {
      // pubspec `assets:` is the shipped set — a big file nobody declared
      // never enters the bundle, so projecting it would be a false red.
      const undeclared = 'flutter_app/assets/undeclared_payload.bin';
      final delta = writeDeltaFile([Delta('A', 50 * 1024 * 1024, undeclared)]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(
        result.exitCode,
        0,
        reason:
            'an undeclared file cannot move the artifact:\n'
            '${result.stdout}\n${result.stderr}',
      );
      expect(
        result.stdout,
        contains('undeclared_payload.bin'),
        reason:
            'the skip must be loud (a declaration mistake reads as a '
            'warning, not a silent pass)',
      );
    });

    test('non-projectable code deltas pass with an explicit coverage note', () {
      final delta = writeDeltaFile([
        const Delta('M', 123456, 'lib/src/agent/agent_loop.dart'),
        const Delta('M', 654321, 'flutter_app/lib/services/agent_service.dart'),
        const Delta(
          'M',
          111111,
          'flutter_app/macos/Runner/MainFlutterWindow.swift',
        ),
      ]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(
        result.exitCode,
        0,
        reason:
            'pure-code deltas are not byte-projectable — the compile '
            'leg + tag train cover them:\n${result.stdout}\n${result.stderr}',
      );
      expect(
        result.stdout,
        contains('not projectable'),
        reason: 'the coverage boundary must be explicit, never silent',
      );
    });
  });

  group('AC1 — the v1.0.937 asset addition fails the projection until the '
      'floors are reseeded', () {
    for (final spec in [
      // The gate prints f'TOTAL-1P +{pct:6.1f}%' — width-6 padded.
      // The iOS floor was reseeded again by gh-3194 (the gh-2875
      // native-assets refresh: App +5.4%, sqlite3 +7.2%, TOTAL
      // 158542244 -> 160129377), so the stripped pre-reseed TOTAL is
      // now 160129377 - 8679182 = 151450195 and the smart_turn delta
      // prints +5.7% (was +5.8% against the gh-2918 shape). The pin
      // travels with the floor.
      (baseline: arm64Baseline, pct: 'TOTAL-1P +   7.5%'),
      (baseline: x64Baseline, pct: 'TOTAL-1P +   7.0%'),
      (baseline: iosBaseline, pct: 'TOTAL-1P +   5.7%'),
    ]) {
      test('${spec.baseline}: pre-reseed floor + smart_turn delta REDs', () {
        final pre = stripSmartTurnRows(spec.baseline);
        final delta = writeDeltaFile([
          Delta('A', smartTurnBytes, smartTurnRepoPath),
        ]);
        final result = runProjection([
          'check',
          '--baseline',
          writeFloor(pre.rows, namedAfter: spec.baseline),
          '--delta-file',
          delta,
        ]);
        expect(
          result.exitCode,
          1,
          reason:
              'the v1.0.937 repeat: the projection must red the PR that '
              'adds smart_turn_v3.onnx while the floor lacks the row '
              '(pre-reseed TOTAL ${preReseedTotals[spec.baseline]}):\n'
              '${result.stdout}\n${result.stderr}',
        );
        expect(
          result.stdout,
          contains('NEW'),
          reason:
              'the new tracked '
              'line breaches the 5% NEW-line share',
        );
        expect(result.stdout, contains('smart_turn_v3.onnx'));
        expect(
          result.stdout,
          contains(spec.pct),
          reason:
              'the same TOTAL-1P class the v1.0.937 tag train printed '
              '(run 53051985509)',
        );
      });
    }
  });

  group('AC1b — after the committed reseed the same delta passes', () {
    for (final baseline in [arm64Baseline, x64Baseline, iosBaseline]) {
      test('$baseline accepts the smart_turn delta (floors reseeded)', () {
        final delta = writeDeltaFile([
          Delta('A', smartTurnBytes, smartTurnRepoPath),
        ]);
        final result = runProjection([
          'check',
          '--baseline',
          baseline,
          '--delta-file',
          delta,
        ]);
        expect(
          result.exitCode,
          0,
          reason:
              'the committed floor must carry the shipped asset after the '
              'conscious reseed — the identical delta passes:\n'
              '${result.stdout}\n${result.stderr}',
        );
        expect(result.stdout, contains('size budget OK'));
      });
    }
  });

  group('AC4 — committed floors are the byte-exact reseed output', () {
    for (final baseline in [arm64Baseline, x64Baseline, iosBaseline]) {
      test('$baseline round-trips (pre-reseed ∪ smart_turn rows)', () {
        final pre = stripSmartTurnRows(baseline);
        // The reseed must have moved the floor by EXACTLY the smart_turn
        // rows — anything else means hand-massaged floors.
        expect(
          pre.stripped,
          smartTurnBytes,
          reason:
              'the reseed must add exactly the smart_turn row per '
              'family (one row, $smartTurnBytes bytes)',
        );
        expect(
          readFloor(baseline).length,
          pre.rows.length + 1,
          reason: 'one added tracked row (TOTAL already present)',
        );
        final delta = writeDeltaFile([
          Delta('A', smartTurnBytes, smartTurnRepoPath),
        ]);
        final reseedDir = Directory.systemTemp.createTempSync('gh2918_reseed');
        addTearDown(() => reseedDir.deleteSync(recursive: true));
        final reseeded = '${reseedDir.path}/${baseline.split('/').last}';
        File(
          reseeded,
        ).writeAsStringSync(read(writeFloor(pre.rows, namedAfter: baseline)));
        final result = runProjection([
          'reseed',
          '--baseline',
          reseeded,
          '--delta-file',
          delta,
        ]);
        expect(
          result.exitCode,
          0,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expect(
          File(reseeded).readAsBytesSync(),
          File(baseline).readAsBytesSync(),
          reason:
              'the committed $baseline must be the byte-exact reseed '
              'output for the projected v1.0.937 shape — hand-edit drift '
              'desyncs the floor from what the gate would have seeded '
              '(the gh-2896 floor-pin pattern)',
        );
      });
    }

    test('every floor still carries a TOTAL row and its pre-reseed + '
        'smart_turn value', () {
      // The gh-3194 reseed moved the iOS floor past the v1.0.937
      // projection (the gh-2875 native-assets refresh: App +5.4%,
      // sqlite3 +7.2%) — its TOTAL pins the reseeded 160129377 shape,
      // no longer pre-reseed + smart_turn (the pin travels with the
      // floor, the AC1 comment above).
      const reseededTotals = <String, int>{iosBaseline: 160129377};
      for (final entry in preReseedTotals.entries) {
        final rows = readFloor(entry.key);
        final total = rows.firstWhere((r) => r.name == 'TOTAL');
        final expected =
            reseededTotals[entry.key] ?? entry.value + smartTurnBytes;
        expect(
          total.bytes,
          expected,
          reason:
              '${entry.key} TOTAL = ${reseededTotals.containsKey(entry.key) ? 'the committed shape (gh-3194 reseed)' : 'pre-reseed ${entry.value} + the shipped asset'}',
        );
      }
    });
  });

  group('AC3 — gate semantics ride the real size_manifest gate', () {
    // silero_vad.onnx is a tracked floor row (2,327,524 B) declared as a
    // plain asset file — a controlled handle for growth/removal deltas.
    const silero = 'flutter_app/assets/models/silero_vad.onnx';
    const sileroBytes = 2327524;

    test('a +4% asset growth passes', () {
      final delta = writeDeltaFile([
        Delta('M', (sileroBytes * 1.04).round(), silero),
      ]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(
        result.exitCode,
        0,
        reason: 'within the +5% budget:\n${result.stdout}\n${result.stderr}',
      );
      expect(result.stdout, contains('size budget OK'));
    });

    test('a +6% asset growth fails', () {
      final delta = writeDeltaFile([
        Delta('M', (sileroBytes * 1.06).round(), silero),
      ]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(result.exitCode, 1, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, contains('GREW'));
    });

    test('a sub-floor addition is noise (untracked), not a NEW breach', () {
      final delta = writeDeltaFile([
        const Delta('A', 63 * 1024, 'flutter_app/assets/models/tiny.onnx'),
      ]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      expect(result.stdout, isNot(contains('NEW')));
    });

    test('a removed asset is an improvement', () {
      final delta = writeDeltaFile([const Delta('D', sileroBytes, silero)]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--delta-file',
        delta,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
      // The real gate reports only SHRANK lines under `improvements` —
      // a pure removal passes silently. The observable: the row is gone
      // from the projected manifest table.
      expect(
        result.stdout,
        isNot(contains('silero_vad.onnx')),
        reason: 'the removed row must leave the projected manifest',
      );
    });
  });

  group('AC5 — workflow shape: the PR-time gate is pinned in ci.yml', () {
    const legId = 'app-size-projection';

    test('the leg exists in ci.yml', () {
      expect(ciJobs[legId], isNotNull);
    });

    test('the leg is path-gated on the appsize output for both events', () {
      final cond = (ciJobs[legId] as YamlMap)['if'].toString();
      expect(cond, contains("needs.changes.outputs.appsize == 'true'"));
      expect(cond, contains("github.event_name == 'pull_request'"));
      expect(cond, contains("github.event_name == 'workflow_dispatch'"));
      expect(
        cond,
        contains("needs.release-pending.outputs.pending == 'true'"),
        reason: 'gh-1551: the empty-schedule-tick pre-check gates every leg',
      );
      expect(
        cond,
        contains("needs.release-dedupe.outputs.dedupe != 'true'"),
        reason: 'gh-1625: the release-twin pre-check gates every leg',
      );
    });

    test('the leg projects all three floors with the real gate', () {
      final steps = (((ciJobs[legId] as YamlMap)['steps'] as YamlList).map(
        (s) => s.toString(),
      )).join('\n');
      expect(steps, contains('$projectionScript check'));
      for (final baseline in [arm64Baseline, x64Baseline, iosBaseline]) {
        expect(steps, contains(baseline));
      }
      expect(
        steps,
        isNot(contains('--init-if-missing')),
        reason:
            'the floors are committed — self-seeding would wave any '
            'regression through (gh-1684 AC5 precedent)',
      );
      expect(
        steps,
        contains('--forbid'),
        reason:
            'the iOS release gate denies re-added evicted artifacts '
            '(^Symbols/, coach_anny.glb) — the projection must carry the '
            'same deny-list (one enforcement rule)',
      );
    });

    test('the leg carries an explicit ceiling', () {
      expect((ciJobs[legId] as YamlMap)['timeout-minutes'], isNotNull);
    });

    test('the classifier emits appsize from the paths step', () {
      final outputs = (ciJobs['changes'] as YamlMap)['outputs'] as YamlMap;
      expect(
        outputs['appsize'].toString(),
        contains('steps.paths.outputs.appsize'),
        reason:
            'the output rides the paths step (pull_request + validation '
            'dispatches), NOT the non-PR full-gate filter',
      );
    });

    test('the classifier keys on the ticket path set (single source)', () {
      final run = ciBody.split('\n  changes:')[1].split('\n  # ─')[0];
      const marker = r'|^scripts/size_project_pr\.py$|';
      expect(
        run,
        contains(marker),
        reason:
            'the gate tool itself re-arms '
            'the gate — a projection-script change must re-run it',
      );
      expect(
        ciBody.split(marker).length - 1,
        1,
        reason: 'single source — a second copy would let the arms drift',
      );
      for (final fragment in [
        r'^flutter_app/',
        r'^packages/',
        r'^lib/',
        r'^pubspec',
        r'^assets/',
        r'^scripts/size_budget/',
        r'^\.github/workflows/(ci|build-macos|build-mobile)\.yml$',
      ]) {
        expect(run, contains(fragment), reason: 'ticket path set: $fragment');
      }
    });

    test('the classifier arm sits before the dispatch early-exit', () {
      final run = ciBody.split('\n  changes:')[1].split('\n  # ─')[0];
      final armAt = run.indexOf(r'|^scripts/size_project_pr\.py$|');
      final dispatchExitAt = run.indexOf('!= "pull_request"');
      expect(armAt, greaterThan(-1));
      expect(dispatchExitAt, greaterThan(-1));
      expect(
        armAt < dispatchExitAt,
        isTrue,
        reason:
            'the arm must sit before the dispatch early-exit — the SM '
            'validation dispatch IS the pre-merge gate (dispatch-only CI)',
      );
    });

    test('the classifier failure arm runs the leg (fail-safe)', () {
      final run = ciBody.split('\n  changes:')[1].split('\n  # ─')[0];
      expect(run, contains('echo "appsize=true"'));
    });

    test('quality-gate NEEDS the leg and consumes its result', () {
      final gate = ciJobs['quality-gate'] as YamlMap;
      final needs = gate['needs'];
      final needsList = needs is YamlList
          ? needs.map((n) => n.toString())
          : [needs!];
      expect(
        needsList,
        contains(legId),
        reason:
            'a leg outside the aggregate never blocks the merge — the '
            'quality gate is the single required check',
      );
      expect(
        ciBody,
        contains(r'R_APP_SIZE: ${{ needs.app-size-projection.result }}'),
      );
      expect(
        ciBody,
        contains('"app-size-projection:\$R_APP_SIZE"'),
        reason:
            'the verdict loop must consume the result — an unlisted need '
            'reports in the log and gates nothing',
      );
    });

    test('the leg is platform class (never holds the dart publish)', () {
      final gateRun = ciBody.split('\n  quality-gate:')[1].split('\n  # ─')[0];
      final caseBody = gateRun.split('case "\$name" in')[1].split('esac')[0];
      expect(
        caseBody,
        contains(legId),
        reason:
            'a red size projection reddens the required aggregate but '
            'never dart_ok (the #1368 platform split, extension-size-gate '
            'precedent)',
      );
    });

    test('the CI invocation shape — all three floors in ONE run — gates '
        'each family independently', () {
      // Regression (gh-2918 rework): two floors share the family name
      // 'macos' — a shared projection tree let the arm64 pass leak its
      // unique rows into the x64 projection (+0.1% phantom TOTAL). Each
      // family must project into its own tree and read +0.0% against an
      // identity delta.
      final delta = writeDeltaFile([
        const Delta('M', 1, 'scripts/size_project_pr.py'),
      ]);
      final result = runProjection([
        'check',
        '--baseline',
        arm64Baseline,
        '--baseline',
        x64Baseline,
        '--baseline',
        iosBaseline,
        '--delta-file',
        delta,
      ]);
      expect(
        result.exitCode,
        0,
        reason:
            'a non-asset delta is identity against every floor:\n'
            '${result.stdout}\n${result.stderr}',
      );
      expect(
        '+0.0%'.allMatches(result.stdout).length,
        3,
        reason:
            'every family must read exactly identity — a leaked '
            'sibling-floor row shows up as a phantom TOTAL drift',
      );
    });

    test('the tag-train build-macos.yml size gate stays intact', () {
      // Required behavior 3: keep the existing tag-train gate untouched.
      final gateSteps = macosBody;
      expect(
        gateSteps.contains('size_manifest.py check'),
        isTrue,
        reason: 'the tag train still gates the real mac zip',
      );
      expect(
        gateSteps.contains(
          '--baseline "scripts/size_budget/'
          'fa-macos-\${{ steps.package.outputs.baseline_arch }}.tsv"',
        ),
        isTrue,
        reason: 'both arch floors keep gating their real artifacts',
      );
      expect(
        macosJobs.containsKey('build-macos'),
        isTrue,
        reason: 'build-macos.yml still parses and carries the producer',
      );
    });

    test('the ci.yml build-macos release leg stays '
        'path-triggered and blocking', () {
      // Required behavior 2: a real macOS build gates paths that can
      // affect the macOS app — the existing gh-2817-lineage leg does
      // exactly this; pinned so it cannot regress to tag-only. gh-3224
      // travels the build mode: the leg now compiles the RELEASE shape
      // (`flutter build macos --release`) so its real-artifact size gate
      // (test/ci_3224_pr_real_artifact_size_gate_test.dart) measures the
      // artifact family the fa-macos-<arch>.tsv floors were seeded from.
      final job = ciJobs['build-macos'] as YamlMap?;
      expect(
        job,
        isNotNull,
        reason: 'the compile-proof leg exists (flutter build macos)',
      );
      final cond = job!['if'].toString();
      expect(
        cond,
        contains("needs.changes.outputs.app == 'true'"),
        reason:
            'path-triggered: flutter_app/** diffs (the v1.0.937 '
            'asset vector) reach the macOS compile proof',
      );
      expect(
        cond,
        contains("needs.changes.outputs.shared == 'true'"),
        reason:
            'unknown/scripts/workflow diffs reach it too (fail-safe '
            'classifier default)',
      );
      final steps = ((job['steps'] as YamlList).map(
        (s) => s.toString(),
      )).join('\n');
      expect(
        steps,
        contains('flutter build macos --release'),
        reason: 'a real macOS app compile in the release shape, not a stub',
      );
      final gate = ciJobs['quality-gate'] as YamlMap;
      final needs = gate['needs'];
      final needsList = needs is YamlList
          ? needs.map((n) => n.toString())
          : [needs!];
      expect(
        needsList,
        contains('build-macos'),
        reason: 'the compile proof blocks the merge through quality-gate',
      );
      final gateRun = ciBody.split('\n  quality-gate:')[1].split('\n  # ─')[0];
      final caseBody = gateRun.split('case "\$name" in')[1].split('esac')[0];
      expect(
        caseBody,
        contains('build-macos'),
        reason:
            'platform-class verdict: a red macOS build reds the '
            'aggregate',
      );
    });
  });
}
