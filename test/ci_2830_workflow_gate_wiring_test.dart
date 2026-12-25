// gh-2830 — T9: IT-workflow-gate-wiring-5 (AC2/AC8) + REG-14
// (one producer per required release artifact).
//
// IT-5: every publishing job in the three build children can reach a
// build/submit/attach step ONLY through its publish-gate job's
// `publish == 'proceed'` output; every child carries the `sha` input
// (freshness); the daily legs pass the judged sha and dispatch with
// --adopt-if-matching. The negative arm: a workflow whose publishing job
// is NOT gated reds the shared assertion helper — a gate-less workflow
// added later fails this test.
//
// REG-14: each name in scripts/release_required_assets.txt is attached
// by EXACTLY ONE producer job across .github/workflows — a second
// producer cannot be added silently. (The daily build-windows installer
// attach was REMOVED for this: ci.yml windows-app is the installer's one
// producer since gh-2637.)
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

YamlMap jobsOf(String path) => (loadYaml(read(path))['jobs'] as YamlMap);

/// IT-5 negative arm helper: every job in [gatedJobs] must need the
/// publish-gate job and key its `if` on publish == 'proceed'. Returns
/// the list of violations (empty = wired).
List<String> gateViolations(
  YamlMap jobs,
  List<String> gatedJobs, {
  String gateJob = 'publish-gate',
}) {
  final violations = <String>[];
  for (final name in gatedJobs) {
    final job = jobs[name];
    if (job is! YamlMap) {
      violations.add('$name: job missing');
      continue;
    }
    final needs = job['needs'];
    final needsText = needs is YamlList
        ? needs.map((n) => n.toString()).join(' ')
        : needs?.toString() ?? '';
    if (!needsText.contains(gateJob)) {
      violations.add('$name: needs does not include $gateJob ($needsText)');
    }
    final jobIf = job['if']?.toString() ?? '';
    if (!jobIf.contains("$gateJob.outputs.publish == 'proceed'")) {
      violations.add('$name: if is not gated on $gateJob.outputs.publish');
    }
  }
  return violations;
}

void main() {
  group('IT-5 — build children carry the publish-gate (AC2)', () {
    test('build-mobile: every build/submit/attach job is gated', () {
      final jobs = jobsOf('.github/workflows/build-mobile.yml');
      expect(
        jobs['publish-gate'],
        isA<YamlMap>(),
        reason: 'the publish-gate job exists',
      );
      final violations = gateViolations(jobs, [
        'build-android',
        'submit-android',
        'build-android-apks',
        'build-ios',
        'submit-ios',
        'release-mobile',
      ]);
      expect(violations, isEmpty, reason: violations.join('\n'));
    });

    test('build-macos: every build/attach job is gated', () {
      final jobs = jobsOf('.github/workflows/build-macos.yml');
      expect(jobs['publish-gate'], isA<YamlMap>());
      final violations = gateViolations(jobs, [
        'build-macos',
        'build-macos-cli',
        'release-macos',
      ]);
      expect(violations, isEmpty, reason: violations.join('\n'));
    });

    test('build-windows: build + attach jobs are gated', () {
      final jobs = jobsOf('.github/workflows/build-windows.yml');
      expect(jobs['publish-gate'], isA<YamlMap>());
      final violations = gateViolations(jobs, ['build-windows', 'release']);
      expect(violations, isEmpty, reason: violations.join('\n'));
    });

    test('NEGATIVE arm: a publishing job without the gate reds the helper', () {
      final jobs =
          loadYaml("""
jobs:
  version:
    runs-on: ubuntu-latest
  build-thing:
    needs: version
    runs-on: ubuntu-latest
    steps: [{}]
  attach-thing:
    needs: [version, build-thing]
    runs-on: ubuntu-latest
    if: inputs.create_release == 'true'
    steps: [{}]
""")
              as YamlMap;
      final violations = gateViolations(jobs, ['build-thing', 'attach-thing']);
      expect(violations, hasLength(2), reason: 'both jobs are ungated');
    });

    test(
      'the gate jobs call publish_gate.sh with the verdict+claim contract',
      () {
        for (final wf in [
          '.github/workflows/build-mobile.yml',
          '.github/workflows/build-macos.yml',
          '.github/workflows/build-windows.yml',
        ]) {
          final text = read(wf);
          expect(text.contains('scripts/publish_gate.sh'), isTrue, reason: wf);
          expect(
            text.contains('PUBLISH_GATE_ALARM'),
            isTrue,
            reason: '$wf arms the AC10 alarm',
          );
        }
        expect(
          read(
            '.github/workflows/build-macos.yml',
          ).contains('--channel macos-set'),
          isTrue,
        );
        expect(
          read(
            '.github/workflows/build-windows.yml',
          ).contains('--channel windows-installer'),
          isTrue,
        );
        final mobile = read('.github/workflows/build-mobile.yml');
        expect(mobile.contains(r'--channel "$channel"'), isTrue);
        expect(
          mobile.contains(r'--self-run-id "$GITHUB_RUN_ID"'),
          isTrue,
          reason: 'the run-history probe excludes THIS run',
        );
      },
    );

    test(
      'AC8: every build child carries the sha input; freshness jobs in pages/office-addin',
      () {
        for (final wf in [
          '.github/workflows/build-mobile.yml',
          '.github/workflows/build-macos.yml',
          '.github/workflows/build-windows.yml',
          '.github/workflows/pages.yml',
          '.github/workflows/office-addin.yml',
        ]) {
          final y = loadYaml(read(wf)) as YamlMap;
          final on = y['on'];
          final dispatchInputs = on is YamlMap ? on['workflow_dispatch'] : null;
          final inputs = dispatchInputs is YamlMap
              ? dispatchInputs['inputs']
              : null;
          expect(
            inputs is YamlMap && inputs['sha'] != null,
            isTrue,
            reason: '$wf carries the sha freshness input',
          );
        }
        for (final wf in [
          '.github/workflows/pages.yml',
          '.github/workflows/office-addin.yml',
        ]) {
          expect(
            read(wf).contains('head moved'),
            isTrue,
            reason: '$wf asserts freshness with the AC8 notice',
          );
        }
      },
    );

    test(
      'AC8: every daily leg passes -f sha= and dispatches with --adopt-if-matching',
      () {
        final text = read('.github/workflows/daily-publish.yml');
        final dispatches = RegExp(
          r'dispatch_and_watch\.sh ([a-z-]+\.yml)',
        ).allMatches(text);
        expect(
          dispatches,
          hasLength(6),
          reason: 'testflight, play, cli, windows, website, addin',
        );
        for (final wfName in [
          'build-mobile.yml',
          'build-macos.yml',
          'build-windows.yml',
          'pages.yml',
          'office-addin.yml',
        ]) {
          // Each dispatch block passes the judged sha. (Dart RegExp has
          // no \Z — slice between dispatch occurrences instead.)
          final start = text.indexOf('dispatch_and_watch.sh $wfName');
          final next = text.indexOf('dispatch_and_watch.sh', start + 1);
          final block = start < 0
              ? ''
              : text.substring(start, next < 0 ? text.length : next);
          expect(block, isNotEmpty, reason: '$wfName leg exists');
          expect(
            block.contains('-f sha='),
            isTrue,
            reason: '$wfName leg passes -f sha=',
          );
          expect(
            block.contains('--adopt-if-matching'),
            isTrue,
            reason: '$wfName leg adopts in-flight producers',
          );
        }
        expect(
          text.contains(r'verdict: ${{ steps.plan.outputs.verdict }}'),
          isTrue,
          reason: 'the plan exports the verdict',
        );
        expect(
          text.contains(r'head_sha: ${{ steps.plan.outputs.head_sha }}'),
          isTrue,
          reason: 'the plan exports head_sha',
        );
      },
    );
  });

  group('REG-14 — one producer per required release artifact', () {
    test('each required asset is attached by exactly ONE job', () {
      final assets = read('scripts/release_required_assets.txt')
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty && !l.startsWith('#'))
          .toList();
      expect(assets, hasLength(8), reason: 'the required set is pinned');
      // The name universe: every fa-* artifact name any workflow mentions
      // (required set + near-names like fa-app-windows-x64.zip).
      final nameUniverse = <String>{...assets};
      for (final f in Directory('.github/workflows').listSync()) {
        if (f is! File || !f.path.endsWith('.yml')) continue;
        RegExp('fa-[a-z0-9.-]+\\.(?:zip|tar\\.gz|exe)')
            .allMatches(f.readAsStringSync())
            .forEach((m) => nameUniverse.add(m.group(0)!));
      }
      final producers = <String, List<String>>{};
      for (final f in Directory('.github/workflows').listSync()) {
        if (f is! File || !f.path.endsWith('.yml')) continue;
        final rel = f.path;
        final text = read(rel);
        if (!text.contains('jobs:')) continue;
        final rawLines = read(rel).split('\n');
        final jobs = jobsOf(rel);
        jobs.forEach((jobName, job) {
          if (job is! YamlMap) return;
          final steps = job['steps'];
          if (steps is! YamlList) return;
          // Comment lines name assets in prose (gh-1847 notes) — never a
          // producer signal. Strip them before matching.
          String stripComments(String t) => t
              .split('\n')
              .where((l) => !l.trimLeft().startsWith('#'))
              .join('\n');
          final body = stripComments(steps.map((s) => s.toString()).join('\n'));
          // The job's RAW yaml slice (steps + matrix values): matrix-
          // templated asset names live in the matrix, not the steps.
          final start = rawLines.indexOf('  $jobName:');
          var end = rawLines.length;
          for (var i = start + 1; i < rawLines.length; i++) {
            final l = rawLines[i];
            if (l.length > 2 &&
                l.startsWith('  ') &&
                !l.startsWith('   ') &&
                l.endsWith(':')) {
              end = i;
              break;
            }
          }
          final jobRaw = stripComments(
            rawLines.sublist(start < 0 ? 0 : start, end).join('\n'),
          );
          for (final asset in assets) {
            final isProducer =
                body.contains('release_asset_gate.sh') ||
                body.contains('release_attach_or_create.sh') ||
                body.contains('gh release upload');
            // Fully-templated matrix names (ci.yml binaries builds
            // fa-${{ matrix.os }}-${{ matrix.arch }}.tar.gz) carry the
            // family only in the MATRIX values — match the whole
            // workflow text for the family/suffix pair.
            // Matrix-templated names (fa-${{ matrix.os }}-${{ matrix.arch
            // }}.tar.gz) never appear literally: every TOKEN of the asset
            // must appear in the job's raw yaml, AND the extension must
            // ride an `fa-…` mention (release-notes prose like "Download
            // tar.gz" is not a producer signal).
            // The FULL extension (.tar.gz, not .gz — lastIndexOf would
            // stop at the tar/gz dot and miss `}.tar.gz` adjacency).
            final ext = asset.substring(asset.indexOf('.'));
            final tokens = asset
                .replaceAll('.', '-')
                .split('-')
                .where((t) => t.isNotEmpty)
                .toList();
            // `fa-…<ext>` on one line, or `<quote|}><ext>` — the
            // matrix-templated tail (`asset="${archive_name}.tar.gz"`,
            // fa-${{ matrix.os }}-${{ matrix.arch }}): release-notes prose
            // ("Download tar.gz") is not a producer signal.
            final faExt = RegExp(
              '[\'}]${RegExp.escape(ext)}|fa-[^"\\n]*${RegExp.escape(ext)}',
            );
            // The token fallback must not match through a LONGER
            // near-name sharing the tokens (fa-app-windows-x64.zip shares
            // every token of fa-windows-x64.zip): a job that mentions such
            // a competitor attaches the competitor, not this asset.
            final competitorBlocks = nameUniverse.any(
              (n) =>
                  n != asset &&
                  jobRaw.contains(n) &&
                  n
                      .replaceAll('.', '-')
                      .split('-')
                      .where((t) => t.isNotEmpty)
                      .every(tokens.contains),
            );
            // The fallback exists ONLY for matrix-templated producers
            // (ci.yml binaries): a non-matrix job attaches by literal
            // names, so a literal-named competitor in its raw yaml is the
            // asset it attaches — never this one.
            final mentionsAsset =
                body.contains(asset) ||
                (jobRaw.contains('matrix.') &&
                    tokens.every(jobRaw.contains) &&
                    !competitorBlocks &&
                    faExt.hasMatch(jobRaw));
            if (isProducer && mentionsAsset) {
              producers.putIfAbsent(asset, () => []).add('$rel/$jobName');
            }
          }
        });
      }
      for (final asset in assets) {
        final jobs = producers[asset] ?? const [];
        expect(
          jobs,
          hasLength(1),
          reason:
              '$asset must have EXACTLY ONE producer job; found: '
              '${jobs.join(', ')} (REG-14: a second producer cannot be '
              'added silently)',
        );
      }
    });

    test(
      'the daily build-windows leg no longer attaches the installer (train-only producer)',
      () {
        final windows = read('.github/workflows/build-windows.yml');
        final releaseJob = windows.indexOf('  release:');
        final attachSection = windows.substring(releaseJob);
        // The violation signal is an ATTACH of the exe (a run line naming
        // the asset next to an attach script) — comments naming the
        // policy are fine.
        expect(
          RegExp(
            r'release_attach_or_create\.sh[^\n]*fa-setup-windows-x64\.exe',
          ).hasMatch(attachSection),
          isFalse,
          reason:
              'the installer attach moved out of the daily pre-stager '
              '(REG-14: ci.yml windows-app is the ONE producer)',
        );
        expect(
          RegExp(
            r'release_asset_gate\.sh[^\n]*fa-setup-windows-x64\.exe',
          ).hasMatch(attachSection),
          isFalse,
        );
      },
    );
  });
}
