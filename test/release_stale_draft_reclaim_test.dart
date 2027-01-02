// gh-2318 fresh-draft reclaim coverage, split from release_hygiene_test.dart
// to keep both suites below the whole-tree 2800-line loc ratchet.
// gh-250 extends the same suite with the stale failed-train recovery-vessel
// class (lifecycle-managed hygiene, never a re-filing finding).
import 'dart:convert';

import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import 'release_hygiene_test_support.dart';

void main() {
  // ── gh-2318 — sweep reclaims never-publishable fresh drafts ──────────────
  // v1.0.739 shape: a daily-child draft-staging leg mints the tag
  // (release_tag_mint.sh) + stages the draft, then the freshly fired tag
  // train fails upstream of release-provenance. When that happens the
  // gh-2230 train-draft-guard either has not run yet (draft created after
  // the guard — long attach legs) or kept the draft (owner run in-flight at
  // train end) — and the 24h sweeper was the ONLY remaining net, re-filing
  // the recurring sweep issue a day later. The sweep itself must apply the
  // gh-2230 criterion: a FRESH draft is reclaimable NOW when its ownership
  // marker names a COMPLETED run and the tag's newest concluded ci.yml push
  // train failed with release-provenance SKIPPED (rerun --failed cannot
  // resurrect skipped jobs — nobody will ever publish it). Everything else
  // keeps current semantics: unmarked/human fresh drafts untouched (E1),
  // in-flight owner untouched (mid-upload fail-safe), FAILED provenance is
  // the rerunnable rerun --failed recovery vessel (gh-1899 — waits for the
  // 24h sweep), any lookup failure keeps (never delete blind).
  group(
    'gh-2318 — sweep reclaims never-publishable fresh drafts (failed train)',
    () {
      final freshDate = DateTime.now()
          .toUtc()
          .subtract(const Duration(hours: 1))
          .toIso8601String()
          .substring(0, 19);
      Map<String, Object> freshMarkerDraft(String tag, int id) => {
        'tag_name': tag,
        'id': id,
        'draft': true,
        'created_at': '${freshDate}Z',
        'author': {'login': 'IstiN', 'type': 'User'},
        'body':
            'Release $tag\n'
            '<!-- release-draft-owner: run/427501287/job/release-macos -->',
      };
      final trainUrl = 'https://github.com/OWNER/REPO/actions/runs/44024131629';
      // The failed v1.0.739 train shape: core tests + quality gate red,
      // release-provenance ("Sign release checksums") SKIPPED — the publish
      // point is unreachable, rerun --failed never resurrects it.
      const deadTrainJobs = {
        'jobs': [
          {'name': 'Core tests (shard 3/4)', 'conclusion': 'failure'},
          {'name': 'Quality gate', 'conclusion': 'failure'},
          {'name': 'Sign release checksums', 'conclusion': 'skipped'},
          {'name': 'Advance vpinned marker', 'conclusion': 'failure'},
        ],
      };
      Map<String, String> fixtures({
        String trainRuns = '',
        String trainJobs = '',
        String runStatus = '',
      }) => {
        'issues.tsv': '',
        'runs.tsv': '',
        if (trainRuns.isNotEmpty) 'train-runs.json': trainRuns,
        if (trainJobs.isNotEmpty) 'train-jobs.json': trainJobs,
        if (runStatus.isNotEmpty) 'run-status.json': runStatus,
      };

      test(
        'a fresh marker draft whose owner completed and whose train failed with '
        'skipped provenance is reclaimed NOW (multi-item: twins share the tag)',
        () {
          final run = runSweeper(
            'reclaim-fresh',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 44024131629,
                    'conclusion': 'failure',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode(deadTrainJobs),
              )
              ..['releases.json'] = jsonEncode([
                freshMarkerDraft('v1.0.739', 739001),
                freshMarkerDraft('v1.0.739', 739002),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/739001'),
            reason:
                'the fresh draft is provably never-publishable (owner '
                'completed, train failed with skipped provenance) — the '
                'sweep must reclaim it NOW, not at 24h (gh-2318)',
          );
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/739002'),
            reason: 'the gh-1899 twin must be reclaimed too (multi-item)',
          );
          expect(run.body, isNotNull, reason: 'the sweep issue is still filed');
          expect(
            run.body,
            contains('v1.0.739'),
            reason: 'the reclaimed draft is named in the issue',
          );
          expect(
            run.body,
            contains('actions/runs/44024131629'),
            reason: 'the failed train is named — it is the broken step',
          );
          expect(
            run.body,
            contains('concluded failure'),
            reason: 'the train conclusion rides the issue',
          );
          expect(
            run.body,
            contains('Core tests (shard 3/4)'),
            reason: 'the failed jobs ride the issue (gh-2105 diagnosis)',
          );
          expect(
            run.body,
            contains('Reclaimed early'),
            reason:
                'the reclaim must be visible as an early (<24h) action, '
                'distinct from the stale >24h sweep deletions',
          );
          expect(
            run.body,
            contains('publish point is unreachable'),
            reason: 'the reclaim reason is stated in the issue',
          );
          expect(
            run.body,
            isNot(contains('died between asset upload and publish')),
            reason:
                'the generic create-death prose must NOT fire when the '
                'real blocker is the failed train',
          );
          expect(
            run.stdoutText,
            contains('reclaimed-early=v1.0.739'),
            reason: 'the job summary line names the early reclaims',
          );
          expect(
            run.stdoutText,
            isNot(contains('::error::')),
            reason: 'the sweep stays green through the reclaim path',
          );
        },
      );

      test('a fresh marker draft whose owner run is STILL IN-FLIGHT is kept '
          '(mid-upload fail-safe — the 24h sweep remains the backstop)', () {
        final run = runSweeper(
          'reclaim-inflight',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131629,
                  'conclusion': 'failure',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(deadTrainJobs),
              runStatus: '{"status":"in_progress"}',
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739003),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          isNot(contains('-X DELETE')),
          reason:
              'an in-flight owner run may still be attaching assets — '
              'never delete a possibly mid-upload draft',
        );
        expect(run.log.where((l) => l.contains('--workflow')), isEmpty);
      });

      test('a fresh marker draft whose tag has an in-flight train newer than '
          'a failed train is kept — the live train may still publish it', () {
        final run = runSweeper(
          'reclaim-newer-train-inflight',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131631,
                  'conclusion': null,
                  'url': trainUrl,
                },
                {
                  'databaseId': 44024131629,
                  'conclusion': 'failure',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(deadTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739008),
            ]),
        );
        expect(
          run.log.join('\n'),
          isNot(contains('-X DELETE')),
          reason:
              'the older failed train does not own the draft exclusively — '
              'the newer in-flight train may still publish it, so the fresh '
              'reclaim must keep it regardless of the skipped provenance '
              'diagnosis from the older run',
        );
      });

      test('a fresh marker draft whose train failed but provenance FAILED '
          '(rerunnable) is kept — it is the rerun --failed recovery vessel '
          '(gh-1899 convention)', () {
        final rerunnableJobs = {
          'jobs': [
            {'name': 'Quality gate', 'conclusion': 'failure'},
            {'name': 'Sign release checksums', 'conclusion': 'failure'},
          ],
        };
        final run = runSweeper(
          'reclaim-rerunnable',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131629,
                  'conclusion': 'failure',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(rerunnableJobs),
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739004),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          isNot(contains('-X DELETE')),
          reason:
              'a FAILED provenance IS rerunnable — the staged draft stays '
              'as the rerun --failed recovery vessel until the 24h sweep '
              '(gh-1899 convention, same criterion as the train guard)',
        );
      });

      test('a fresh marker draft with NO failed train (green or in-flight) is '
          'kept — ordinary fresh semantics', () {
        // Green train.
        final green = runSweeper(
          'reclaim-green-train',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131630,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(deadTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739005),
            ]),
        );
        expect(
          green.log.join('\n'),
          isNot(contains('-X DELETE')),
          reason: 'a green train may still publish the draft — untouched',
        );
        // Train still in flight (conclusion null) — no concluded failure.
        final inFlightTrain = runSweeper(
          'reclaim-train-inflight',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131631,
                  'conclusion': null,
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(deadTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739006),
            ]),
        );
        expect(
          inFlightTrain.log.join('\n'),
          isNot(contains('-X DELETE')),
          reason:
              'a train that has not concluded cannot be diagnosed as dead — '
              'the draft stays with its in-flight owner',
        );
      });

      test('an undiagnosable publish point (provenance job absent from the '
          'train jobs) keeps the draft — never delete blind', () {
        final run = runSweeper(
          'reclaim-failsafe',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 44024131629,
                  'conclusion': 'failure',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode({
                'jobs': [
                  {'name': 'Quality gate', 'conclusion': 'failure'},
                ],
              }),
            )
            ..['releases.json'] = jsonEncode([
              freshMarkerDraft('v1.0.739', 739007),
            ]),
        );
        expect(
          run.log.join('\n'),
          isNot(contains('-X DELETE')),
          reason:
              'without a provable SKIPPED publish point the reclaim must '
              'not fire — fail-safe keeps, the 24h sweeper backstops',
        );
      });

      test('static pin: the sweep matches the publish point by its ci.yml job '
          'name — a rename must break this test, not production silently', () {
        final ci = jobsOf('.github/workflows/ci.yml');
        final prov = ci['release-provenance'] as YamlMap;
        expect(
          prov['name'],
          equals('Sign release checksums'),
          reason:
              'sweep_stale_drafts.sh identifies the publish point by this '
              'exact job name when deciding the reclaim (gh-2318) — update '
              'both together',
        );
      });
    },
  );

  // ── gh-250 — stale failed-train recovery vessels are hygiene, not findings ─
  // The v1.0.788 shape: a train's release-provenance FAILED (rerunnable),
  // so both the gh-2230 train-draft-guard and the gh-2318 fresh reclaim
  // deliberately KEPT the staged draft as the rerun --failed recovery
  // vessel (gh-1899 convention). A superseded failed train is never rerun,
  // so the vessel rotted exactly 24h — and the sweep then swept it as a
  // bot-bucket stale-draft FINDING, re-filing the recurring sweep issue
  // (gh-250) with the misleading "recurrence means a lifecycle guard is
  // missing" prose for a lifecycle that was fully by design. The stale
  // sweep must apply the same failed-train lifecycle awareness: a STALE
  // well-formed-marker draft whose owner run completed, whose tag has NO
  // queued/in-flight ci.yml push train, and whose newest concluded train's
  // release-provenance conclusion is diagnosable is the never-recovered
  // vessel — reclaimed as routine hygiene (gh-236/gh-2372 convention:
  // visible in the summary, never a stale-draft finding, so the issue
  // auto-closes when only this traffic remains). Fail-safe keeps mirror
  // the train guard: an in-flight train on the tag keeps the draft (a
  // rerun --failed may be actively using the vessel), unmarked drafts and
  // any lookup failure keep their existing bot-bucket finding semantics.
  group(
    'gh-250 — sweep reclaims never-recovered failed-train staged drafts as hygiene',
    () {
      final staleDate = DateTime.now()
          .toUtc()
          .subtract(const Duration(hours: 30))
          .toIso8601String()
          .substring(0, 19);
      Map<String, Object> staleMarkerDraft(String tag, int id) => {
        'tag_name': tag,
        'id': id,
        'draft': true,
        'created_at': '${staleDate}Z',
        'author': {'login': 'IstiN', 'type': 'User'},
        'body':
            'Release $tag\n'
            '<!-- release-draft-owner: run/46024478783/job/release-macos -->',
      };
      final trainUrl = 'https://github.com/OWNER/REPO/actions/runs/46024478783';
      // The cancelled v1.0.788 train shape: provenance FAILED (rerunnable —
      // the gh-1899 vessel keep), the marker-advance job failed with it,
      // the run concluded cancelled. Nobody ever reran it.
      const vesselTrainJobs = {
        'jobs': [
          {'name': 'Sign release checksums', 'conclusion': 'failure'},
          {'name': 'Advance vpinned marker', 'conclusion': 'failure'},
        ],
      };
      Map<String, String> fixtures({
        String trainRuns = '',
        String trainJobs = '',
        String runStatus = '',
      }) => {
        'issues.tsv': '',
        'runs.tsv': '',
        if (trainRuns.isNotEmpty) 'train-runs.json': trainRuns,
        if (trainJobs.isNotEmpty) 'train-jobs.json': trainJobs,
        if (runStatus.isNotEmpty) 'run-status.json': runStatus,
      };

      test(
        'a STALE marker draft whose train failed with rerunnable provenance is '
        'reclaimed as hygiene — deleted, but never a re-filing finding',
        () {
          final run = runSweeper(
            'vessel-stale',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 46024478783,
                    'conclusion': 'cancelled',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode(vesselTrainJobs),
              )
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.788', 788001),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/788001'),
            reason:
                'the never-recovered vessel is still reclaimed at the 24h '
                'expiry — the deletion timing is unchanged (gh-250)',
          );
          expect(
            run.body,
            isNull,
            reason:
                'the reclaim must NOT re-file the recurring sweep issue — '
                'the keep was deliberate (gh-1899 recovery vessel) and the '
                'superseded failed train is never rerun, so this is routine '
                'hygiene (gh-236/gh-2372 convention), not a rot finding',
          );
          expect(
            logText,
            isNot(contains('issue create')),
            reason: 'no finding → no issue filed',
          );
          expect(
            run.stdoutText,
            contains('vessels=v1.0.788'),
            reason: 'the job summary line names the vessel reclaims',
          );
          expect(
            run.stdoutText,
            contains('issue=none needed'),
            reason: 'no finding → no issue lifecycle action',
          );
          expect(
            run.stdoutText,
            isNot(contains('::error::')),
            reason: 'the sweep stays green through the vessel reclaim path',
          );
        },
      );

      test('multi-item: twin vessels on the same failed tag are both reclaimed '
          '(the prov=cancelled JOB arm is pinned separately below)', () {
        final run = runSweeper(
          'vessel-twins',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 46024478783,
                  'conclusion': 'cancelled',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode({
                'jobs': [
                  {'name': 'Sign release checksums', 'conclusion': 'failure'},
                  {'name': 'Advance vpinned marker', 'conclusion': 'failure'},
                ],
              }),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.788', 788002),
              staleMarkerDraft('v1.0.788', 788003),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/788002'),
        );
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/788003'),
          reason: 'the gh-1899 twin vessel must be reclaimed too',
        );
        expect(run.body, isNull, reason: 'hygiene reclaims never file');
      });

      test(
        'when an open sweep issue exists, the clean-sweep auto-close names the '
        'vessel reclaims — the reclaim must never be invisible',
        () {
          final run = runSweeper(
            'vessel-close',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 46024478783,
                    'conclusion': 'cancelled',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode(vesselTrainJobs),
              )
              ..['issues.tsv'] =
                  '12\t[daily-publish] stale release drafts swept\n'
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.788', 788004),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('issue close 12'),
            reason: 'only vessels were reclaimed (not a finding) — auto-close',
          );
          expect(
            logText,
            contains('never-recovered failed-train staged draft(s)'),
            reason: 'the close comment names the reclaim for visibility',
          );
          expect(run.stdoutText, contains('auto-closed #12'));
          expect(
            run.body,
            isNull,
            reason: 'the auto-close must not re-file the issue',
          );
        },
      );

      test(
        'a STALE vessel whose tag has a queued/in-flight newer train is KEPT — '
        'a rerun --failed may be actively using the staged draft',
        () {
          final run = runSweeper(
            'vessel-keep-inflight-train',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 46024478790,
                    'conclusion': null,
                    'url': trainUrl,
                  },
                  {
                    'databaseId': 46024478783,
                    'conclusion': 'cancelled',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode(vesselTrainJobs),
              )
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.788', 788005),
              ]),
          );
          expect(
            run.log.where((l) => l.contains('-X DELETE')),
            isEmpty,
            reason:
                'the live train may still publish the staged draft — '
                'deleting it would break an in-flight recovery',
          );
          expect(run.body, isNull, reason: 'a kept vessel is not a finding');
          expect(
            run.stdoutText,
            contains('vessels-kept=v1.0.788'),
            reason: 'the keep is visible in the job summary',
          );
        },
      );

      test(
        'a STALE vessel on a failed train with an UNDIAGNOSABLE publish point '
        '(provenance job absent) keeps the existing bot-bucket finding '
        'semantics — the class never acts on an incomplete diagnosis',
        () {
          final run = runSweeper(
            'vessel-undiagnosed',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 46024478783,
                    'conclusion': 'failure',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode({
                  'jobs': [
                    {'name': 'Quality gate', 'conclusion': 'failure'},
                  ],
                }),
              )
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.788', 788006),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/788006'),
            reason: 'the delete is never gated on the diagnosis (gh-2105)',
          );
          expect(
            run.body,
            isNotNull,
            reason:
                'without a diagnosable publish point the sweep cannot prove '
                'the lifecycle — the existing bot-bucket finding semantics '
                'hold (issue filed, recovery action named)',
          );
          expect(
            run.body,
            contains('Rerun the train'),
            reason: 'the recovery action prose is unchanged in this path',
          );
        },
      );

      test(
        'a STALE marker draft on a failed train with a SUCCESS publish point '
        'stays a finding — success is outside the diagnosable set '
        '(skipped/failure/cancelled): the publish point ran and a staged '
        'draft still rotted, an anomaly that must not reclassify as hygiene',
        () {
          final run = runSweeper(
            'vessel-prov-success',
            fixtures(
                trainRuns: jsonEncode([
                  {
                    'databaseId': 46024478783,
                    'conclusion': 'failure',
                    'url': trainUrl,
                  },
                ]),
                trainJobs: jsonEncode({
                  'jobs': [
                    {'name': 'Sign release checksums', 'conclusion': 'success'},
                    {'name': 'Advance vpinned marker', 'conclusion': 'failure'},
                  ],
                }),
              )
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.788', 788007),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/788007'),
            reason:
                'deletion timing is unchanged (gh-2105) — the anomaly is '
                'deleted either way; only the accounting differs',
          );
          expect(
            run.body,
            isNotNull,
            reason:
                'a success publish point is not diagnosable (docs/ci.md: '
                'skipped = unreachable, failure/cancelled = rerunnable) — '
                'a draft that rotted under a SUCCESSFUL publish point is an '
                'anomaly needing eyes, so the bot-bucket finding holds',
          );
          expect(
            run.body,
            contains('Rerun the train'),
            reason:
                'the finding names the recovery action, not routine '
                'hygiene prose ("rerunnable (success ...)" would be inverted)',
          );
        },
      );

      test('a STALE vessel whose failed train has a CANCELLED publish point is '
          'reclaimed like the failure arm — cancelled provenance is '
          'rerunnable-but-never-recovered, the same vessel class', () {
        final run = runSweeper(
          'vessel-prov-cancelled',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 46024478783,
                  'conclusion': 'cancelled',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode({
                'jobs': [
                  {'name': 'Sign release checksums', 'conclusion': 'cancelled'},
                  {'name': 'Advance vpinned marker', 'conclusion': 'failure'},
                ],
              }),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.788', 788008),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/788008'),
          reason: 'the never-recovered vessel is reclaimed at the expiry',
        );
        expect(
          run.body,
          isNull,
          reason:
              'cancelled provenance is rerunnable-but-never-recovered — '
              'the same vessel class as failure (hygiene, never a finding)',
        );
        expect(
          run.stdoutText,
          contains('vessels=v1.0.788'),
          reason: 'the reclaim is accounted in the vessel summary line',
        );
      });

      test('a STALE marker draft whose owner run is STILL IN-FLIGHT keeps the '
          'FINDING (delete + file) — the old bot-bucket semantics; only a '
          'queued/in-flight TRAIN keeps the draft', () {
        final run = runSweeper(
          'vessel-owner-inflight',
          fixtures(runStatus: '{"status":"in_progress"}')
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.788', 788009),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/788009'),
          reason:
              'an in-flight owner run does NOT keep the stale draft — the '
              'delete is unchanged from the old bot bucket (the draft may '
              'be mid-upload from a hung run)',
        );
        expect(
          run.body,
          isNotNull,
          reason:
              'the finding semantics hold (docs/ci.md: an in-flight owner '
              'run keeps the existing bot-bucket finding) — the sweep '
              'files the issue so the anomaly gets eyes',
        );
        expect(
          run.stdoutText,
          isNot(contains('vessels-kept=v1.0.788')),
          reason: 'this is a finding, not a vessel keep',
        );
      });
    },
  );
  // ── gh-3174 — green fail-closed-train staged drafts are hygiene too ──────
  // The v1.0.933/v1.0.938 shape (the exact drafts this issue swept): the
  // gh-2872 ci-red circuit breaker blocked a whitelisted scope, so the tag
  // train ran GREEN with release-provenance ("Sign release checksums")
  // SKIPPED — the publish point is unreachable (rerun --failed never
  // resurrects skipped jobs) and the staged draft was never published. The
  // sweep's train_diagnosis() only looks at FAILED trains, so this class
  // came back EMPTY, fell through to the generic bot-bucket finding, and
  // re-filed the recurring sweep issue with the provably false "a
  // `gh release create` step died between asset upload and publish" prose
  // (both creating runs concluded success). The stale sweep must apply the
  // green-train criterion like the gh-250 failed-train one: a STALE
  // well-formed-marker draft whose owner run completed, whose tag has NO
  // queued/in-flight ci.yml push train, and whose newest concluded train
  // SUCCEEDED with a SKIPPED release-provenance is the gh-2872 designed
  // expiry — reclaimed as routine hygiene (gh-236/2372/250 convention:
  // visible, never a finding, so the issue auto-closes on this traffic).
  // Fail-safe mirrors gh-250 exactly: an in-flight train on the tag keeps
  // the finding (a live train may still publish), a success (the publish
  // point ran — an anomaly) or any other conclusion, unmarked drafts, and
  // any lookup failure keep the existing bot-bucket finding semantics.
  group(
    'gh-3174 — sweep reclaims green fail-closed-train staged drafts as hygiene',
    () {
      final staleDate = DateTime.now()
          .toUtc()
          .subtract(const Duration(hours: 30))
          .toIso8601String()
          .substring(0, 19);
      // The production marker shape: the draft's owner run IS the green
      // train (the ci.yml staging legs stamp their own run id).
      Map<String, Object> staleMarkerDraft(String tag, int id) => {
        'tag_name': tag,
        'id': id,
        'draft': true,
        'created_at': '${staleDate}Z',
        'author': {'login': 'IstiN', 'type': 'User'},
        'body':
            'Release $tag\n'
            '<!-- release-draft-owner: run/53080571115/job/binaries-ubuntu-x64-tar -->',
      };
      final trainUrl = 'https://github.com/OWNER/REPO/actions/runs/53080571115';
      // The v1.0.938 train shape: GREEN overall, the publish point
      // fail-closed-SKIPPED under blocked scopes, nothing failed.
      const failClosedTrainJobs = {
        'jobs': [
          {
            'name': 'ci-red blocked-scope gate (gh-2872)',
            'conclusion': 'success',
          },
          {'name': 'Build macOS (debug)', 'conclusion': 'success'},
          {'name': 'Sign release checksums', 'conclusion': 'skipped'},
          {'name': 'Publish to pub.dev', 'conclusion': 'skipped'},
          {'name': 'Advance vpinned marker', 'conclusion': 'skipped'},
        ],
      };
      Map<String, String> fixtures({
        String trainRuns = '',
        String trainJobs = '',
        String runStatus = '',
      }) => {
        'issues.tsv': '',
        'runs.tsv': '',
        if (trainRuns.isNotEmpty) 'train-runs.json': trainRuns,
        if (trainJobs.isNotEmpty) 'train-jobs.json': trainJobs,
        if (runStatus.isNotEmpty) 'run-status.json': runStatus,
      };

      test('a STALE marker draft on a GREEN train with skipped provenance is '
          'reclaimed as hygiene — deleted, never a re-filing finding', () {
        final run = runSweeper(
          'cb-stale',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 53080571115,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(failClosedTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.938', 938001),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/938001'),
          reason: 'the gh-2872 designed expiry still deletes the draft',
        );
        expect(
          run.body,
          isNull,
          reason:
              'nothing died and nothing failed to publish — the '
              'fail-closed skip is the designed lifecycle, so the reclaim '
              'must NOT re-file the recurring sweep issue',
        );
        expect(logText, isNot(contains('issue create')));
        expect(
          run.stdoutText,
          contains('fail-closed=v1.0.938'),
          reason: 'the job summary names the fail-closed reclaims',
        );
        expect(run.stdoutText, contains('issue=none needed'));
        expect(run.stdoutText, isNot(contains('::error::')));
      });

      test('multi-item: stale drafts on two green fail-closed tags are both '
          'reclaimed as hygiene (no issue either way)', () {
        final run = runSweeper(
          'cb-twins',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 53080571115,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(failClosedTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.933', 933001),
              staleMarkerDraft('v1.0.938', 938002),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/933001'),
        );
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/938002'),
        );
        expect(run.body, isNull, reason: 'hygiene reclaims never file');
        expect(run.stdoutText, contains('fail-closed=v1.0.933 v1.0.938'));
      });

      test('a GREEN train whose publish point SUCCEEDED is not this class — '
          'a staged draft that rotted under a successful publish point stays '
          'the bot-bucket finding (anomaly needing eyes)', () {
        final run = runSweeper(
          'cb-prov-success',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 53080571115,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode({
                'jobs': [
                  {'name': 'Sign release checksums', 'conclusion': 'success'},
                ],
              }),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.938', 938003),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/938003'),
          reason: 'deletion timing is unchanged — only the accounting differs',
        );
        expect(
          run.body,
          isNotNull,
          reason:
              'success provenance means the publish point RAN — a '
              'draft that still rotted is an anomaly, so the finding '
              'semantics hold',
        );
        expect(
          run.stdoutText,
          isNot(contains('fail-closed=v1.0.938')),
          reason:
              'the unclassifiable shape must not land in the '
              'fail-closed counters',
        );
      });

      test('a queued/in-flight newer train on the tag keeps the finding — a '
          'live train may still publish the staged draft', () {
        final run = runSweeper(
          'cb-inflight-train',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 53080571200,
                  'conclusion': null,
                  'url':
                      'https://github.com/OWNER/REPO/actions/runs/53080571200',
                },
                {
                  'databaseId': 53080571115,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(failClosedTrainJobs),
            )
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.938', 938004),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('api -X DELETE repos/OWNER/REPO/releases/938004'),
          reason: 'the delete is never gated on the diagnosis (gh-2105)',
        );
        expect(
          run.body,
          isNotNull,
          reason:
              'a live train may still publish — fail-safe keeps the '
              'existing finding semantics (never reclassify blind)',
        );
        expect(run.stdoutText, isNot(contains('fail-closed=v1.0.938')));
      });

      test(
        'no diagnosable train at all keeps the legacy bot-bucket finding — '
        'a genuinely dead create (no train to explain the draft) still files',
        () {
          final run = runSweeper(
            'cb-no-train',
            fixtures()
              ..['releases.json'] = jsonEncode([
                staleMarkerDraft('v1.0.938', 938005),
              ]),
          );
          final logText = run.log.join('\n');
          expect(
            logText,
            contains('api -X DELETE repos/OWNER/REPO/releases/938005'),
          );
          expect(
            run.body,
            isNotNull,
            reason:
                'the legacy class (create died, no train to explain it) '
                'must keep filing — the green-train probe only reclassifies '
                'on a diagnosable green fail-closed train',
          );
          expect(
            run.body,
            contains('gh release create'),
            reason: 'the legacy prose is unchanged in this path',
          );
          expect(run.stdoutText, isNot(contains('fail-closed=v1.0.938')));
        },
      );

      test('when an open sweep issue exists, the clean-sweep auto-close names '
          'the fail-closed reclaims — the reclaim must never be invisible', () {
        final run = runSweeper(
          'cb-close',
          fixtures(
              trainRuns: jsonEncode([
                {
                  'databaseId': 53080571115,
                  'conclusion': 'success',
                  'url': trainUrl,
                },
              ]),
              trainJobs: jsonEncode(failClosedTrainJobs),
            )
            ..['issues.tsv'] =
                '12\t[daily-publish] stale release drafts swept\n'
            ..['releases.json'] = jsonEncode([
              staleMarkerDraft('v1.0.938', 938006),
            ]),
        );
        final logText = run.log.join('\n');
        expect(
          logText,
          contains('issue close 12'),
          reason: 'only fail-closed drafts were reclaimed — auto-close',
        );
        expect(
          logText,
          contains('fail-closed'),
          reason: 'the close comment names the reclaim class',
        );
        expect(run.stdoutText, contains('auto-closed #12'));
        expect(run.body, isNull, reason: 'the auto-close must not re-file');
      });
    },
  );
}
