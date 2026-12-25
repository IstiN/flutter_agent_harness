// gh-2830 — REG guards over the publication gate's own invariants:
//
// REG-13 (AC5): no publishing workflow may key its concurrency group on
//   `github.run_id` (every dispatch its own group — R4: two
//   TestFlight/Play submissions of the same leg+sha ran in parallel), or
//   on a FLOATING `github.ref` alone (the train's refs/tags/v* and the
//   daily's refs/heads/main could never see each other — R2: three
//   build-macos runs on one sha inside 2h49m). Allowed keys: github.sha,
//   channel inputs.*, constants (single-flight), or tag-ref keys in
//   workflows whose trigger pins tags (immutable refs). A publishing
//   workflow with NO concurrency block at all is a failure too
//   (release-appstore's R4 shape).
//
// REG-15 (gh-1903/#1735 stays law): no publication path regains a
//   cancel of a started child. `gh run cancel` may appear ONLY in
//   scripts/dispatch_and_watch.sh's two sanctioned sites — the
//   never-started orphan-cancel (the leg's own child, before its first
//   job) and the detached backstop that mirrors it. Any other cancel
//   site in a publishing workflow or its scripts fails this guard even
//   when every IT/E2E leg is green.
import 'dart:io';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

String read(String path) => File(path).readAsStringSync();

/// The core publishing workflows this card gates (the card's capability
/// table). pages/publish-fa-* are second-tier; ci.yml's workflow-level
/// group is excluded (PR-run cancellation is intended, issue #177; its
/// publish job is checked separately below).
const publishingWorkflows = [
  '.github/workflows/build-mobile.yml',
  '.github/workflows/build-macos.yml',
  '.github/workflows/build-windows.yml',
  '.github/workflows/release-appstore.yml',
  '.github/workflows/office-addin.yml',
  '.github/workflows/store-metadata.yml',
  '.github/workflows/daily-publish.yml',
];

YamlMap workflowYaml(String path) => loadYaml(read(path)) as YamlMap;

bool triggersOnlyOnTags(YamlMap y) {
  final on = y['on'];
  if (on is! YamlMap) return false;
  final push = on['push'];
  if (push is! YamlMap) return false;
  final tags = push['tags'];
  return tags is YamlList && tags.isNotEmpty;
}

void main() {
  group('REG-13 — concurrency keys of publishing workflows (AC5)', () {
    for (final wf in publishingWorkflows) {
      test(
        '$wf: single-flight key (no run_id, no floating ref, block exists)',
        () {
          final y = workflowYaml(wf);
          final concurrency = y['concurrency'];
          expect(
            concurrency,
            isA<YamlMap>(),
            reason:
                '$wf must carry a concurrency block (a missing block '
                'lets two publications of the same channel overlap — the '
                'release-appstore R4 shape)',
          );
          final group = (concurrency as YamlMap)['group'].toString();
          expect(
            group.contains('github.run_id'),
            isFalse,
            reason:
                '$wf keys its group on github.run_id — every dispatch '
                'is its own group and can never dedupe (R4/AC5)',
          );
          final cancel = concurrency['cancel-in-progress'].toString();
          expect(
            cancel,
            'false',
            reason:
                '$wf must never cancel an in-flight publication '
                '(gh-1903; a queued duplicate is the claim probe\'s no-op)',
          );
          if (group.contains('github.ref') && !group.contains('github.sha')) {
            expect(
              triggersOnlyOnTags(y),
              isTrue,
              reason:
                  '$wf keys its group on a floating github.ref without '
                  'github.sha — the train (refs/tags/v*) and the daily '
                  '(refs/heads/main) land in different groups that cannot '
                  'see each other (R2/AC5). Only workflows whose trigger '
                  'pins tags (immutable refs) may key on github.ref',
            );
          }
        },
      );
    }

    test(
      'ci.yml publish job: tag-ref key is fine because the job is tag-only',
      () {
        final y = workflowYaml('.github/workflows/ci.yml');
        final jobs = y['jobs'] as YamlMap;
        final publish = jobs['publish'] as YamlMap;
        final group = ((publish['concurrency'] as YamlMap)['group']).toString();
        expect(group, contains('github.ref'));
        expect(
          publish['if'].toString(),
          contains("startsWith(github.ref, 'refs/tags/v')"),
          reason:
              'the ref-keyed group is immutable-tag-only — the if must '
              'pin the job to tag refs for the key to stay non-floating',
        );
        expect(
          (publish['concurrency'] as YamlMap)['cancel-in-progress'].toString(),
          'false',
        );
      },
    );

    test(
      'release-appstore: the group keys the channel inputs (version + platforms, E7)',
      () {
        final y = workflowYaml('.github/workflows/release-appstore.yml');
        final group = ((y['concurrency'] as YamlMap)['group']).toString();
        expect(group, contains('inputs.version'));
        expect(group, contains('inputs.platforms'));
      },
    );

    test(
      'build-mobile: the leg discriminator survives (Play vs TestFlight never share a group, E7)',
      () {
        final y = workflowYaml('.github/workflows/build-mobile.yml');
        final group = ((y['concurrency'] as YamlMap)['group']).toString();
        expect(group, contains('inputs.android_content'));
        expect(group, contains('inputs.ios_content'));
      },
    );
  });

  group('REG-15 — gh-1903: no cancel path outside dispatch_and_watch.sh', () {
    test('gh run cancel exists ONLY in dispatch_and_watch.sh (the two '
        'never-started orphan sites)', () {
      final offenders = <String>[];
      for (final dir in ['.github/workflows', 'scripts']) {
        for (final f in Directory(dir).listSync(recursive: true)) {
          if (f is! File) continue;
          if (!f.path.endsWith('.yml') && !f.path.endsWith('.sh')) continue;
          final text = f.readAsStringSync();
          if (RegExp(r'gh\s+run\s+cancel').hasMatch(text) &&
              !f.path.endsWith('dispatch_and_watch.sh')) {
            offenders.add(f.path);
          }
        }
      }
      expect(
        offenders,
        isEmpty,
        reason:
            'a publication path regained a cancel (gh-1903/#1735): '
            '${offenders.join(', ')} — the ONLY sanctioned cancel sites '
            'are dispatch_and_watch.sh\'s never-started orphan-cancel '
            'and its detached backstop',
      );
    });

    test(
      'dispatch_and_watch.sh still bounds its cancel to NEVER-STARTED children',
      () {
        final s = read('scripts/dispatch_and_watch.sh');
        expect(
          s,
          contains('child_started'),
          reason:
              'the orphan-cancel is gated on the child never having '
              'started (gh-1903)',
        );
        expect(
          s,
          contains('NEVER-STARTED'),
          reason:
              'the invariant is asserted in the diagnostic, not just '
              'a comment',
        );
        // An adopted run (gh-2830 AC7) is never cancelled: the handler
        // must refuse for adopted children.
        expect(
          s,
          contains('adopted'),
          reason: 'the AC7 adopted-run refusal lives in orphan_cleanup',
        );
      },
    );

    test(
      'cancel-in-progress is false on every publishing workflow (queued duplicates never cancel)',
      () {
        for (final wf in publishingWorkflows) {
          final y = workflowYaml(wf);
          final c = y['concurrency'] as YamlMap;
          expect(c['cancel-in-progress'].toString(), 'false', reason: wf);
        }
      },
    );
  });
}
