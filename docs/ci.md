# CI: daily auto-publish

`daily-publish.yml` is a thin orchestrator that runs the five publish
channels once a day as isolated **legs**: one leg failing never kills the
others, and every failure self-files a GitHub issue. It duplicates no build
logic — each leg dispatches an existing workflow via `gh workflow run` and
watches the run.

## Schedule and change detection

- Cron `17 5 * * *` (daily, 05:17 UTC), plus manual `workflow_dispatch`.
- Legs run only when `main` moved since the last **green** daily run
  (compared by head SHA). No movement → every leg skips → the run stays
  **green** (the #159 lesson: a no-op must never be red). A dispatch can
  override with `force: true`.
- One daily at a time (`concurrency: daily-publish`, queued, never
  cancelled).

## The publication gate (gh-2830)

Every publication channel is a no-op unless the head SHA it publishes
carries a GREEN CI verdict and no other publication of that SHA is in
flight or done. Four pieces, one per concern:

1. **Verdict gate** — `scripts/ci_verdict_gate.sh <sha>` reads the three
   SM-required contexts (`Quality gate`, `JS engine integration
   (quickjs-ng)`, `Binaries smoke gate`) from `commits/<sha>/check-runs`
   and prints `green | red | pending | unknown`. Semantics: the newest
   check run per context decides; `skipped` inherits the newest
   non-skipped conclusion (a skip never masks a failure — sticky red
   until a newer success; recovery is `gh run rerun --failed`, never a
   retag); an all-skipped context is satisfied (GitHub required-check
   parity — path-filtered required contexts otherwise pend forever);
   queued/in_progress or absent ⇒ pending; API error ⇒ unknown.
   Publication is FAIL-CLOSED: red, pending and unknown all mean no
   publish. An unknown verdict also files the dedup'd `[publish-gate]`
   issue (never silent, never twice).
2. **Claim probe** — `scripts/publish_claim_probe.sh`: per channel,
   "already published/in flight for this tag|sha?" Verdicts `claimed`,
   `in-flight`, `intent` (a producer died within the 6h intent window —
   the next run refuses to submit; AC11), `unclaimed`, `unknown`.
   Channels: release assets (GitHub Releases), pub.dev served version,
   and producer run history for the store channels (no read-only ASC/Play
   credential — the store's own duplicate-build rejection stays the
   backstop, E12).
3. **Single-flight keys** — concurrency groups keyed on the SHA (or the
   channel inputs), never `github.run_id`, never a floating
   `github.ref`; `cancel-in-progress: false` everywhere — a queued or
   started child is NEVER cancelled (gh-1903 stays law). REG-13/REG-15
   (`test/ci_2830_concurrency_guard_test.dart`) red any regression even
   when every IT/E2E leg is green.
4. **Producer unification + freshness** — one producer per required
   release artifact (REG-14): the tag train's `binaries` /
   `build-extension` / `windows-app` jobs own `release_required_assets.txt`;
   the daily pre-stager ships DMGs and store artifacts only. Every
   dispatching leg passes the judged sha (`-f sha=`) and
   `--adopt-if-matching`: an in-flight producer for the same
   (workflow, title, sha) is adopt-watched read-only, never dispatched
   twice, never cancelled; a child whose HEAD ≠ the judged sha exits 0
   with a `::notice::skipped — head moved`.

Wiring: the daily plan (`scripts/daily_plan.sh`) exports
`changed`/`verdict`/`head_sha` — a non-green verdict dispatches ZERO legs
(green-neutral, loud). Each build child (`build-mobile`, `build-macos`,
`build-windows`) runs a `publish-gate` job
(`scripts/publish_gate.sh`: freshness → verdict → claim) that gates
every build/submit/attach job; `release-appstore` gates on the same
script (`sha` input + the `force` owner override, which bypasses the
claim probe but never the verdict gate). The tag minter
(`scripts/auto_release.sh`, `scripts/release_tag_mint.sh`) refuses a
second tag while the last tag's train is red or in flight on the same
sha, and `ci.yml`'s `release-pending` short-circuits a DUPLICATE tag
train (`scripts/release_train_gate.sh`: an older v* tag on the same sha
whose train already ran ⇒ `pending=false` — the v1.0.909 class). A red
push twin dedupes the release twin's gate re-run
(`scripts/release_dedupe_check.sh`, AC9): the twin inherits the red
verdict, its release-specific legs still run, nothing publishable
ships.

## The ci-red release-train circuit breaker (gh-2872)

While an OPEN issue labelled `ci-red` reports a failing scope, the
release train skips that scope's legs instead of re-running them into
the same wall, and independent scopes keep building («macos red ⇒
macOS больше не собираем; если линукс ок — пусть дальше работает»).

**Marker.** `ci-red-report` (the terminal issue-filing leg) embeds one
hidden machine-readable marker in every issue body AND comment it
writes:

```
<!-- fa-ci-red-scopes {"scopes":["macos"],"run":52688137435,"jobs":["macOS app set (pre-stage wait)"]} -->
```

`scopes` are normalized by `scripts/ci_red_scopes.sh` — the ONE table
shared by writer and reader: job display-name rules first (`macOS app
set …` → `macos`, `Build Windows installer` → `windows`, `Sign release
checksums` → `provenance`, `Publish to pub.dev` / `Advance vpinned
marker` / `Installer smoke` → `publish`, `Quality gate` →
`quality-gate`, …), then runner-label hints ONLY for ambiguous names
(the `Build native binaries` matrix rows resolve via labels
`macos-m5`/`windows-latest`/`ubuntu-*`). Canonical scopes: `macos`
`windows` `linux` `web` `extension` `provenance` `publish`
`quality-gate`. Anything unknown contributes NOTHING (fail-open warn —
no scope is ever guessed, and no issue text is ever eval'd).

**Gate.** `scripts/ci_red_gate.sh` runs as the cheap `ci-red-gate`
preflight on tag pushes + `release: published` trains (never on PR
validation or schedule ticks), lists OPEN `ci-red` issues, folds the
markers from every body + comment REPLACE-AWARE and AUTHOR-GATED
(gh-2893: only `github-actions[bot]` / `dmtools-factory-bot[bot]` /
OWNER / MEMBER markers are honored — untrusted commenters can neither
add nor clear a block), and applies a LEGACY fallback for marker-less
issues (#2866): the ci-red-report body line `**Failed/cancelled
jobs:** …` is re-classified with the same table — #2866 already blocks
`macos` with no manual issue editing. It exports `blocked_<scope>`
booleans + `blocked_scopes` + `blockers` and writes a run summary naming
the blocker issue(s).

**Marker modes.** The payload shape is either the gh-2872 union marker
or the gh-2893 replace snapshot:

```
<!-- fa-ci-red-scopes {"scopes":["macos"],"run":52688137435,"jobs":["macOS app set (pre-stage wait)"]} -->
<!-- fa-ci-red-scopes {"v":2,"mode":"replace","scopes":["macos"],"run":52999999999,"jobs":[]} -->
```

Markers fold chronologically (body first, then comments in API order):
`union` accumulates, `mode:"replace"` SNAPS the active scope set to the
payload's scopes (a later union re-widens). A trusted replace also
suppresses the legacy body fallback — the freshest machine state wins.
Only `ci_red_reconcile.sh` ever writes `replace`.

**Skip rules.**

- Platform scopes skip ONLY their own legs: `macos` ⇒ `binaries` macos
  rows + `macos-app` (no `build-macos.yml` dispatch, no 360m wait) +
  `macos-app-gate`; `windows` ⇒ windows rows + `windows-app`; `linux`
  ⇒ linux rows; `web` ⇒ `web-spa`; `extension` ⇒ `build-extension`. A
  macOS blocker never stops Linux/Windows and vice versa. Matrix rows
  skip green (`skipped`, never `failure`) so the train neither reddens
  nor files a tracker comment — skipped legs are not collected by
  `ci-red-report` (failure/cancelled only), so an intentionally blocked
  train creates NO new issue and NO comment (AC5).
- Fail-CLOSED publication: while ANY whitelisted scope is blocked,
  `release-provenance` (signing + the `--draft=false --latest` flip)
  and its gates (`macos-app-gate`, `release-asset-smoke`,
  `installer-smoke`, `install-pin-bump`, `publish`) SKIP — a partial
  release is never signed or published; the independent build legs
  still run and their staged draft is reclaimed by
  `train-draft-guard` (a blocked train is never rerunnable to publish:
  skipped jobs don't resurrect on `rerun --failed`, and the post-fix
  train publishes a NEW tag's draft). `scripts/assert_release_assets.sh`
  and `release_required_assets.txt` are untouched — whenever
  provenance runs, the fail-closed assert still guards it.
- `quality-gate` scope ⇒ publication fail-closed only (the existing
  graph already stops red-gate trains on their own run).

**Fail-open.** A GitHub API outage, rate limit or malformed marker
warns and outputs `false` for every scope — the train attempts builds
exactly as before. Only an explicit valid marker (or a recognized
legacy body) on an OPEN `ci-red` issue skips. The gate job is
`continue-on-error` + read-only (`issues: read`) and never exits
non-zero.

**Entry points.** The same gate runs in the children
(`build-macos.yml`, `build-windows.yml` — every job gates on its scope,
so a manual dispatch cannot bypass the skip; open question 3 default:
no override) and in the daily-publish dispatcher (`cli`/`windows` legs
probe before dispatching). `build-mobile.yml` is not gated — there is
no `ios`/`android` scope in the table (fail-open by design; adding one
is an owner decision).

**Green recovery (gh-2893).** The breaker is no longer human-closed
only: `scripts/ci_red_reconcile.sh` runs as the `ci-green-reconcile` leg
after every push train (main / v* tag) and after every standalone
`build-macos.yml` / `build-windows.yml` run, and for each OPEN `ci-red`
issue subtracts the scopes PROVEN green by THAT run — a scope counts
only when at least one of its jobs ran and EVERY job classified into it
concluded `success` (`skipped` NEVER proves green: a train blocked by
the circuit breaker cannot clear its own blocker), and only when the run
STARTED after the issue's last trusted red marker (strict
`run_started_at` compare — a stale green run proves nothing about a
newer failure). Partial recovery narrows the issue via a trusted
`mode:"replace"` marker comment; full recovery posts a `✅ … verified
green in <run url>` receipt and CLOSES the issue. Issues labeled
`pinned` or `needs-human` are human-held and never auto-closed; the
legacy body fallback only ever auto-closes bot-authored issues.
Deliberate strictness (gh-2893 review): a SKIPPED
release-attach leg (`Create macOS/Windows GitHub Release` — a
`create_release=false` dispatch or a publish-gate hold) also disqualifies
its scope for that run, because name-match classifies it into
`macos`/`windows` and `skipped` never proves green. That is stricter
than the ticket's proof table (which names the BUILD jobs as canonical
proof): safe direction — a missed auto-close, never a wrong one — so
such a run merely delays auto-close to the next full release train that
actually runs the release legs.
Reconciliation is BEST-EFFORT: any GitHub API failure warns and exits 0
— it must never turn a green build run red.

**Routing: code vs infra (gh-2893).** `ci-red-report` classifies the
red rows with `ci_red_scopes.sh classify-failures` before filing. Pure
wait/queue/signing timeouts — the bounded pre-stage wait, the gh-2718
completeness gate, ci-sign provisioning, any `cancelled` leg with ZERO
failed steps — route `infra-or-queue`: the issue still FILES (the
breaker must see the red scope) but carries `ci-red:infra` +
`agent:skip` and NO `ai-teammate` assignee, so queue/host timeouts stop
burning `dev` laps. Any deterministic failure row routes `code-defect`
(assignment unchanged). The class transition applies on UPDATE too — a
later code train re-arms `ai-teammate`, a later infra train de-arms it.

**How to clear a block.** Fix the root cause; the next train that really
builds the scope green closes the issue automatically (green recovery
above). Closing manually still works and takes effect immediately — the
query is `state=open`, so a closed issue blocks nothing; closing before
the fix re-enables builds and the next red files a new issue —
expected.

Pinned by `test/ci_2872_ci_red_scopes_test.dart` (classifier + marker),
`test/ci_2872_ci_red_gate_test.dart` (parser/fallback/fail-open),
`test/ci_2872_ci_red_gate_wiring_test.dart` (workflow shape),
`test/ci_red_circuit_breaker_test.dart` (gh-2893 replace fold,
classifier, reconciler, IT replay), and
`test/ci_workflow_invariants_test.dart` (REG-1 workflow invariants).

## Legs

| Leg | Runs | Publishes |
| --- | --- | --- |
| TestFlight | `build-mobile.yml` (`ios_content=all`, `android_content=none`) | iOS IPA → TestFlight, distributed straight to the EXTERNAL group (`TESTFLIGHT_EXTERNAL_GROUP` repo variable + Beta App Review contact variables — lanes fail loudly without them). Android stays excluded (standing owner decision). |
| pub.dev | in-job | **Verifier + recovery**, never publishes directly: pub.dev trusted publishing only accepts OIDC from tag-push runs, which a schedule/dispatch run can never be. When behind, it classifies first (gh-1192): a tag-publish still **executing** (tag-run queued/in-progress at any age, or not visible yet / tag not cut while the bump is fresh) is a neutral **skipped: release in flight** — no error, no issue; the next daily re-verifies. Past the grace windows the recovery path applies: re-run the failed ci.yml tag-publish run (a rerun keeps the original tag-push event/OIDC claims); unrecoverable states fail loudly → issue with a manual-publish instruction. |
| CLI + desktop | `build-macos.yml` (`create_release=true`) | macOS DMG/app set (signed + notarized) → GitHub Release (the next-tag draft pre-stage; gh-2830 REG-14: the CLI tarballs and `fa-extension.zip` are the TAG TRAIN's assets — one producer each). |
| Website | `pages.yml` | fa1.dev: landing + web demo + `/extension/` + `/outlook/` slice. |
| Outlook add-in | `office-addin.yml` | Acceptance suite (manifest validation, dart2js taskpane, Node + Playwright e2e). The fa1.dev `/outlook` deploy itself rides the Website leg — `pages.yml` assembles the same add-in into the Pages artifact. |

Manual, version-by-version: `release-appstore.yml` (workflow_dispatch) submits the
version's latest processed TestFlight build straight to App Store review (iOS and/or
macOS). Pre-flight fails before any mutation — version must exist (create it via
`store-metadata.yml`), a processed build must exist, an already-submitted version is a
green no-op — and `confirm` must repeat `version` exactly. gh-2830: pass the build's
head `sha` to arm the publication gate (verdict green required, claim probed);
`force: true` is the owner override bypassing the claim probe but never the verdict
gate. Release-after-approval stays a manual ASC click
(`APP_STORE_AUTOMATIC_RELEASE` repo variable flips it).

`workflow_dispatch` input `legs` selects a single leg (`all` by default) —
the safe way to smoke one channel.

## PR-time size-budget projection (gh-2918)

The release size ratchet (`scripts/size_manifest.py check` vs the committed
`scripts/size_budget/*.tsv` floors) runs on the real artifacts in
`build-macos.yml` (mac zip), `build-mobile.yml` (IPA) and the
`fa-extension.zip` legs. The pre-merge net is ci.yml's
`app-size-projection` leg (path-triggered, quality-gate platform class):
`scripts/size_project_pr.py` projects each macOS/iOS floor from the PR's
changed declared assets and gates the projection with the real gate —
pure math, no build. Full semantics + the reseed protocol:
`docs/agents/quality-gates.md` § "Release size budgets and the PR-time
projection". The macOS compile proof stays the `build-macos` (debug) leg
(path-triggered on `app||shared`, blocking via quality-gate).

## Golden baseline self-healing on PRs

The `golden-regen` label arms the authoritative macOS golden check. The
`ci.yml` `golden-regen-arm` job adds it automatically to same-repo PRs whose
validated diff touches the app or shared classifier paths (a fork PR or a
missing `RELEASE_PAT` keeps the manual opt-in), so rendering drift is
repaired at PR time without a human. The arm is drift-driven, not one-shot:
it reads the informational macOS comparison's outcome for the validated
head, and whenever that comparison fails — on the first head or any later
push — it removes and re-adds the label, which re-runs
`golden-regen.yml` on exactly that head. `golden-regen.yml` uses the same
self-hosted `macos-m5` pool, Flutter 3.50.4, bundled fonts, and `TZ=UTC`
contract for both verification and capture:

- It first runs `flutter test test/goldens` against the committed baselines.
  A green comparison ends the run with no artifact and no commit.
- A red comparison continues into `--update-goldens` and uploads the existing
  `goldens-macos-350` artifact. For a same-repo PR, the follow-up job then
  replaces only `flutter_app/test/goldens/goldens/` and pushes any changed
  baselines to the PR head branch as `ai.teammate`, with
  `chore(goldens): re-capture macOS baselines [golden-regen]`.
- If the re-capture comes back byte-identical (the committed baselines fail
  verify but reproduce themselves), nothing is committed; the run emits a
  `::warning::` and uploads the comparison failure diffs as the
  `golden-failure-diffs` artifact so the non-determinism stays visible.
- The commit job never targets `main`, never force-pushes, and never pushes to
  fork PRs. A head whose commit message contains `[golden-regen]` skips the
  regen path, preventing a capture/commit loop. To re-capture on such a head,
  push a new commit first, then remove and re-add the label (a green
  comparison on an already-armed head fires no second `labeled` event — only
  a failed comparison makes automation re-add the label, and a re-arm on a
  `[golden-regen]` head is skipped by the loop guard rather than looping).
  The push uses the established `RELEASE_PAT` pattern rather than
  `GITHUB_TOKEN`, so every other PR workflow still runs on the new head; the
  commit deliberately has no `[skip ci]`.

No Linux leg compares these macOS-rendered baselines. The legacy `ci.yml`
comparison is non-blocking informational diagnostics only (its failure diffs
remain available as artifacts); `golden-regen.yml` owns verification and
healing. Developers still run and inspect goldens locally exactly as described
in `docs/agents/golden-tests.md`, and should review the auto-committed PNG diff
before merge.

## Versioning

The scheme (gh-1522): the git TAG is the single source of truth —
`scripts/auto_release.sh` cuts an annotated tag (latest tag + 1) directly
on `origin/main` plus the GitHub Release, authenticated as the fa-release-bot
GitHub App (gh-1172 — its token triggers the tag-scoped jobs, which
`GITHUB_TOKEN` pushes never do). ZERO commits land on main: the retired
flow pushed a 4-file `chore(release):` bot commit (`pubspec.yaml`,
`CHANGELOG.md`, `flutter_app/pubspec.{yaml,lock}`) per release — noisy
history, a direct-to-main bot path, CHANGELOG growth toward the pub.dev
256 KiB cap (gh-1452) and pubspec.lock churn invalidating
`--enforce-lockfile` (gh-1265). Both pubspecs now carry the FIXED
`0.0.0-dev` placeholder (a hand-bump fails the Static
`Version placeholder guard` — it would desync the tag↔staged-file
invariant), and CI stamps the real version at every edge:

- **pub.dev** — the `publish` job stages the package
  (`scripts/stage_publish_package.sh /tmp/publish-stage "${GITHUB_REF_NAME#v}"`)
  and the stage-time stamper (`scripts/stamp_staged_release.sh`) writes the
  tag version into the staged pubspec, guards staged == tag pre-upload, and
  PREPENDS the tag's generated changelog section to the staged CHANGELOG
  (the repo file is never mutated). Changelog curation is per-entry files
  (gh-2463): PRs add `changelog/entries/<issue-or-pr>-<slug>.md` (YAML
  frontmatter + 1–3 user-facing bullets) — never the shared/generated
  CHANGELOG.md; `scripts/release_notes.sh` picks curated `## <version>`
  section → `changelog/entries/` aggregate (`scripts/gen_changelog.dart`)
  → legacy curated `## Unreleased` body → conventional commits since the
  previous tag. The pub.dev 262144-byte changelog cap is
  enforced on the STAGED file (oldest staged sections trim), so it can
  never block a release again — the publish job's repo-file check is
  ADVISORY (`::warning::` pointing at `CHANGELOG_ARCHIVE.md`), never a
  hard gate (gh-1522 rework, PR #1526).
- **App builds** — `build-mobile.yml` / `build-macos.yml` derive
  `latest tag + 1` and pass it via `--build-name`/`--build-number`
  (BUILD_NUMBER = run number); the fastlane `store_pubspec_version` helper
  prefers the derived `BUILD_NAME` env.
- **Local / CLI** — `install_local.sh` stamps `version.txt` from
  `git describe --tags`; `fa --version` reads the stamped `version.txt`
  first, the placeholder pubspec second (a plain `dart run` shows
  `0.0.0-dev` — self-explanatory).

Manual `workflow_dispatch` runs are input-gated: `releaseDryRun: true`
exercises the whole pipeline without the tag push (AC1), and
`releaseDispatch: true` on `refs/heads/main` is the real release — bare
validation dispatches (the SM's per-PR `gh workflow run ci.yml --ref
<branch>`) arm nothing. Since gh-1537 retired the post-merge main CI run,
ci.yml has no main-push trigger at all: merging to main fires NO CI and
cuts NO tag — the release job arms on the 2h coalesce schedule (≤1 release
per 2h, catching up merged commits) and on `releaseDispatch` only. The
release checklist is: wait for a schedule tick (or fire `releaseDispatch`)
→ watch the ci.yml `release` job cut the tag → watch
the tag-scoped `publish`/`binaries` jobs. The daily:

- lets `build-mobile.yml` / `build-macos.yml` derive their version
  themselves (`latest tag + 1` at the child's own dispatch moment). A tag
  pinned once in the orchestrator would race `auto_release.sh` — the daily
  could attach assets to a tag minted at a different commit than the built
  code. Self-derivation keeps tag and code consistent; the two children
  derive within minutes of each other and converge on the same tag
  (`gh release create` attaches to an existing tag rather than moving it);
- **never lets a leg REST-mint a missing release tag** (gh-2026): a
  `gh release create vX --draft` on a tag that does not exist yet mints a
  lightweight API tag with NO push event, so the ci.yml tag train never
  fires and the draft is stranded (the v0.1.408 silent class, issue #597 —
  recurred as v1.0.663 / v1.0.665, whose minted pushes also rode
  actions/checkout's persisted GITHUB_TOKEN extraheader). Both
  `scripts/release_attach_or_create.sh` and `scripts/release_lazy_draft.sh`
  probe `git ls-remote --exit-code` first and, when the ref is definitely
  missing, mint through `scripts/release_tag_mint.sh`: an annotated tag
  pushed via token-URL with the PAT the job already carries
  (`GH_TOKEN=RELEASE_PAT` on the dispatch-time call sites), the persisted
  extraheader stripped, and the train start verified with
  `gh run list --branch <tag>` BEFORE any draft is created — a mint whose
  train does not start fails the leg loudly instead of stranding a draft
  for the sweeper. The probe authenticates with the RELEASE_PAT (`gh`
  prefers `GH_TOKEN`), so the PAT itself needs `actions: read`; the job
  tokens carry the grant too (uniformly on every mint-reachable job) as
  defense-in-depth in case the probe is ever switched to the job token,
  and a failing probe is reported as its own error — never read as "no
  train". The gh-2842 RED-train recovery reruns the failed push run with
  the ambient PAT first; a rerun needs `actions: write`, so a rejection
  falls back to the call site's `GITHUB_TOKEN` where that token can
  actually rerun — build-mobile's release step (workflow-level
  `actions: write`, build-mobile.yml `permissions:`); an API rerun is
  not a push, so the gh-1172 suppression does not apply. The
  build-windows/build-macos mint steps run under `contents: read`
  workflows, so their job token cannot rerun: there a PAT without
  Actions:write degrades to the unchanged refusal that NAMES the missing
  grant — a read-only PAT never produces a second tag. The mint tolerates the raced-mint push (a sibling leg landing
  the same tag first — the 2-arch `build-macos-cli` matrix plus
  `build-extension` race the same fresh tag) by re-probing the ref, and
  rolls an untrained tag back before failing so the prescribed re-run
  re-mints instead of stranding the draft. Identity note (vs the AGENTS.md
  gh-1402 invariant that release-path automation uses the fa-release-bot
  App token): leg-time tag mints keep the pre-existing
  `release_attach_or_create.sh` RELEASE_PAT pattern because the PAT is
  what the dispatch-time call sites already hold, an App token would work
  identically (it also fires workflow runs), and swapping the credential
  is a follow-up not owned by the gh-2026 fix; until then, leg-time tag
  mints are a documented exception to gh-1402's release-tags scope, which
  continues to govern release-path file commits;
- never publishes to pub.dev itself (see the pub.dev row above) — pub.dev
  movement stays 100% in the auto_release → ci.yml tag job path, with the
  daily as verifier and rerun-recovery;
- keeps NO daily-side wedge alarm for a tag that never publishes (#1368):
  a freshly cut tag reads `release-in-flight` ⏭️ in the daily for as long
  as its outcome is unobservable (young tag inside the grace window, run
  queued past the terminal-wait budget). The version under test is the
  LATEST REMOTE TAG (`git ls-remote`), never a file read. The remaining
  tripwires for a genuinely stuck release: the plan job's
  release-unresolved re-arm (every daily re-verifies while pub.dev is
  behind the latest tag), and the tag-run selector in
  `scripts/verify_pubdev_release.sh`, which alarms `only non-push run(s)`
  once a tag exists but only non-push runs registered.

**Change baseline**: legs run only when `main` moved since the last green
daily **that ran all legs** (schedule runs, or `legs=all` dispatches). A
single-leg green dispatch never advances the baseline, so a partial smoke
can't make the next scheduled run skip the legs it never exercised.
One exception (gh-1192, reworked gh-1522): a release-in-flight pubdev leg
exits 0, so that green daily becomes the baseline — the plan gate
(`scripts/daily_plan.sh`) therefore still forces the legs while the
LATEST TAG's version is not yet served by pub.dev, keeping the
re-verification and the failed-run recovery alive on a quiet main. A
failing `plan` job
(not just legs) files its own
`[daily-publish] plan leg failed` issue — nothing escapes the loop.

## Self-healing issues

On a failing (or timed-out) leg the `report` job files an issue:

- title `[daily-publish] <leg> leg failed`, label `bug` + `daily-publish` +
  `needs-triage`, UNASSIGNED (see the confirmation gate below);
- body: daily run link, leg run link, failing job/step names, the last ~50
  lines of the failed step's log;
- **whole-run cancellation (gh-3223)**: when EVERY wired leg is `cancelled`
  and the plan did not fail, the report files NOTHING — ⏹ rows, a
  `::notice`, exit 0. The run conclusion is already `cancelled` and the
  next daily re-runs the legs (incident 53260765343: a run killed ~12 s in
  fanned out into 7 issues in a minute).
- **one issue per run (gh-3223)**: when ≥2 entries (legs and/or plan) fail
  in the same run, they consolidate into ONE issue titled
  `[daily-publish] run <id>: N legs failed` with per-leg digest sections.
  Signature dedup (below) and per-leg title dedup resolve FIRST: an entry
  whose root cause is already tracked comments there and is excluded from
  the consolidation. Split a consolidated issue into per-leg issues only
  after triage confirms distinct roots; consolidated issues are never
  auto-assigned.
- **dedup**: an open issue with the same signature gets a comment instead
  of a duplicate;
- **auto-close**: when the leg goes green in a later daily run, the open
  issue is closed with a comment.
- **same-run cross-link (gh-2359 AC3)**: when a NEW issue is filed, open
  issues already carrying this run's URL get a `same run as #X — roots
  may be shared` comment on the fresh filing — one failing run can file
  several issues (leg failure + sweep finding) whose error signatures
  never match but whose root is shared (the #2336/#2337 pair, run
  44680178688).

### Confirmation gate (gh-3223)

No auto-filer hands a fresh issue to the factory. Every filing (daily
report, draft sweeper, ci-red-report, coverage gardener, nightly tracker)
is created **UNASSIGNED** with the `needs-triage` label; `ai-teammate` is
added only through `scripts/issue_assign_if_confirmed.sh`, when:

- the failure is **confirmed by a second red run** — a later run whose
  normalized error signature (`<!-- daily-publish-sig: ... -->`) matches
  the open issue comments there (`--reason confirm`), or
- a single-run signal is **deterministic and non-empty** and matches no
  open issue on a run that was not cancelled (`--reason create`): a
  ci-red code-defect scope marker, the nightly failing-job list, the
  coverage gardener's measured number, the sweep's swept-draft list — or
- an **owner decides**: the `triage:confirmed` label (`--reason
  triage-label`).

A `cancelled`/no-verdict run NEVER produces an assignee (whole-run
cancellations file nothing at all; a cancelled entry inside a mixed run
never carries the signature that assigns). The gate is idempotent — an
already-assigned issue is a no-op — and best-effort: a gate failure
(non-assignable login, API hiccup) warns and leaves the issue unassigned
for triage instead of reddening the filer. Triage ownership: cancelled /
no-verdict / consolidated filings are HUMAN triage (split, confirm with
`triage:confirmed`, or close); the machine loop never picks them up.

## Duplicate-fix prevention guard (gh-2359)

No two fixes for the same root may run in parallel:

- **AC1** — `.github/workflows/fix-in-flight.yml` reacts to
  `pull_request` opened/reopened/closed and stamps the linked issue
  (label `fix-in-flight` + comment naming PR+branch) via
  `scripts/fix_in_flight_marker.sh`; the marker clears when the PR
  closes (merged or not). ANY author stamps: a human fix PR is as
  blocking as a machine one. Linkage = the `ai/gh-<n>` branch convention
  and/or the `Fixes/Closes/Resolves #n` body keyword the merge train
  links on.
- **AC2** — the ai-teammate gate's fresh-dev handoff runs
  `scripts/teammate_picker.sh`: an issue with an OPEN referencing PR is
  skipped (empty leg → the loop does not start a dev leg), from ANY
  author. Lookup failures fail closed (skip + warn) — a duplicate fix is
  worse than a delayed one.
- **AC4** — the signature dedupe above is untouched: a matching
  signature still comments on the open root-cause issue instead of
  filing, and no run-link machinery fires on that path.

Each run also writes a single job-summary table (leg → version → status →
links) and exits red itself when any leg failed.

## Release hygiene (issue #282)

No orphan drafts, one naming scheme, a truthful `Latest`, useful notes:

- **Draft lifecycle invariant** — every workflow step that creates a
  release draft (`gh release create <tag> <assets…>` uploads assets
  through a *draft* first and only publishes afterwards) is paired with a
  `Draft lifecycle guard` step in the same job:
  `if: always() && job.status != 'success'` + `scripts/release_draft_guard.sh`
  — a failed **or cancelled** run deletes its orphaned draft instead of
  leaving it to rot. The delete is **ownership-scoped** (review of #294):
  the guard only deletes a draft whose body carries this very run+job's
  `<!-- release-draft-owner: run/<id>/job/<job> -->` marker — daily-publish
  runs the mobile and macOS legs concurrently on the same derived tag, and
  a failed leg's guard must never destroy the sibling leg's mid-upload
  draft (foreign or unmarked drafts are left to the sweeper). Pinned by
  `test/release_hygiene_test.dart` (a job with an asset-carrying create
  and no guard fails CI).
- **Train-level draft lifecycle guard** (gh-2230) — the per-job guards
  above fire only on their own job's failure, but since the gh-1801
  rework the staged draft's publish owner is the TAG TRAIN (ci.yml's
  `release-provenance`, the sole publish point). A train that dies
  upstream of the publish point (core tests → quality-gate red → binaries
  skipped → provenance skipped) used to orphan the staged draft until the
  24h sweeper reclaimed it and filed the recurring sweep issue. ci.yml now
  carries a `train-draft-guard` job (`needs: release-provenance`,
  `if: always()` on tag-push/release events) running
  `scripts/release_train_draft_guard.sh` with the publish point's settled
  result exported. It deletes ONLY when that result is `skipped` (the
  publish point is unreachable — `rerun --failed` never resurrects skipped
  jobs): drafts for the trained tag whose well-formed ownership marker
  names a COMPLETED run go away (a superseded failed train is never rerun,
  so nobody else would ever publish them; the git tag is untouched). A
  FAILED or CANCELLED provenance is rerunnable, so the staged draft stays
  as the `rerun --failed` recovery vessel (gh-1899 convention). Fail-safe
  keeps — in-flight owner runs (a concurrent creator leg may be
  mid-upload), unmarked/human drafts (E1), any owner-status lookup failure
  (never delete blind), and an unexported result; the sweeper remains the
  backstop. Grants `contents: write` + `actions: read`, same
  stub-enforced model as the sweep-drafts job.
- **Attach-or-create** — the draft-capable creates of build-macos.yml /
  build-mobile.yml live in `scripts/release_attach_or_create.sh`, which is
  idempotent under the view→create race (#282 E3): a create that loses to
  a concurrent winner uploads into the winner's release instead of
  failing (a failing create would fire the guard against the winner's
  in-flight draft), and the create stamps the ownership marker the guard
  verifies.
- **Twin-draft self-dedupe** (gh-2372) — the view→create race above is
  NOT benign for drafts: GitHub does not enforce one release per tag for
  DRAFT objects, so two sibling legs of one run racing the window
  (production: the same second — v1.0.760's build-macos-cli twin vs its
  published build-extension sibling; v1.0.763's build-extension twin)
  BOTH create successfully. The train publishes exactly one; the twin
  rots 24h+ and re-files the recurring sweep issue with the misleading
  "a `gh release create` step died" prose (nothing died — every creating
  job succeeded, and `release_draft_dedupe.sh` matches only the TRAIN's
  own-run twins, so child-run twins were invisible to every guard). After
  a successful draft create, `release_lazy_draft.sh` and
  `release_attach_or_create.sh` now run
  `scripts/release_draft_twin_dedupe.sh <tag>`: when an OLDER (lower id =
  first-created) same-tag release exists that is published or
  pipeline-created (well-formed marker / Bot author / machine account),
  every draft carrying THIS job's exact ownership marker is deleted by id
  and the caller attaches into the winner by tag — on the
  `release_attach_or_create.sh` path the create CARRIED the assets, so a
  lost election falls through to the E3 attach block in the SAME run (a
  body-marker probe tells our surviving draft from the winner; the
  winner path re-uploads nothing), while `release_lazy_draft.sh`'s loser
  is asset-free and the train's attach steps upload by tag — the
  deterministic election makes the gh-1801 tolerance contract ("the
  loser uploads into the winner's release") actually true. Human
  (unmarked) drafts never win
  and are never touched (E1); the script is best-effort (warn + green —
  the sweeper is the backstop) except for a malformed identity, which
  fails loud like the marker-stamping scripts. Pinned by
  `test/release_draft_twin_dedupe_test.dart`.
- **Twin-dedupe roster sampling** (gh-2746) — the dedupe's winner
  election needs a roster that actually shows the twins: the immediate
  post-create listing is NOT read-after-write fresh (v1.0.871: three
  same-second sibling creates of one run all survived because every
  job's single sample missed the siblings — and gh-2432's landed-500
  ghosts can stay invisible past the retry boundary). The dedupe now
  samples the roster up to `RELEASE_TWIN_DEDUPE_TRIES` (default 3; a
  value below 2 is clamped up to the two-sample floor, with a warning)
  listings, `RELEASE_TWIN_DEDUPE_SLEEP` (default 2s) apart, until it
  shows the job's OWN marker draft AND two samples were taken, and
  judges `mine` + winner on the UNION of the samples; a roster that
  never shows the own create is stale — keep everything, warn loud
  (deleting off a roster that cannot see our create is never safe). The
  failure-boundary exits that previously skipped the dedupe now run it
  too: `release_lazy_draft.sh`'s race-loss exit (a FAILED create that
  landed — several same-marker ghosts) and the E3 lost-create path of
  `release_attach_or_create.sh` (before `upload_all`, so assets never
  bury in a doomed ghost).
- **Daily sweeper** — the `sweep-drafts` job in `daily-publish.yml` runs
  `scripts/sweep_stale_drafts.sh` on **every** daily invocation (leg
  results and change-gating never gate hygiene): drafts older than 24h
  are deleted when the PIPELINE created them — a Bot author / `*[bot]`
  login, or the body carries a well-formed
  `release-draft-owner: run/<id>/job/<job>` marker (the drafts
  are created with the owner's RELEASE_PAT, so the API author is a human
  and the marker is the only ownership proof — gh-2008; the bucket rule
  keys on the exact stamped shape, so prose merely mentioning the
  substring or a malformed marker stays human — review thread
  PRRT_kwDOTXdlLc6yOzIh; id-based API
  delete, tag and git history untouched — draft assets are unpublished by
  definition, E2), human drafts (no marker) are listed but kept (E1),
  fresh (<24h) drafts are left for their in-flight run — EXCEPT the
  gh-2318 early reclaim: a fresh draft whose well-formed marker names a
  COMPLETED run is deleted immediately when no ci.yml push train on the
  tag is queued/in-flight and the tag's newest concluded ci.yml push train
  failed with release-provenance SKIPPED (the publish point is unreachable
  — `rerun --failed` cannot resurrect skipped jobs, so nobody will ever
  publish it; the same criterion as the gh-2230 train-draft-guard, which
  only sees drafts visible at train end). A rerunnable (FAILED) provenance
  keeps the draft as the `rerun --failed` recovery vessel (gh-1899) until
  it goes stale, where the gh-250 vessel lifecycle reclaims it as hygiene
  (below); an in-flight owner run, ANY queued/in-flight tag train
  (even with an older failed train), and any lookup failure keep too
  (never delete blind). The job grants
  `actions: read` — unmarked swept drafts name their creating run via
  `gh run list`, which 403s without it; marker drafts name the marker's
  run id directly. Anything
  stale files **one** deduplicated `release-hygiene` issue (comment on the
  open one, auto-close on a clean sweep — same convention as the leg
  issues) naming each swept draft and its creating run, so a recurring
  stuck draft points at its broken step. The test stub enforces the
  workflow-declared token permissions, so a dropped grant fails CI instead
  of silently degrading the issue to "no run on ref".
- **Orphaned twin lifecycle** (gh-2372) — a MARKED draft whose tag
  already carries a PUBLISHED release is a proven twin orphan (nothing
  can publish or attach into it — uploads resolve the published object by
  tag; MARKED means the well-formed `run/<id>/job/<name>` marker — a body
  that merely mentions `release-draft-owner: run/<digits>/` without the
  `/job/` segment is prose, not ownership, and stays in its buckets, E1).
  The sweeper reclaims such drafts IMMEDIATELY, fresh or stale, as
  routine hygiene (gh-236 convention: own issue section + summary
  counter, never a finding, the clean-sweep auto-close names them) so a
  residual twin can never re-file the recurring sweep issue; unmarked
  author-bot drafts on a published tag keep the bot-bucket finding (no
  marker → no ownership proof). Pinned by
  `test/release_fresh_twin_reclaim_test.dart`.
- **Recovery-vessel lifecycle** (gh-250) — the gh-2230 train-draft-guard
  and the gh-2318 fresh reclaim both deliberately KEEP a failed train's
  staged draft when its release-provenance is rerunnable (FAILED/CANCELLED
  — the `rerun --failed` recovery vessel, gh-1899), and a superseded
  failed train is never rerun (`verify_pubdev_release.sh` heals the LATEST
  tag only), so the 24h sweep IS that vessel's designed expiry, not a rot
  event. The sweeper therefore reclaims a STALE well-formed-marker draft
  whose owner run completed, whose tag has NO queued/in-flight ci.yml push
  train, and whose newest concluded train's release-provenance conclusion
  is diagnosable (`skipped` = unreachable, `failure`/`cancelled` =
  rerunnable-but-never-recovered) as routine hygiene (gh-236/gh-2372
  convention: own issue section + summary counter, train named on the
  entry per gh-2105, never a finding — a designed expiry must not re-file
  the recurring sweep issue, which auto-closes when only this traffic
  remains; if the tag should still ship, re-mint the release — a rerun
  cannot rebuild the staged draft once reclaimed). Fail-safe keeps mirror
  the train guard: a queued/in-flight train on the tag keeps the stale
  draft (a rerun --failed may be actively using the vessel — the next
  sweep re-examines it), and unmarked drafts, an in-flight owner run, an
  undiagnosable publish point (provenance job absent from the failed
  train's jobs, or its conclusion outside the diagnosable set — e.g.
  `success`: the publish point ran and a staged draft still rotted, an
  anomaly), or any lookup failure keep the existing bot-bucket
  finding semantics — the deletion point is unchanged from the old bot
  bucket, only the accounting is. Pinned by
  `test/release_stale_draft_reclaim_test.dart` (gh-250 group).
- **Artefact-cache lifecycle** (gh-236) — the machine loop writes every fa
  leg's session/output snapshots into a per-ticket DRAFT release
  `ai-gh-<n>` / `ai-pr-<n>` (dmtools-agents factory: `timerAutoCommitAndSave.js`
  → `releaseArtefacts.uploadRawFile` → `github_get_or_create_draft_release`,
  tag template `ai-{ticketKey}`), authored by ai-teammate with its own
  token — marker-less, no Actions run owns it. Those drafts are caches by
  design (never published), so the sweeper manages them by lifecycle, not
  as release failures: a machine-account draft whose tag matches
  `ai-(gh|pr)-<digits>` is **reclaimed immediately — any age — once its
  ticket entity is `closed`** (issues REST API serves PRs too; a closed
  cycle never resumes — a reopened ticket starts a fresh session, and the
  pack's restore is non-fatal, recreating the cache on "first run"), kept
  while the ticket is open and the draft is fresh (an in-flight leg may be
  writing snapshots), swept by the existing 24h backstop when the ticket
  stays open (parked leg), and kept on any ticket-state lookup failure
  (never delete blind) — only the 24h backstop then applies. The class is
  excluded from the sweep-issue finding
  counters — reclaiming a lifecycle-managed cache is routine hygiene, so
  the recurring sweep issue (gh-2287 → gh-2318 → gh-236) finally
  auto-closes when only cache traffic remains. Human-authored `ai-*`
  drafts stay E1-protected (listed, kept), and machine-authored
  non-matching drafts (e.g. a machine-authored `vX.Y.Z` train draft) stay
  bot-bucket findings. Pinned by `test/release_artifact_draft_lifecycle_test.dart`.
- **Naming** — titles are the bare `vX.Y.Z` tag everywhere (matches the
  tag, matches pub.dev). No `Fa ` prefixes, no untitled creates; both are
  lint-failed by `test/release_hygiene_test.dart`. Pre-existing published
  titles (e.g. `Fa v0.1.362`) are deliberately not rewritten — backfill
  is opt-in per release.
- **Latest** — every publish path passes `--latest` explicitly (and
  re-asserts it via `gh release edit --latest` when attaching to a
  release another path created first). Guards and the sweeper only ever
  delete — a failed run can never capture the badge.
- **Notes** — `scripts/release_notes.sh` renders the curated CHANGELOG.md
  `## <version>` section when one exists, else the `changelog/entries/`
  aggregate (gh-2463: pending per-entry files via
  `scripts/gen_changelog.dart`; a broken entry fails loud instead of
  silently shipping notes missing that change), else the legacy curated
  `## Unreleased` body (gh-1522: the release folds Unreleased into the
  tag's section at stage time, never in-repo), else conventional commits
  since the previous tag grouped Features/Fixes/Maintenance (capped at
  50 + "…and N more"), with a clean "No changes" body for re-tags. The literal
  `Release vX.Y.Z` filler bodies are gone.

One-time cleanup (this card): the 3-week-old draft `v0.1.190` that sat
above `Latest` was already gone by the time this landed (`gh release
delete v0.1.190` → *release not found*, `gh api releases` → zero drafts);
the delete was executed and verified on 2026-09-14. The guards + sweeper
are what keep it that way.

## Pausing

```sh
gh workflow disable daily-publish.yml -R IstiN/flutter_agent_harness
```

`enable` to resume. (Deleting the `schedule:` block from the workflow works
too.) Legs can also be paused per channel by not passing them — scheduled
runs always run all legs.

## Testing the failure path

`workflow_dispatch` input `inject_failure` fails one leg synthetically
**before anything is dispatched** — it exercises the issue-filing, dedup
and auto-close cycle with zero publish side effects:

1. dispatch `legs=pubdev force=true inject_failure=pubdev` → red, issue
   filed **whose digest quotes the injected `::error::` line** (the report
   job's `Verify injected-failure excerpt (TEST)` step fails the run if the
   excerpt regressed to the old "no failed-step log available" shrug);
2. dispatch the same again → the existing issue gets a comment (no
   duplicate);
3. dispatch `legs=pubdev force=true` (no inject) → green up-to-date check,
   issue auto-closed.

Digests are signal-first: the report greps the failed job's log for error
lines (`::error::`, `Message from server`, `error:`, `FAIL`, exit-code) and
quotes the first matches with context, falling back to the raw tail only
when nothing matches. A cancelled leg job gets a dedicated section (which
job was in flight, its `timeout-minutes` ceiling, elapsed-vs-ceiling)
resolved from the jobs API and the workflow file. Before filing, the
normalized error signature is searched against open issues' bodies/comments
— a match (e.g. a symptom of the #1452 CHANGELOG > 256 KiB root cause)
gets a comment on that issue instead of a daily symptom duplicate.

## Secrets

No new secrets. The orchestrator never publishes anywhere itself — each
child workflow uses its own secrets/OIDC (`id-token: write` lives only in
the tag-triggered ci.yml publish job). The daily needs `github.token` with
`actions`/`issues` write (dispatch + rerun + issue filing). Failed-step
log excerpts are taken verbatim from the child run's log — the child
workflows never echo secret values.
