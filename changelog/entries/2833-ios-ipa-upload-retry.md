---
type: fix
scope: ci
issue: 2833
---

- fix(ci): the daily-publish testflight leg survives a stalled IPA artifact
  upload (gh-2833). The `Build iOS IPA` job uploaded the ~59 MB IPA through a
  single-shot `actions/upload-artifact` step: run 51902545883 red'd the whole
  leg with every earlier step green when the self-hosted macos-m5 box's
  blob-storage uplink degraded to ~27 KB/s — no 8 MB chunk completed inside
  the 5-minute window the action's internal progress monitor allows
  ("Upload progress stalled."), the step aborted, and the same attempt then
  pushed the remaining bytes through over the next 14 minutes. The upload now
  rides the gh-1412 one-shot retry valve plus the property that makes it
  rescue the JOB (probe-verified Actions semantics: a failed primary without
  `continue-on-error` reds the job even when every later step succeeds): the
  primary carries `id` + `continue-on-error: true` + `overwrite: true`
  (gh-2200 rerun idempotency), and a `Retry IPA upload after stall` step
  re-runs the same digest-pinned action on
  `steps.<id>.outcome == 'failure'` with the same name/path/retention and
  `overwrite: true`; a red retry still reds the leg loudly. Guarded by
  test/ci_2833_ios_ipa_upload_retry_guard_test.dart.
