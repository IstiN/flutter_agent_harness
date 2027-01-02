// gh-3174: the train-level draft guard's same-run ownership deadlock.
// Split from release_hygiene_test.dart to keep both suites below the
// whole-tree 2800-line loc ratchet (the gh-2318/gh-250 split precedent).
//
// The staged draft's marker names the TAG TRAIN ITSELF (the ci.yml
// draft-creating legs stamp RELEASE_DRAFT_IDENTITY:
// run/${{ github.run_id }}/job/...), and train-draft-guard runs INSIDE
// that run — so the owner run's status is definitionally
// in_progress/queued while the guard executes, and the "owner must be
// completed" fail-safe can NEVER delete a same-run draft. Production
// shape (v1.0.933 run 52941486357, v1.0.938 run 5308057115): the
// fail-closed trains stayed green with release-provenance SKIPPED, the
// guard kept its own train's draft ("refusing to delete a possibly
// mid-upload draft"), and the draft rotted 24h until the daily sweeper
// re-filed the recurring sweep issue. With PROVENANCE_RESULT=skipped
// the same-run delete is provably safe: the guard job needs
// release-provenance, which needs every draft-creating job (binaries,
// web-spa, build-extension, windows-app, macos-app) — all same-run
// creators have settled before the guard starts, and a skipped publish
// point is unreachable forever (rerun --failed never resurrects
// skipped jobs; the post-fix train publishes a NEW tag's draft).
import 'package:test/test.dart';

import 'release_hygiene_test_support.dart';

void main() {
  group('gh-3174 — train guard reclaims its own staged drafts', () {
    String markerDraft(int id, String run, {String tag = 'v1.2.3'}) =>
        '{"id":$id,"draft":true,"tag_name":"$tag",'
        '"body":"Release notes\\n<!-- release-draft-owner: run/$run/job/build-macos-cli-arm64 -->",'
        '"created_at":"2026-11-15T05:23:55Z",'
        '"author":{"login":"release-owner","type":"User"}}';

    test('deletes a same-run staged draft once the publish point skipped', () {
      // The production deadlock shape: marker run == the guard's own run,
      // whose run-level status cannot be "completed" from inside itself
      // (v1.0.933 saw in_progress, v1.0.938 saw queued).
      final run = runTrainGuard(
        'delete-same-run',
        {
          'releases.json': '[${markerDraft(55, '52941486357')}]',
          'run-status.json': '{"status":"in_progress"}',
        },
        extraEnv: {'GITHUB_RUN_ID': '52941486357'},
      );
      expect(run.exitCode, 0, reason: run.out);
      final deletes = run.log.where((l) => l.contains('-X DELETE')).toList();
      expect(deletes, hasLength(1), reason: 'log: ${run.log}');
      expect(deletes.single, contains('releases/55'));
      expect(run.out, contains('deleted=1'));
    });

    test('same-run draft still stays when the publish point is rerunnable', () {
      final run = runTrainGuard(
        'keep-same-run-rerunnable',
        {'releases.json': '[${markerDraft(55, '52941486357')}]'},
        extraEnv: {
          'PROVENANCE_RESULT': 'failure',
          'GITHUB_RUN_ID': '52941486357',
        },
      );
      expect(run.exitCode, 0, reason: run.out);
      expect(
        run.log.where((l) => l.contains('-X DELETE')),
        isEmpty,
        reason:
            'gh-1899: a FAILED provenance is the rerun --failed '
            'recovery vessel — same-run or not',
      );
      expect(run.out, contains('recovery vessel'));
    });

    test('a CONCURRENT run in-flight draft is still kept (mid-upload)', () {
      final run = runTrainGuard(
        'keep-other-run-inflight',
        {
          'releases.json': '[${markerDraft(55, '222')}]',
          'run-status.json': '{"status":"in_progress"}',
        },
        extraEnv: {'GITHUB_RUN_ID': '52941486357'},
      );
      expect(run.exitCode, 0, reason: run.out);
      expect(
        run.log.where((l) => l.contains('-X DELETE')),
        isEmpty,
        reason:
            'the completed-owner fail-safe only relaxes for the '
            'guard\'s OWN run — a sibling run may be mid-upload',
      );
      expect(run.out, contains('deleted=0 kept=1'));
    });
  });
}
