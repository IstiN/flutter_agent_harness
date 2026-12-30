// gh-2794 REG-2 — static workflow-wiring regression: every RELEASE
// producer of fa-extension.zip must pass the workflow's tag into the
// build script's single release input (--release-version), so release
// artifacts carry the release's numeric version instead of the source
// manifest's permanent placeholder. Workflow drift (a release leg built
// without the tag wiring, or a constant release version smuggled into
// CI) fails HERE, at review time — never at the next release.
//
// Producer map (gh-2830 REG-14): ci.yml's tag-train `build-extension`
// leg is fa-extension.zip's ONLY release producer today; the daily
// build-macos leg was deliberately retired. This test therefore pins
// the RULE, not the outdated two-workflow list: ANY job that
// release-attaches the zip must wire the tag — so a future second
// producer cannot bypass stamping silently.
//
// Deliberately YAML-level asserts (same static pattern as
// gh1847_release_extension_train_test.dart /
// ci_1684_extension_size_gate_test.dart): the builds themselves run on
// CI runners, not locally.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

const workflowsDir = '.github/workflows';

/// Token sources a release version may be wired from: the tag train's
/// ref name (ci.yml) or an explicit version job output
/// (needs.version.outputs.tag). Anything else is a hand-maintained
/// constant — exactly the failure class gh-2794 kills.
const tagSources = ['GITHUB_REF_NAME', 'needs.version.outputs.tag'];

const releaseAttachMarkers = [
  'release_asset_gate.sh',
  'release_lazy_draft.sh',
  'gh release upload',
];

void main() {
  final files = Directory(workflowsDir)
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.yml'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  test('workflows are discoverable (sanity)', () {
    expect(files, isNotEmpty);
    expect(
      files.any((f) => f.path.endsWith('ci.yml')),
      isTrue,
      reason: 'the tag train (ci.yml) must exist',
    );
  });

  group('REG-2: release producers wire the tag into the build input', () {
    test('ci.yml build-extension passes the tag via --release-version '
        '(AC5)', () {
      final jobs = loadYaml(
        File('$workflowsDir/ci.yml').readAsStringSync(),
      )['jobs'] as YamlMap;
      final job = jobs['build-extension'] as YamlMap?;
      expect(
        job,
        isNotNull,
        reason: 'the tag-train leg is fa-extension.zip\'s one producer '
            '(gh-2830 REG-14) — removing it strands the release',
      );
      final build = _buildInvocations(job!);
      expect(build, isNotEmpty, reason: 'the leg must build the artifact');
      for (final invocation in build) {
        expect(
          invocation,
          contains('--release-version'),
          reason: 'the release build must receive the release input '
              '(gh-2794 AC4/AC5): $invocation',
        );
        expect(
          _referencesTagSource(invocation),
          isTrue,
          reason: '--release-version must be wired from the workflow tag '
              '(GITHUB_REF_NAME), never a constant: $invocation',
        );
      }
    });

    test('EVERY release-attaching producer wires the tag (drift rule)',
        () {
      var producers = 0;
      for (final file in files) {
        final doc = loadYaml(file.readAsStringSync());
        if (doc is! YamlMap || doc['jobs'] is! YamlMap) continue;
        (doc['jobs'] as YamlMap).forEach((id, raw) {
          final job = raw as YamlMap;
          final serialized = job.toString();
          final builds = _buildInvocations(job);
          if (builds.isEmpty) return;
          final releaseAttaches = releaseAttachMarkers.any(
            serialized.contains,
          );
          if (!releaseAttaches) return;
          producers++;
          for (final invocation in builds) {
            expect(
              invocation,
              contains('--release-version'),
              reason:
                  '${file.path} job "$id" attaches fa-extension.zip to a '
                  'release but builds without the release input — the '
                  'artifact would ship the placeholder 0.3.0',
            );
            expect(
              _referencesTagSource(invocation),
              isTrue,
              reason: '${file.path} job "$id" must wire --release-version '
                  'from its tag (${tagSources.join(' / ')})',
            );
          }
        });
      }
      expect(
        producers,
        greaterThanOrEqualTo(1),
        reason: 'the scan must see at least the known ci.yml producer — '
            'a parsing regression must fail loud, not pass vacuously',
      );
    });

    test('no constant release versions anywhere (E4 honesty)', () {
      for (final file in files) {
        final doc = loadYaml(file.readAsStringSync());
        if (doc is! YamlMap || doc['jobs'] is! YamlMap) continue;
        (doc['jobs'] as YamlMap).forEach((id, raw) {
          for (final invocation in _buildInvocations(raw as YamlMap)) {
            if (!invocation.contains('--release-version')) continue;
            expect(
              _referencesTagSource(invocation),
              isTrue,
              reason:
                  '${file.path} job "$id" passes a hand-written release '
                  'version — versions come from the tag, never a '
                  'constant: $invocation',
            );
          }
        });
      }
    });
  });

  group('REG-2: PR/CI legs stay on the development path (E1)', () {
    test('browser-ext.yml + extension-size-gate build WITHOUT a release '
        'input (no tag required)', () {
      final legJobIds = {
        '$workflowsDir/browser-ext.yml': {'headless-suite', 'playwright-e2e-app'},
        '$workflowsDir/ci.yml': {'extension-size-gate'},
      };
      legJobIds.forEach((path, ids) {
        final jobs = loadYaml(File(path).readAsStringSync())['jobs'] as YamlMap;
        for (final id in ids) {
          final job = jobs[id] as YamlMap?;
          if (job == null) {
            fail('$path lost its "$id" leg — the dev-path coverage the '
                'ticket requires disappeared');
          }
          for (final invocation in _buildInvocations(job)) {
            expect(
              invocation,
              isNot(contains('--release-version')),
              reason: '$path job "$id" must exercise the development '
                  'version path (git describe / declared fallback) — '
                  'PR CI has no release tag',
            );
          }
        }
      });
    });
  });
}

/// Every step of [job] whose run-block invokes the packaging build
/// script (serialized step text).
List<String> _buildInvocations(YamlMap job) {
  final steps = job['steps'];
  if (steps is! YamlList) return const [];
  return steps
      .map((s) => s.toString())
      .where((s) => s.contains('scripts/build_browser_ext.sh'))
      .toList();
}

bool _referencesTagSource(String invocation) =>
    tagSources.any(invocation.contains);
