# Commits and releases

> Moved verbatim from `AGENTS.md` (gh-2181 — the slim-AGENTS.md card). Canonical reference; the slim AGENTS.md carries the one-line summary and points here.

## Commits and releases

- Commit identity: human/AI contributors commit as `ai.teammate
  <agent.ai.native@gmail.com>` (history was rewritten to it — set
  `git config user.name ai.teammate` + `git config user.email
  agent.ai.native@gmail.com` repo-locally). Release TAGS from
  `scripts/auto_release.sh` are authored `fa-release-bot[bot]
  <fa-release-bot[bot]@users.noreply.github.com>` — the gh-1172 App pushes
  the annotated tag, so the App identity is what auditability hangs on.
  gh-1402 rule: ANY automation that commits/pushes release-path changes
  (store metadata fixes, release tags/releases) MUST use the fa-release-bot
  GitHub App token — never a PAT, never the default `GITHUB_TOKEN`
  (main's required status checks reject both, #1098).
- Commit subjects: `type(scope): ...` (`feat:`, `fix:`, `fix(example):`,
  `ci:`, `test(providers):`, `refactor(prompts):`).
- Every push to `main` cuts an annotated TAG (`scripts/auto_release.sh`
  via `ci.yml`) — ZERO commits land on main (gh-1522: the retired flow
  pushed a 4-file `chore(release):` bot commit per release). gh-1801: NO
  GitHub Release is created at tag-cut time (an asset-less create
  published an empty `latest` that broke `fa update`): the tag-run
  `binaries` job creates the release DRAFT-first via
  `scripts/release_lazy_draft.sh` (curated CHANGELOG notes via
  `release_notes.sh` + a `release-draft-owner` marker), every leg attaches
  into it, and `release-provenance` publishes + flags `latest` ONLY after
  the signed SHA256SUMS(.sig) is attached — `latest` never points at a
  release that cannot serve `fa update`. The git TAG is the single source
  of truth for versions:
  both pubspecs carry the FIXED `0.0.0-dev` placeholder (a hand-bump fails
  the Static `Version placeholder guard`), `pubspec.lock` never churns, and
  CI stamps the version at the edges: the `publish` job stamps the STAGED
  publish tree (pubspec version + generated changelog section prepend via
  `scripts/stamp_staged_release.sh`, staged version == tag guarded
  pre-upload), store/mobile builds stamp `--build-name/--build-number` from
  the derived tag version, `install_local.sh` stamps `version.txt` from
  `git describe`. Changelog curation is per-entry files (gh-2463): PRs add
  their OWN `changelog/entries/<issue-or-pr>-<slug>.md` — never the shared
  file; the release folds the pending entries into the tag's section AT
  STAGE TIME (`scripts/release_notes.sh` preference order: curated
  `## <version>` section → `changelog/entries/` aggregate via
  `scripts/gen_changelog.dart` → legacy curated `## Unreleased` body →
  conventional commits since the previous tag). The release PAGE body
  (never the changelog itself) is
  bounded under GitHub's hard 125,000-character release-body cap by
  `scripts/release_notes_cap.sh` at the two release-body writers
  (`release_lazy_draft.sh` + `release_attach_or_create.sh`) — gh-2337:
  the v1.0.756 curated Unreleased body (131k) HTTP-422'd the draft
  create in three attach legs. This is the durable fix for the
  release-body-422 reports (issues #2238, #2242): the v1.0.740–v1.0.750
  GH-release drift was the same root, ridden out with manual
  trimmed-body draft creates (#2238's "Workaround applied" v1.0.740
  rescue; the #2242 ledger) while the uncapped curated `## Unreleased`
  window kept growing by ordinary curation — 126.5k chars at v1.0.740 →
  131k by v1.0.756 — re-crossing the API cap until the cap helper
  landed (no CHANGELOG-tail archive was involved; the only tail
  archive ever is gh-1452, the pub.dev 256 KiB cap era). The version scheme is `1.0.<counter>` (gh-785: App Store
  Connect approved 1.0.0 and enforces a monotonic
  `CFBundleShortVersionString`, so the pre-promotion `0.1.<counter>`
  train can never upload again). Release checklist: push to main (or the
  `releaseDispatch` dispatch) → watch the ci.yml `release` job cut the tag
  → watch the tag-scoped `publish` + `binaries` + `release-provenance`
  jobs (the release publishes at the provenance step). `fa --version` reads
  the stamped `version.txt` first, the placeholder pubspec second.
- `packages/fa_llm` publishes per `fa_llm-v*` tag via
  `.github/workflows/publish-fa-llm.yml` (OIDC, no secrets). First
  publish of a NEW package is manual — pub.dev OIDC only uploads new
  versions of an existing package (issue #1511): owner runs
  `cd packages/fa_llm && dart pub publish` once, adds the OIDC publisher
  entry on pub.dev, then the workflow takes over. The workflow
  pre-flights the package-exists probe and exits 10 with the
  instructions on 404; see `packages/fa_llm/README.md` §Publishing.
- CLI binaries build per tag (`ci.yml` `binaries` job), attach to the
  GitHub Release (`fa-<os>-<arch>[.exe]`); `installer-smoke` verifies
  installers.
- App builds (`build-mobile.yml`, `build-macos.yml`, manual dispatch):
  Android AAB + iOS IPA on `[self-hosted, macOS, ARM64]`, macOS DMG/ZIP
  signed + notarized, TestFlight via `flutter_app/fastlane`. build-macos.yml
  also packages a NON-sandboxed Fa.app DMG/ZIP per arch
  (`fa-macos-nosandbox-<arch>-<version>.dmg`, #2132): hardened-runtime-only
  entitlements pinned in `flutter_app/macos/Runner/ReleaseNoSandbox.entitlements`
  (+ Debug twin, exactly {cs.allow-jit, network.client, network.server} —
  test-pinned) and wired as the `ReleaseNoSandbox` Xcode configuration;
  `build_macos_nosandbox.sh` prunes before its re-sign (sealed tree) and
  asserts the signed entitlement set; the DMG is notarized + stapled by the
  same signed-path-gated step shape as the sandboxed DMG and rides the
  release attach path with the other DMGs (excluded from the auto-update
  stable names — the sandboxed build stays the default update feed). The
  release leg also attaches stable-named copies of the no-sandbox DMGs
  (`fa-nosandbox-macos-<arch>.dmg`, byte-identical to the versioned twins;
  #2209) — the lowercase `fa-` prefix keeps them inside the signed
  SHA256SUMS aggregation (`sha256sum fa-*`), and fa1.dev's resolver
  (`site/dl.js`, `/dl/macos/`) prefers them for permanent direct links.
  Optional
  secrets: `APP_STORE_CONNECT_KEY_ID/_ISSUER_ID/_KEY_CONTENT`,
  `MACOS_INSTALLER_P12_BASE64/_PASSWORD/MACOS_INSTALLER_CERT_ID`,
  `GOOGLE_SERVICE_INFO_PLIST_BASE64`. Both workflows hard-gate the binary
  on wasm_run FFI exports (`xcrun dyld_info -exports` must list
  `_wire_compile_wasm` — Podfiles force-load + `-exported_symbol` +
  `STRIP_STYLE=non-global`, else white screen on TestFlight). Pods cached
  keyed by `Podfile.lock`. The gate proves FFI exports ONLY — a Dart boot
  crash before the first frame white-screens TestFlight with a green gate
  (issue #544: build 160, boot refactor created the platform env before
  `WidgetsFlutterBinding.ensureInitialized`); boot stage order is pinned by
  `flutter_app/test/boot/app_boot_test.dart`.
- macOS app set ON THE TAG TRAIN (gh-2718): the daily build-macos
  `release-macos` leg is the NEXT-TAG-DRAFT pre-stager (gh-2050) — its
  self-hosted fa-m5 leg serializes arm64 + x86_64 + notarization (~90 min)
  and attaches the 13-asset mac set (4 versioned DMGs, 4 versioned
  auto-update zips, `latest-mac.yml`, 4 stable-named copies) through the
  gh-2042 gate. That alone lost the publish race every day: the tag
  train's release-provenance published the same draft ~1 h in, the late
  attach hit a PUBLISHED release, and `RELEASE_GATE_PUBLISHED_SKIP=1`
  turned the gh-2042 refusal into a green skip that shipped nothing
  (Windows won daily only because hosted windows-latest finishes inside
  the window). The producer/consumer contract now: the tag train WAITS for
  the set before it signs + publishes — ci.yml `macos-app` probes the
  draft via `scripts/release_macos_app_assets.sh`, adopt-watches an
  in-flight build-macos run read-only (gh-1903) **only when that run
  derives THIS tag** (gh-2792: the derived tag is read from the run's
  `Derive version` job log; the daily pre-stager dispatches on main and
  derives latest-tag+1, so with overlapping trains a foreign producer
  stops blocking the dispatch immediately — never adopted, never
  cancelled) or dispatches
  one pinned to THIS tag (`-f version=<tag> -f create_release=true`, the
  gh-2637 windows-app precedent), bounded by the leg's timeout-minutes
  (360, gh-2792 sizing);
  release-provenance needs it for ORDERING so the pre-publish window covers
  the attach and `sha256sum fa-*` signs the DMGs with everything else (no
  signed-checksums drift, gh-2042 AC1 intact); `macos-app-gate` re-probes
  the PUBLISHED release and reds the train on a miss — never a green skip
  that ships nothing. The DMGs stay OUT of `release_required_assets.txt`
  (the flaky self-hosted runner must never hold the CLI/web/extension
  train hostage): a dead fa-m5 only DELAYS the train by the bounded budget
  and still publishes the CLI set, loud-red on the gate. The daily leg
  remains the pre-stager / emergency producer; the set contract is pinned
  by `scripts/release_macos_app_assets_selftest.sh`.
- Lockfile policy (gh-1296 NG1): EVERY lockfile is committed and enforced —
  one inventory list in `scripts/check_lockfiles.sh` (7 files:
  `flutter_app/pubspec.lock`, `ios/Podfile.lock`, `macos/Podfile.lock`,
  the vendored `flutter_inappwebview_macos` `Package.resolved`, both e2e
  `package-lock.json`s, and `vendor/wasm_run/native/Cargo.lock`); a listed
  lockfile that is missing/untracked/gitignored fails the Static gates, and
  pod-sync (flutter-analyze + nightly build legs, after `pub get`) fails
  when a native iOS/macOS plugin resolved by pubspec.lock has no pod in the
  platform's `Podfile.lock` (the gh-1274 class), or its pod is pinned at a
  stale version vs the resolved plugin podspec's `s.version` (the
  historical flutter_gemma 1.8.0-vs-1.11.3 skew; the podspec is the comparison target,
  not the pubspec version — vendored/beta pods legitimately differ from the
  Dart package version). The inventory also enforces the gh-1303 path-pin
  sync: `flutter_app/pubspec.lock` pins this repo as a path dependency, so
  its `flutter_agent_harness` pin must EXIST and equal the root
  `pubspec.yaml` version — a stale OR MISSING pin (e.g. a merge conflict
  resolved by dropping the entry) makes every
  `flutter pub get --enforce-lockfile` consumer red — the pins are
  `0.0.0-dev` on both sides and NEVER churn across releases (gh-1522: the
  tag is the version; the release flow mutates zero files), and the Static
  gate catches any other path to the drift at PR time. After ANY pubspec.yaml
  dependency change that adds/updates a darwin-native plugin: `cd
  flutter_app/ios && pod install --repo-update` and the same in `macos/`,
  commit both `Podfile.lock`s (CocoaPods runs fine on Linux for
  regeneration; the wasm_run `nm` step needs an llvm-nm shim + the
  XCFramework staged via `scripts/setup_vendor_ios.sh` or the upstream zip).
  Guard red exits are fixture-self-tested (`scripts/
  check_lockfiles_selftest.sh`, Static gates).
- TestFlight external distribution (issue #239): the `submit_only` lanes
  (driven by build-mobile.yml / build-macos.yml) distribute every build
  straight to the EXTERNAL group — REQUIRED repo variables
  `TESTFLIGHT_EXTERNAL_GROUP`, `BETA_REVIEW_CONTACT_EMAIL`,
  `BETA_REVIEW_CONTACT_PHONE`, `BETA_APP_FEEDBACK_EMAIL` (lanes fail loudly
  at start without them). Pilot must WAIT for processing (skipping the wait
  silently skips distribution); `verify_external_distribution!` asserts
  group membership bounded — beta-review-pending is a neutral notice, a
  build never reaching the group fails the leg (self-filed issue).
- Manual App Store review: `release-appstore.yml` (workflow_dispatch:
  `version` + `platforms` ios/macos/both + `confirm` repeating the version)
  runs the `submit_for_review` lanes — pure pre-flight in
  `flutter_app/fastlane/appstore_preflight.rb` (plain-ruby tested) fails
  BEFORE any mutation; already-submitted versions are a green no-op;
  release-after-approval stays a manual ASC click
  (`APP_STORE_AUTOMATIC_RELEASE` repo variable flips it, E5). Grep-guards:
  `test/store_automation_guard_test.dart`.
- App Store content pipeline (no binary): store screenshots are COMMITTED
  goldens from `flutter_app/test/goldens/store_screenshots_test.dart` (frame +
  inline en/ru copy in `store_marketing_frame.dart`) at
  `flutter_app/test/goldens/store/{en,ru}/{ios,ipad,mac}/` — regenerate with
  `flutter test test/goldens/store_screenshots_test.dart --update-goldens`,
  then open every PNG. Store copy lives in
  `flutter_app/fastlane/metadata/{ios,macos}/{en-US,ru-RU}/` (the lanes strip
  name.txt/subtitle.txt — App Info is not editable post-release); release
  notes come from the latest `## […]` section of
  `store_artefacts/metadata/{en,ru}/changelog.md`. Upload: `fastlane ios
  app_store` / `fastlane mac app_store` in `flutter_app` (env gates
  `IOS_DEPLOY_METADATA`/`IOS_DEPLOY_SCREENSHOTS`/`MACOS_DEPLOY_*`; ASC API key
  env secrets) or the `store-metadata.yml` workflow (`ios_content`/
  `macos_content` inputs: none/metadata_only/screenshots_only/all).
- Google Play listing pipeline (issue #289, no binary): the Play Console
  image rules are repo tests. Listing screenshots are the same story frames
  as COMMITTED GOLDENS straight into the supply tree
  (`fastlane/metadata/android/{en-US,ru-RU}/images/`): phone 1080×1920
  (exact 9:16, en+ru), 10-inch 1440×2560 (exact 9:16 — 1600×2560 is 10:16
  and Play rejects it; en only, ru falls back to phone shots), regenerated
  with `flutter test test/goldens/store_screenshots_test.dart
  --update-goldens` then `git checkout -- test/goldens/store` (the run also
  refreshes the App Store goldens on a non-canonical host — restore them);
  the feature graphic (1024×500) is a widget golden in
  `test/goldens/play_store_assets_test.dart`; the icon is the iOS master
  resized by `tool/generate_android_adaptive_icons.dart` (512×512, mirrored
  byte-identical to ru-RU). Sizes/aspects/file caps are enforced by
  `flutter_app/test/play_store_listing_guard_test.dart`. Listing texts
  (title ≤30, short_description ≤80, full_description) live in
  `fastlane/metadata/android/{en-US,ru-RU}/`. Upload: `fastlane android
  play_store` in `flutter_app` (env gates `PLAY_DEPLOY_METADATA`/
  `PLAY_DEPLOY_IMAGES`, `PLAY_VALIDATE_ONLY=1` dry-run; Play service-account
  secret `PLAY_STORE_SERVICE_ACCOUNT_JSON`) or the `store-metadata.yml`
  android leg (`android_content`: none/metadata_only/images_only/all). Images
  never ride supply (it only APPENDS uploads — issue #947): the `play_store`
  lane pushes them through `play_listing_sync.rb`, which replaces the whole
  image set per locale + device type (dropped sets are cleared) and verifies
  the committed goldens against `edits.images.list`. The daily
  `daily-publish.yml` play leg dispatches `build-mobile.yml` with
  `android_content=all`, so every release train redeploys the listing.


## Changelog entries (gh-2463 — per-change files, no shared file)

- ONE Markdown file per change: `changelog/entries/<issue-or-pr>-<slug>.md`
  (numeric prefix = the sort + rework-dedupe key; slug lowercase-hyphen).
  Parallel PRs never touch a shared file, so changelog merge conflicts are
  structurally impossible.
- Entry format — YAML frontmatter + 1–3 user-facing bullet lines:

  ```
  ---
  type: feat|fix|perf|docs|ci|other   # required; `other` is the fallback
  scope: <short scope, optional>
  issue: <issue or PR number, optional>
  ---

  - the user-facing change in 1–3 lines (rides the release notes verbatim)
  ```

- Aggregation: `dart scripts/gen_changelog.dart` — `--stdout` prints the
  pending aggregate (flat bullets, entry order — the same shape the old
  curated `## Unreleased` body had), `--group-by-type` groups under type
  headings, `--validate` is the CI lint, `--write-changelog` regenerates
  the thin CHANGELOG.md index (preamble + `## Unreleased` + archive
  index). Entries sharing an `issue:` are rework duplicates: the LAST file
  wins, the loser is dropped from the notes (reported on stderr).
- Release time: `scripts/release_notes.sh` aggregates the pending entries
  into the release body; `stamp_staged_release.sh` folds them into the
  tag's `## <version>` section in the STAGED package (gh-1522 — the repo
  files are never mutated by a release). Pending entries keep
  accumulating under `## Unreleased` until the tag cuts, exactly like the
  old curated window — but per-file now, so housekeeping (moving your OWN
  consumed entry into `changelog/archive/`) is a conflict-free one-file PR.
- CHANGELOG.md is a GENERATED index: `--write-changelog` writes it at
  RELEASE TIME only. NEVER run `--write-changelog` or stage `CHANGELOG.md`
  on a PR branch — add `changelog/entries/<issue-or-pr>-<slug>.md` only.
  The CI changelog entries guard (`scripts/check_changelog_entry.py`,
  ci.yml `static` job) requires every PR to add an entry file (or carry
  the `no-changelog` label — pure meta/CI/test changes) and HARD-BANS
  touching `CHANGELOG.md` on ordinary PRs (gh-2894: it aggregates the
  union of `changelog/entries/*`, so any committed copy goes stale after
  every sibling merge — fix hint: `git checkout origin/main -- CHANGELOG.md`).
  Release housekeeping escape hatch: the `changelog-regen` label (or
  `--allow-changelog-regen`) keeps the byte-equality check (hand wording
  fails); push/dispatch arms without label context degrade to the same
  byte-equality check so merged regeneration commits never false-red main.
  The guard also enforces immutability: rewriting/deleting
  CHANGELOG_ARCHIVE.md or `changelog/archive/**` fails — ADDING archive
  files is the migration/housekeeping path and stays allowed.
- History: `changelog/archive/<version>.md` holds one file per version
  (1.0.506–1.0.551 migrated verbatim from the old CHANGELOG.md;
  `legacy-unreleased.md` is the retired curated Unreleased body that rode
  releases 1.0.552+); the pre-1.0.506 tail stays in the root
  `CHANGELOG_ARCHIVE.md` (gh-1452).
