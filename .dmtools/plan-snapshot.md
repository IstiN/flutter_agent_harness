# gh-2830 — publication gate: one green, fresh, single-flight verdict

Ticket: input/gh-2830/request.md. Branch: ai/gh-2830 (base 26946bbf).

## Verified RCA additions (beyond the card, checked live 2026-12-25)

- v1.0.909 was minted by a release-create on a nonexistent tag (release
  v1.0.909 created 05:37:36Z, tag object minted 7 s later → push run
  51733238810). Any `gh release create` on a missing tag mints a tag and
  fires a full train — so the gate must cover ALL tag-minting vectors,
  not just auto_release.sh: (a) auto_release.sh (AC4 as written),
  (b) scripts/release_tag_mint.sh (child pre-stager mint path,
  release_attach_or_create.sh:116-135), (c) manual/API release creates →
  stopped inside the train itself via the release-pending short-circuit.
- Main heads' required contexts are frequently `skipped` (path-filtered /
  deduped legs; verified on 26946bbf: JS engine integration + Binaries
  smoke gate all-skipped ever, Quality gate newest non-skipped success).
  A naive "newest must be success" gate would pend forever and deadlock
  every channel. Verdict semantics (documented deviation from AC1's
  letter, GitHub required-check parity): per required context, take the
  newest check run per name; `skipped` inherits the newest non-skipped
  conclusion (a skip never masks a failure); all-skipped = satisfied
  (GitHub branch-protection semantics); any queued/in_progress = pending;
  absent = pending; failure-family = red (sticky per sha until a newer
  non-skipped success); API error = unknown.

## Tasks

- [x] T1 Verdict gate script — `scripts/ci_verdict_gate.sh <sha> [--channel C] [--alarm] [--out F]`.
  what: reads the 3 required contexts (sm-kicker.yml:59) from
  `commits/<sha>/check-runs` (--paginate, newest-per-name, semantics
  above); prints + writes `verdict=`; exit 0 always (verdict carries the
  meaning); `--alarm` + GH_TOKEN files the dedup'd `[publish-gate]` issue
  (label publish-gate, dedup on sha) on unknown only.
  verify: new test/ci_2830_verdict_gate_test.dart — green/red/pending/
  unknown arms, missing-context → pending, skipped-only → satisfied
  (green), failure-then-skip → red (sticky), in_progress → pending,
  context-name parity with sm-kicker.yml, alarm files exactly one issue
  and dedup skips the second.
- [x] T2 Claim probe + publish gate — `scripts/publish_claim_probe.sh`
  (--channel release-assets|pubdev|workflow-run; verdicts
  claimed|in-flight|intent|unclaimed|unknown; intent = failed/canceled
  matching run within INTENT_WINDOW_SECS, default 6h) and
  `scripts/publish_gate.sh` (composition: freshness assert → verdict gate
  → claim probe → `publish=proceed|skip`; force skips claim probe only;
  every skip arm exits 0 with `::notice::`).
  verify: test/ci_2830_publish_gate_test.dart — claimed/in-flight/intent/
  unclaimed/unknown arms; freshness mismatch ⇒ skip + notice + exit 0;
  red verdict ⇒ skip; unknown claim + green verdict ⇒ proceed with
  warning; killed-producer intent arm (IT-9).
- [x] T3 Daily plan gate — daily_plan.sh exports head_sha + verdict;
  non-green verdict ⇒ changed=false (zero legs, green-neutral, loud
  notice); daily-publish.yml plan job wiring (outputs verdict/head_sha,
  permissions checks:read + issues:write, PUBLISH_GATE_ALARM=1) and every
  leg passes `-f sha=<head_sha>` + `--adopt-if-matching --expect-sha`.
  verify: extend new daily-gate test file (IT-6): red head ⇒ changed=false
  + verdict output; green head unchanged; head_sha exported; static test
  asserts every dispatch step passes sha.
- [x] T4 Adopt-watch — dispatch_and_watch.sh `--adopt-if-matching` +
  `--expect-sha`: pre-dispatch probe (workflow, displayTitle, headSha,
  queued/in_progress) ⇒ adopt-watch newest match, skip dispatch; adopted
  children are NEVER cancelled (orphan path excludes them); post-dispatch
  correlation unchanged (title + floor, never pre-floor).
  verify: extend dispatch test file (IT-7): in-flight match ⇒ no
  `gh workflow run` call, watcher adopts and reports conclusion; adopted
  child + leg TERM ⇒ no cancel; no match ⇒ dispatch as before.
- [x] T5 Tag-mint guards (AC4) — auto_release.sh: reconcile the local
  last tag against its remote peel (stale-local-tag class), then refuse
  (exit 0 + notice) when the last tag's train is red or in flight on the
  SAME sha; release_tag_mint.sh: refuse the mint under the same
  condition. auto_release.sh gains a READ-ONLY gh surface (train probes);
  the no-release-create invariant is unchanged.
  verify: test/ci_2830_tag_train_gate_test.dart fixture repos + stub gh —
  v1.0.908 red ⇒ no v1.0.909 + notice; in-flight ⇒ no new tag; green
  train / no train ⇒ behavior unchanged; coalesce + pending-commits arms
  unchanged; stale local tag reconciled; mint refuses on red train.
- [x] T6 Duplicate-train short-circuit — new
  scripts/release_train_gate.sh: on tag-push AND release arms, when an
  older v* tag dereferences to the SAME commit and its push train is
  terminal (any conclusion) or in flight ⇒ pending=false (the whole
  train green-skips, explicit notice); API error ⇒ fail-open + warning.
  Wired into ci.yml's inline release-pending step (no new leg gating).
  verify: test/ci_2830_train_gate_test.dart — duplicate of a failed train
  ⇒ pending=false; duplicate of an in-flight train ⇒ pending=false; new
  sha ⇒ pending=true (untouched); no train on the older tag ⇒ fail-open;
  schedule/dispatch arms untouched.
- [x] T7 Red push twin (AC9) — release_dedupe_check.sh: newest push run
  for the tag decides; failure/canceled ⇒ dedupe=true with the red-twin
  notice; success ⇒ dedupe=true (unchanged); no recent run ⇒ false
  (unchanged); API error ⇒ false + warning (unchanged). Update the
  script header, the ci.yml gh-1625 comment block, the selftest arms and
  ci_release_dedupe_guard_test.dart.
  verify: extended selftest/Dart arms — red/canceled/success/no-run/
  API-error.
- [x] T8 Single-flight keys (AC5) — build-mobile group
  `(android_content, ios_content, github.sha)`; build-macos + build-
  windows `(github.sha)`; office-addin + store-metadata `(github.sha)`,
  cancel-in-progress: false; release-appstore gains a concurrency block
  `(inputs.version, inputs.platforms)`, cancel-in-progress: false.
  verify: update release_empty_latest_guard_test REG; new REG-13 test
  (test/ci_2830_concurrency_guard_test.dart): no run_id in any publishing
  workflow's group; no floating-ref-only keys (sha, constant, inputs.*,
  or tags-restricted refs/tags keys allowed); release-appstore has a
  block.
- [x] T9 Child gate wiring (AC2/AC8) — build-mobile/build-macos/build-
  windows gain a `sha` input + a `publish-gate` job (freshness + verdict
  + claim probe → `publish` output) gating EVERY build/submit/attach
  job's `if`; pages.yml + office-addin.yml gain a `sha` input + a
  freshness assert; build-windows.yml drops the daily installer (exe)
  attach (train-only producer, REG-14).
  verify: test/ci_2830_workflow_gate_wiring_test.dart (IT-5 + REG-14):
  every publishing job needs publish-gate and its if checks publish ==
  proceed; negative arm (a workflow without the gate reds the test);
  sha input present; required-asset producers unique (exe = ci.yml
  windows-app only); pages/office-addin freshness step present.
- [x] T10 App Store gate (AC2/AC10) — release-appstore.yml gains `sha`
  (optional) + `force` (default false) inputs + a publish-gate job:
  sha present ⇒ verdict gate (green proceeds; red/pending skip; unknown
  skip + dedup'd issue); sha absent ⇒ skip-green notice unless force
  (owner override, documented; the verdict gate itself is not executable
  without a sha); claim probe = run-history intent probe excluding this
  run id; submit jobs gate on `publish == proceed` + gain the concurrency
  group from T8.
  verify: static wiring test + publish_gate arms already covered in T2.
- [x] T11 Documentation (AC12) — docs/ci.md: replace the "One daily at a
  time" bullet with the full verdict-gate + single-flight contract per
  channel; daily-publish.yml header names the gate; AGENTS.md docs index
  untouched (docs/ci.md already indexed).
  verify: static test asserts the docs section + header marker (part of
  the wiring test file).
- [ ] T12 Regression guards + full suite — REG-15 (test/ci_2830_
  concurrency_guard_test.dart): no cancel path in any publishing workflow
  or its scripts outside dispatch_and_watch.sh's sanctioned never-started
  orphan paths; full `dart test` run on the final revision; fix fallout in
  the tests this change intentionally supersedes (release_hygiene
  auto-release gh-surface assert; ci_release_dedupe_guard; dispatch_watch
  arg-parse; release_empty_latest REG).
  verify: full suite green; targeted new files green first.

## Decisions

- Verdict semantics: skip-satisfies + sticky-red (verified against the
  live API; naive newest-must-succeed deadlocks main-head and tag-head
  publications because path-filtered required contexts only ever skip).
  Documented in docs/ci.md; parity with sm-kicker.yml:59 asserted by test.
- The duplicate-tag-train vector (manual/API release-create minting a tag)
  is stopped inside the train (release-pending short-circuit), because no
  repo-side script runs before a web-UI release create.
- Intent marker (AC11) = run-history intent window (6 h, DEDUPE window
  parity): a failed/canceled matching child run inside the window reads
  in-flight ⇒ next run refuses to submit; outside it, unclaimed (next
  daily retries). No new infrastructure (per-channel probes only, per the
  card's recommendation the working set pre-decided).
- The daily pubdev leg keeps its recovery mechanics (its rerun target
  self-gates on dart_ok inside ci.yml); the plan-level verdict gate stops
  the whole leg set on a red head (AC3).
- Second-tier items (pages/office-addin verdict gates, publish-fa-*
  cancel-in-progress review, SM dispatch plane) are out of scope per the
  card; pages/office-addin still get the AC8 freshness assert.

## Open questions

- None blocking. AC10's unknown-policy and the per-channel-claims owner
  gates are pre-decided in the card (fail-closed + dedup'd issue; probes
  only). App Store submissions without a sha ride the documented force
  override (E9) — flagged in docs/ci.md.
