# Changelog

<!-- GENERATED FILE — `dart scripts/gen_changelog.dart --write-changelog`.
     DO NOT HAND-EDIT: the CI changelog guard rejects direct edits
     (gh-2463). Regenerate instead. -->

Per-change entries live in `changelog/entries/` — one Markdown file per
change (`<issue-or-pr>-<slug>.md`, YAML frontmatter `type`/`scope`/`issue`
plus 1–3 user-facing bullet lines). Every PR adds ITS OWN entry file
instead of editing this file, so parallel changes never touch a shared
file (zero merge conflicts by construction). At release time the pending
entries aggregate into the `Unreleased` section below and
`scripts/release_notes.sh` folds them into the release notes; versioned
history lives in `changelog/archive/` (one file per version — the
pre-1.0.506 tail stays in `CHANGELOG_ARCHIVE.md`). Conventions:
`docs/agents/commits-releases.md`.

## Unreleased

- fix(network): gh-253 device DMs whose catalog target the resolver REFUSES
  are no longer silent: the shared connector host emits one `::warning`
  through its `onLog` seam with the concrete refusal reason — unknown alias
  (`no session matches '<name>'`), folded-match ambiguity
  (`matches=N`), a subagent-only row, or an unknown payload `sessionId` —
  right before the honest `queued / not listening` receipt. A target that
  RESOLVES but is simply not listening stays warning-free: the queued
  receipt already says everything.
- fix(network): gh-253 DM alias matching trims and then FOLDS CASE, so
  `Office@mymac` resolves a catalog row named `office` (and the title and
  folder-slug aliases likewise). Ambiguity is still judged after folding:
  rows whose names collapse together (`Dup` + `dup`) refuse with
  `matches=2` instead of waking a stranger. Session ids stay
  case-sensitive — opaque identifiers, not typed names.
- feat(web): `web_fetch` accepts an opt-in `full` argument — `true` stores
  the COMPLETE page HTML into the session sandbox (`generated/web_fetch/`)
  and returns only the file reference (path, byte size, media type, never
  the body); `"zip"` stores `page.html` + an `index.json` manifest (url,
  final_url, fetched_at, sizes) plus bounded host-provided assets.
  Oversized assets drop with a manifest note, never the HTML. The byte cap
  (default 8 MiB, mirrored harness-side of the relay contract) counts raw
  bytes and fails honestly naming cap + actual size — no partial or empty
  artifact is ever stored; exhausted sandbox storage errors with cleanup
  guidance. The default cleaned-extraction path is unchanged.
- fix(cli): Copilot routes by the account's real API host (gh-260) — the token
  exchange's `endpoints.api` (the host GitHub names for the credential) now
  wins over a disagreeing saved baseUrl whenever the entry points at a
  `*.githubcopilot.com` tier host, so a Business account saved as `enterprise`
  (or an org migrated after save) works without editing the config; a bold
  `[copilot]` note names the correction once per token. A custom proxy baseUrl
  is never rerouted — its post-exchange 401/403 becomes a terminal line naming
  the account host, the entry host, and the one-step fix, and the CLI no
  longer appends «verify it is valid» to it (the key is valid when the
  exchange succeeded). The `/models` fetch follows the same host routing;
  PAT mode keeps gh-1606 semantics (no exchange, no refresh on 401).
- fix(cli): session listing no longer permanently skips valid sessions whose
  first JSONL record straddles the 64KB bounded-read boundary (gh-271). A
  multi-byte UTF-8 sequence cut by the chunk boundary used to fail the
  header read (`FormatException: Unfinished UTF-8 octet sequence (at offset
  65536)`), logging `session_list_skip` on every boot and keeping the
  session invisible in the session list and search forever. The header read
  now decodes only the complete needed lines, so affected sessions re-enter
  the listing automatically on the next boot.
- ci(release): the shared `android-gradle-build-retry` composite precedes
  the gh-2736 build loop with a Gradle classpath prewarm (`flutter build
  apk --config-only` bootstrap, then `./gradlew help`, 5 attempts /
  30-60-120-240s ≈ 8 min of ride-out; gh-274: the 2026-12-16 play leg
  red'd again at "Build Android APK (god)" when a Maven Central 429
  window (≥ 4m17s) outlived the build loop's entire 3-attempt ride-out —
  the throttled artifact was the settings-plugin classpath
  org.jetbrains.kotlin.android.gradle.plugin:2.3.20, the one Gradle
  artifact set the restored setup-java Gradle cache does not carry, and
  Gradle answered the 4xx by disabling the mavenCentral repository for
  the rest of the invocation, killing
  `:app_links:compileReleaseJavaWithJavac` on the next resolution).
  The retry unit moves to the right granularity: the cheap classpath
  resolution (seconds per attempt) instead of the minutes-long full
  build — after the prewarm, the build loop never touches the classpath
  downloads at all. The gitignored wrapper/local.properties bootstrap
  rides the flutter tool itself (`--config-only` generates exactly those
  files and returns before invoking Gradle); validated locally on the
  tree: `gradlew help` → BUILD SUCCESSFUL, classpath artifacts in
  ~/.gradle/caches. Pinned by test/ci_android_gradle_prewarm_guard_test
  .dart (AC1–AC5, RED-first against the pre-gh-274 action).
- ci(duration-budget): stop validation branches from creating or closing
  repository-global optimization issues. Both PTY and hostile channels now
  update or reopen one canonical tracker per label, and green main closes a
  tracker only after its linked fix PR has merged, preventing the
  auto-close/re-file cycle that produced duplicate factory issues and PRs
  (#2777, #2780, #2783).
- fix(providers): keep AIIN connected across web restarts. The connect flow
  now resolves the scoped saved-keys store, registry boot hydration restores
  entry-scoped credentials through the same key-slot candidates as the CLI
  (including the no-Keychain web backend), and saved AIIN entries retain the
  `aiin` provider kind instead of degrading to `openai-completions`.
- fix(browser_ext): provider.save drops contextWindow/custom headers (gh-2425) —
  the panel save overwrote `faProvider` with baseUrl/apiKey/model only, so every
  save reset the stored window override (gh-2059) and a 264k-token model ran on
  the shared fallback window until "Context window exhausted". `provider.save`
  now merges field-wise (the same contract as the Dart settings_put merge:
  non-empty wins, blank keeps stored, positive ints by presence,
  string-tolerant, custom headers replace-by-presence so a header line the
  user deleted actually deletes — a dropped authorization header stops riding
  requests).
- fix(agent): gh-2461 identical-tool-call loop guard — N=5 consecutive byte-identical
  tool-call exchanges (same name + recursively sorted-key JSON args; provider call ids
  excluded) inject ONE `<system-notice>` ("stop and re-plan") as the next request's tail
  user message, and N=8 end the run with an honest `StopReason.error` naming the call,
  the streak and the opt-out, before the next provider call. Per-call-site opt-out for
  watch/polling tools (`AgentLoopConfig.identicalCallExemptTools`); user/steering
  messages and tool-free turns reset the streak; turns whose every call failed stay the
  tool-misuse breaker's jurisdiction (issue #862) and never advance the streak;
  `identicalCallNoticeThreshold: 0` disables the guard byte-identically. REG pins: the
  `finish_reason: "error"` unknown-word replay classification (the incident's
  amplifier) and the replay path's no-duplicate-pair discipline (+2 messages/turn, one
  execution per call, dead calls never execute twice), plus the gh-2423 custom-record
  projection seam (`model_request_summary`/`shell_job_registry` stay inert in both the
  classic and structured folds). Rework (gh-2465 review): the streak resets only on
  real user/steering input — gh-2423 machine context notices no longer re-arm the
  ladder; the opt-out is now a reachable yaml setting (`agent.identicalCallExemptTools`,
  a list of tool-name strings) wired through the CLI config, the strict validator and
  the host/child agent wiring; and the guard's constructor enforces the documented
  ≤ 0 disable (`noticeThreshold > 0` assert + release-side runtime mirror).
- ci(release): the single shared CHANGELOG.md becomes per-change entry
  files — every PR adds its own `changelog/entries/<issue-or-pr>-<slug>.md`
  (zero merge conflicts by construction), `scripts/gen_changelog.dart`
  aggregates them into the release notes at cut time, and CHANGELOG.md is
  now a generated index (hand edits rejected by the CI changelog guard).
  Versioned history moved to `changelog/archive/`.
- fix(aiin): the AIN connect surfaces treat the gateway's blanket ≈1M window and
  its modality-blind id heuristic as truth (gh-2466) — Claude-family models the
  gateway leaves unverified ran on a fake 1M window (real: 200k) and multimodal
  ids (`mistralai/mistral-large-4-0`, `meta/muse-*`, …) were flagged text-only.
  `/models` answers now carry per-model input modalities (`input_modalities`,
  with the `modality` string as fallback) through a widened `ModelsEndpointInfo`
  4-tuple; every model switch, the CLI pickers, the app's settings vision
  switch and the fa_ui unified picker prefer the endpoint's modalities over the
  id heuristic; and AIN answers are normalized per curated family (claude →
  200k, gemini → 1M) with the gateway's stamp set {1048576, 1000000} treated as
  "unverified" — precise endpoint reports always win, uncurated families keep
  the endpoint's word (no global 1M fallback; ONE window per identity at the
  parse source, so picker, meter, registry and compaction agree — gh-1742).
  `buildAiinLoginUrl`/`runAinConnectCliFlow` now carry the client-picked
  identity provider as a `provider` hint so the hosted page can skip its own
  picker (one selection per sign-in; the hosted-page honouring is the
  IstiN/aiin companion issue).
- feat(host): branded products now apply their configured agent name to the
  system prompt, typing indicator, skills copy, and chat avatar; host-only
  products hide the Channels surfaces, and signed-out onboarding presents a
  host sign-in action instead of the stock provider catalog.
- feat(host): web search and page fetching can run through the branded host's
  authenticated gateway with stock markdown rendering, while cube network
  policy is enforced before any host fetch relay.
- fix(host): switching models in a host session now saves the selected model
  mapping through the OpenAI-completions contract instead of throwing.
- fix(fabric): queued hub mail no longer strands off an unsettled roster (gh-2471) —
  `FallbackMessagingRepository` untracked queued mail on the first connected
  roster snapshot lacking the recipient, and after a hub restart peers re-hello
  on their own reconnect backoff, so that snapshot is not ownership evidence
  (v1.0.794 hostile-env red, run 46147543769: "queued mail not forwarded within
  20s of inbox probes"; production shape: DMs queued during a hub restart are
  silently lost). The flush now untracks on a confirmed miss only when the
  routing primary's roster is settled — the new `RosterSettleness` capability
  (`hubRosterWarmup`, 5s, rides out the first three reconnect-backoff steps);
  `HubFabricRepository` (bin/) and `HubMessagingRepository` (flutter_app
  network-join path) report settledness off their own re-welcome witness.
  Non-advertising primaries keep today's behavior.
- feat(compaction): pinned steering for task children (gh-2492 C2) — a task
  child's task prompt record and newest steering delivery pin in its OWN
  session file (`SegmentPinRecord`): the prompt pins once on its first
  transcript flush, every steering delivery pins its records and releases the
  previous delivery's (one steering pinned at a time), and a resume from a
  pre-card session gains ensure-pins (first prompt + newest steering, never
  un-hiding anything). The mechanical trim valve (`localTrimValve`) carries
  pinned messages behind its cut like the boundary summaries — the
  summarizer-down valve can no longer take the assignment or the newest
  instruction out of the live context. Mail stays data: `isSyntheticUserText`
  is untouched.
- fix(cli): the gh-1788 request-build coherence gate is now ENDPOINT-AWARE
  for legacy-alias models (gh-2493). A fresh env-only headless boot whose
  OpenRouter endpoint and session key come from the same declared binding
  (`OPENROUTER_API_KEY`, its documented `OPENAI_API_KEY` fallback, the
  default `--provider openai-completions` binding, `± --session`, or the
  `FA_PROVIDER_TYPE` + `FA_PROVIDER_CONFIG` shape) used to die pre-socket
  with the terminal `DIFFERENT provider family` refusal: `_legacyOpenAiSpec`
  reports `provider: openai` whenever `--base-url` is non-null (including
  OpenRouter's own default URL), `providerKeyFor` resolved the openai spec
  store-only against that endpoint (nothing, on a clean runner), and the
  foreign-family scan then found the identical key through the openrouter
  family — the legacy alias was treated as the key's endpoint identity.
  Before the foreign scan, the gate now counts the session key as ACTIVE
  when the existing endpoint key resolver resolves the same value for a
  wire-compatible catalog family whose default endpoint is
  `sameEndpoint`-equal to `model.baseUrl` (the shared one-trailing-slash
  normalization). The recognition stays endpoint-bound: catalog env names
  still cannot hijack an unrelated custom endpoint, and explicit-token,
  header-auth, keyless, saved-entry and conservative
  unknown-key behavior are unchanged (`test/cli/agent_cli_model_coherence_test.dart`,
  UT layer `test/cli/model_switch_coherence_test.dart`).
  Headless refusals now also print a surface-valid repair: `fa -p` has no
  slash surface, so the CLI adapter renders the `--provider <kind>`
  `--model`/`--base-url` flags or the `FA_PROVIDER_TYPE` +
  `FA_PROVIDER_CONFIG` JSON remedy (naming the endpoint's own key env
  var), never a `/provider`- or `/model`-shaped instruction — and the
  error line no longer truncates a coherence refusal's repair clause at
  the 300-char provider-blob clamp.
- fix(agent): teach end-turn waiting for background shell jobs (gh-2494).
  The headless drain already held runs alive and woke them on settle
  (`headless.shellJobDrainMs` + `onShellJobSettled`), but every
  model-facing guidance surface taught polling instead: the bash
  description said "check progress with bash_job", the
  `background: true` result repeated it, `autoBackgroundHandbackText`
  said "or poll progress with bash_job", and the drain's start line went
  only to the host. Factory run 46186528757 (gh-2479) spent 81 minutes
  in 201 `sleep 55; echo tick` cycles plus 214 `bash_job output/status`
  calls and died unfinished; the gh-2554 recurrence made 499 model
  requests / 472 shell calls. Three surfaces:
  (1) guidance — bash description (token-budget-neutral, ~13-token
  headroom kept), background start result, bare-sleep denial,
  auto-background + soft-yield handbacks, and the `bash_job` description
  now teach "when only the job remains, do other work or end your turn —
  the settle notice wakes you; bash_job status/output stays for a
  purposeful inspection, stop unchanged";
  (2) runtime channel — the first headless drain round with live,
  notification-eligible shell jobs emits exactly ONE bounded
  model-visible `<system-notice>` (`headlessDrainActiveNoticeText`:
  ids/counts/quiet-drain config facts, honest ceiling/detach fallback,
  never a command body or log content) through the cap-exempt notice
  lane (`Agent.steerNotice`), so it is delivered at the settle reaction
  run's start poll — zero extra model turns; no-job and
  `shellJobDrainMs: 0` paths emit no promise;
  (3) docs — `docs/bench.md` (new § Background-job waits: good/bad
  patterns, both evidence sets, one shell-side watcher with a break
  condition), `docs/agents/cli.md`, and `docs/agents/sdk-subsystems.md`.
  Scheduling, settle/quiet cadence, probe suppression, ceiling/round
  detach, auto-background and adoption behavior are unchanged.
  Tests: `test/tools/bash_end_turn_guidance_test.dart` (UT-1 + REG-1
  guard), `test/cli/agent_cli_headless_drain_notice_test.dart` (IT-1
  once/silence/kill-switch + IT-3 canary privacy), updated pins in
  `shell_jobs_test.dart` (sleep-denial advice) and the liveness harness
  (notice-run classification reads whole call-time snapshots).
- feat(agent): the anti-poll guard (gh-2495) — the sibling of the
  gh-2461 identical-call loop guard for the poll loop whose calls are
  all DISTINCT: a `bash` sleep/echo no-op tick plus `bash_job`
  status/output reads whose job ids vary every cycle (factory run
  46186528757: 201 ticks, 214 job reads, ids sh-1…sh-213) produced no
  byte-identical streak, so nothing fired while each cycle burned a
  full-history model turn. The guard tracks consecutive UNCHANGED poll
  cycles (same poll shape, job-id-normalized result text unchanged);
  after 3 it injects one enveloped `<system-notice>` steering the agent
  to end its turn (the headless drain / idle-wake re-enters when a job
  settles) or arm ONE shell-side watcher with a break condition; after
  6 the run ends with an honest `StopReason.error`. New output, a
  substantive call, a text answer, or a user/steering message resets
  the streak; the guard folds only turns the identical-call verdict
  leaves undelivered, so a call can never earn two notices.
- config(agent): `AgentLoopConfig.antiPollNoticeThreshold` (default 3,
  ≤ 0 disables the guard) and `antiPollAbortThreshold` (default 6, 0
  disables the abort) — same shape as the gh-2461 thresholds.
- fix(tools): document the headless timer/job asymmetry of `schedule_message`
  (gh-2496) — armed timers never held a headless run (the gh-1459 drain
  counts only subagents and live shell jobs; the process exits and the
  record delivers on the NEXT run start), but the tool text said only
  "it survives restarts", so agents armed timers as in-run waits and the
  probe run 46196474435 silently lost its PONG. The tool description now
  states the semantics (headless may exit before the timer fires;
  delivery on next start; use a background shell job for in-run waits;
  never poll with timers in factory runs), `docs/agents/cli.md` gained a
  headless-exit bullet naming the asymmetry and the `--wait-for-jobs`
  opt-in, and the sdk-subsystems drain paragraph records that timers are
  outside the drain condition by design (a far-future timer would pin a
  factory runner for the whole `headless.shellJobDrainMs` ceiling — that
  is why Option B was rejected). New suite
  `test/cli/agent_cli_headless_timer_drain_test.dart` pins the probe
  end-to-end: prompt exit inside a 20s timer, the "1 timer armed" detach
  summary on stderr, no in-run delivery, and the tool-text contract.
- feat(cli): gh-2507 end-of-run headless compaction — after the background-job drain
  and before the session seal, `fa -p` runs ONE bounded compaction pass over the run's
  raw history, floor-gated (more than 16 foldable live messages OR more than 4096
  estimated transcript tokens of foldable content — everything before the newest real
  user turn, which never folds, so a lone huge prompt clears no floor; a trivial
  one-turn session stays untouched) instead of the mid-run window trigger, so a cached
  factory session resumed for the next leg starts with minimal cold-start tokens. The
  pass is forced (the `/compact` semantics) and sends no request snapshot, so the mode
  table falls to `standalone` and the digest rides the cheap/smol summarizer role; a
  structured-ladder decline falls through to the engine's own classic residual (a
  genuine zero-pass verdict stays a quiet no-op);
  `headless.compactOnExit: false` (the
  `headless:` yaml section, strict parse, non-default only persisted) is the A/B kill
  switch for the raw-cache vs compacted-resume measurement, and every skip names
  itself on the diagnostic log. What the resume depends on is preserved by
  construction (working set on the system channel, the newest real user turn — at
  exit the original assignment — exempt from the fold, checkpoint-pinned
  decisions/paths/test verdicts), and the record is honest: the pass appends its own
  checkpoint under a `compacted at exit` one-line receipt header (details behind
  `tui.showCompactionDetails`, via the new `formatCompactionReport(headerLabel:)`
  seam) and the post-hide notice is PERSISTED at the session leaf with the new
  `… records hidden at run exit …` clause (`postHideNoticeLine(atRunExit:)` — the
  `compacted: ` prefix keeps `isContextNoticeText` classifying it), so the next leg's
  first request carries the boundary. A failed exit pass never flips a finished run's
  exit code — one dim line and the next resume re-reads the raw history.
- fix(app): Devices pane no longer reorders remote session rows on every
  roster frame (gh-2528) — rows were re-sorted by `lastActivity` on each
  presence heartbeat / reconnect merge, so sessions jumped under the finger
  and rows with a temporarily unknown activity fell to the bottom. The list
  is now ordered once (most recently active first) and stays stable; a row
  that flickers out of one frame returns to its old slot.
- fix(network): a DM addressed by agent name only (`office@mymac`, no
  sessionId) now resolves through the session catalog and wakes the
  sleeping session instead of sitting unacked on the relay (gh-2530).
  Delivery to a live session accepts the same catalog aliases; an alias
  matching two sessions wakes nobody rather than a stranger.
- feat(sandbox): browser `curl`/`wget` basic GETs now use the authenticated
  host HTTP V1 relay with safe headers, bounded text responses, truthful
  output/status/error semantics, cancellation, and no direct-target fallback.
  Redirects are followed client-side with the live SDK cube policy checked
  before every hop, including mid-session revocation.
- fix(host): host fetch/search/shell failures now decode typed redacted 429
  envelopes and bounded Retry-After delays into actionable results without
  automatic retries or direct-provider fallthrough.
- fix(ci): the watchdog now trips on a job that died BEFORE its first
  step report (gh-2538) — the v1.0.804 tag run's `Build iOS (debug,
  unsigned)` lost its self-hosted runner `fa-m5-3` 10 minutes in and
  concluded `failure` with a ZERO-length steps array and no log blob
  (run 46300261254, job 141464338833). The gh-2290/gh-2358 signature
  only matched a mid-flight cut STEP (`cancelled`/`null`), so the
  watchdog scanned the same jobs JSON, tripped false, never dispatched
  the fresh-allocation retrigger, and the release train sat red
  (quality gate → no SHA256SUMS → `E_PIN_PROVENANCE_MISSING`, vpinned
  marker stuck). A `failure` conclusion over zero steps is now a kill
  shape; `cancelled` + zero steps stays a never-started queued job and
  never trips. The self-hosted build legs (`build-ios`, `build-macos`)
  now ride in the watchdog `needs` too (the gh-2455 producer rule): a
  death landing in the tail of the gate window settles after the scan
  and never got its one-shot retrigger — v1.0.804 only escaped that
  timing because the gate is slower than the builds. On the tag/dispatch
  arms the legs always run, so the ride-along is the point; on the PR
  arm they run only for app/shared-classified diffs (release-pending
  stays `true` off the schedule arm; dedupe is false off release), so
  only those PRs pay the build wait in the watchdog `needs` —
  scripts/docs-only PRs see them skipped. Pinned by
  `scripts/watchdog_trip_selftest.sh`
  AC4* and `test/ci_watchdog_tag_retrigger_guard_test.dart` (gh-2538
  tests + the needs pin); verified against the real v1.0.801/803/804
  jobs documents.
- Chat message bubbles: external http(s) links in paragraphs, lists, and
  table cells now open in the system browser or a new tab; sandbox media
  still opens in the media player.
- fix(fa_ui): return the product brand logo to the primary chat without replacing the active session, composer draft, or running agent.
- feat(fa_ui): add validated build-time `headerLinks` and static `FaUiHost.headerActionsBuilder` actions with safe external launching and narrow-header overflow.
- feat(app): product-branded left rail (gh-2567) — a product profile can now
  define `rail`: the brand logo tile (`{"type": "brand"}`) moved OUT of the
  chat header into the narrow left rail, custom icon+label link entries
  (`{"type": "link", "label", "url", "icon"}`) opening external HTTP(S)
  URLs, and the stock session-filter group (`{"type": "sessionFilters"}`)
  expanded at its config position. `brand.logoClick` overrides the logo tap
  (rail tile AND header brand, no `rail` required):
  `"chat"` (default, reveal-active-chat), `{"url": ...}` (external browser)
  or `"none"` (inert). The rail is a wide-only surface: a profile defining
  `rail` drops the WIDE header's brand tile and header links (title +
  actions only), while narrow/phone windows keep today's header brand +
  `headerLinks` (ticket E3 — the bottom dock has no product slots);
  `headerLinks` is deprecated with a warning in that case — one source of
  truth per form factor. Malformed entries drop with build warnings
  (`faProductRailIconNames` is the validated declarative icon set). Absent
  `rail` (stock Fa and every existing profile) keeps byte-identical behavior
  on every surface.
- feat(network,app): `[dm-trace]` end-to-end Device-DM tracing (docs/dm-tracing.md) —
  one line per hop keyed by `msgId` with `side=daemon|cli|app`: daemon/CLI
  `frame_rx`, `dedup_drop`, `echo_drop`, `acl_drop`, `inbox_write`, `ack_tx`,
  `inbox_pickup`, `run_deliver`, `wake_launch`, `send_rpc`, `frame_tx`
  (`kind`/`bytes`/`helloBytes`), `outbox_enqueue`/`outbox_drain`, `ack_rx`,
  `upstream_open` (reason `daemon_start|one_shot_fallback`), `upstream_close`
  (`code reason who durationMs` — `ConnectorCloseInfo.closeReason` is now
  forwarded), `roster_publish` (`seq sessions agents fp`); app `send`,
  `status` (`queued|accepted`, `ageMs`, `correlated`), lifecycle-aware
  `upstream_close` (`who=client|server|upstream`, `src=lifecycle`). The
  connector daemon used to pass NO `onLog` — every diagnostic was discarded;
  it now appends to `~/.fah/logs/connector.log` (bin/fah_connector_log.dart,
  `FA_CONNECTOR_STDERR_LOGS=1` mirrors). No behaviour change. First run
  found the 2026-12-01 socket storm (oversized presence frame vs the relay's
  32 KiB read limit, fixed server-side) and six client follow-ups listed in
  the doc (duplicate drops never acked, in-memory daemon outbox, 15 s
  deliver-ack redelivery latency, no client payload budget, send_rpc timeout
  mismatch, full-snapshot roster churn).
- fix(network): a DM whose processing failed TRANSIENTLY (secure-store read
  error, mailbox write error) is no longer swallowed by the dedup window:
  the mux remembers only terminal outcomes, so the server's redelivery is
  processed again instead of being dropped as a duplicate without an ack.
  Live incident 2026-12-05: a mymac DM (`3bc31bff`) failed to decode at
  09:57, was `dedup_drop`ped at 10:01 and 10:06, and looped in the server
  backlog forever (gh-2570). Transient decode failures now also log the
  error's runtime TYPE (never its value — host errors may carry secrets)
  so the next field diagnosis names the failing component.
- fix(network): a DM fanned out on the SENDER's dm channel is now decoded
  and delivered instead of thrown as `non-local DM route left unacked`.
  The server routes fanout on the sender's channel, so on every remote
  recipient the route names a FOREIGN device — the normal inbound shape.
  Both host guards (`_decodeDmMail`, `_onDmSink`) required a local channel,
  producing a non-typed StateError that the connector classified as
  transient → unacked → the frame looped in the server backlog (live
  incident 2026-12-05, mymac `3bc31bff`, 30+ min of redeliveries). The
  local recipient and the reply route now come from `envelope.to`; local
  same-device channels keep the own-echo shape and the recipient guard.
- fix(network): a redelivered duplicate of an already terminally processed DM
  is now re-acked, so a relay whose first ack was lost stops redelivering
  instead of looping to its cap. In-flight duplicates still collapse without
  an ack (the original's completion decides), and a re-used `msgId` with a
  different route/ciphertext is dropped unacked as an `id_conflict`.
- The `dedup_drop` trace line now carries `state=ackable|in_flight` (or
  `reason=id_conflict`) plus `firstSeen=<ISO>`, and a terminal duplicate emits
  a replacement `ack_tx` after the drop — see `docs/dm-tracing.md`.
- feat(drive,app): generic remote-drive seam + host drive panel (gh-2573, v4) —
  a product profile references its drive provider by JSR extension id
  (`drive: { provider: "jsr", extensionId, cacheBudgetBytes }` + `drive`
  feature flag); providers deliver through the harness's JSR bridge
  (`jsr.ext.drives.registerProvider`, shape-validated, per-connection
  credentials) — no endpoint/URL/payload contract lives in the harness. The
  app mounts a Files-like panel backed by the persistent local-first store
  (instant/offline tree, delta sync via `changes(cursor)`, paginated full
  re-list): FIFO outbox with truthful per-row sync chips
  (unsynced/syncing/synced), typed server errors (conflict keeps BOTH versions
  until Keep local/Use remote resolves it, quota-exceeded that clears, offline
  replay, grace read-only, re-auth), download via save dialog/browser with a
  budgeted content cache, RU/EN copy. Stock Fa ships zero drive UI and zero
  endpoints (no flag, no panel, no goldens drift).
- fix(app): branded web builds now forward the product `rail` and
  `brand.logoClick` into the emitted runtime profile (`product_config.js` /
  `product_config.json`). The web app reads ONLY that profile, so a host
  defining `rail` (gh-2567) lost its product navigation on the web: no rail
  rendered and — once `headerLinks` were dropped in favour of the rail — no
  header links either. Stock defaults stay absent (`rail` only when declared,
  `brand` only when the logo click is not the stock `chat`), so existing
  profiles are byte-stable.
- feat(compaction,cli): the model-adjacent tuning moves through env config — per-entry
  `compaction` block in the provider queue + `FA_COMPACTION__*` env overrides, one
  documented precedence (gh-2582; docs/compaction.md §"The env + queue channels"). A
  factory experiment (700k window + softRatio) is a variable edit, never a PR:
  queue entries carry `provider_config.compaction` (strict parse through the shared
  `CompactionTuning.fromSection` — a bad value is a boot `ConfigException`, an unknown
  block key warns) and the ACTIVE entry's block wins the session wholesale, so a
  fallback switches the tuning with the model; hosts without a queue set the knobs via
  `FA_COMPACTION__{SOFT_RATIO,TRIGGER_RATIO,RESERVE_TOKENS,KEEP_RECENT_TOKENS,
  HANDOVER__MAX_TOKENS,HANDOVER__HYSTERESIS_TURNS}` — strict values, the boot fails
  naming the variable and the accepted range, every set variable is named in the boot
  diagnostics. Precedence: queue entry block > env > project file > global file >
  `forWindow` curve (`models.overrides` unchanged). Provenance: `/compaction` prints
  the effective knobs + winning layer, `fa config get compaction.<knob>` prints the
  bare value on stdout and names its source on stderr
  (`queue`/`env`/`project`/`global`/`default`), `fa config check` lists the
  env-sourced keys (a bad value is a check error). Both channels are CLI/host-only:
  the env channel is declared `cliOnlySettings` — apps have no process env and no
  queue-driven serving path, so they honor the `compaction:` yaml section (the same
  knobs) only.
- fix(cli): a `FA_PROVIDERS_QUEUE` entry's explicit `contextWindow`/`maxTokens`
  now pins the model's limits against the boot-time endpoint detection —
  gh-2584. `_rolesPinnedLimits` consulted only the `roles:` chain, so a
  queue-built model carried the entry's 700000 window for microseconds
  before the `/models` refresh replaced it with the endpoint's report
  (the whole 700k leg then compacted against `/200000`, run 46900485274).
  The detection guard now consults the active queue entry too
  (`ProviderQueueRuntime.entryForModelId` — sticky-cursor entry first,
  then the first entry naming the id): a DIFFERING endpoint report logs a
  divergence note (`model context window: 700000 (queue entry pin —
  endpoint reported 200000; pin stands)`) and the pin stands; an EQUAL
  report publishes as verification into `ContextWindowRegistry` exactly
  like the roles-lane confirming-report path (gh-1742 invariant 2);
  entries without explicit limits keep today's detection semantics.
  The pin publishes at queue wiring (and re-publishes on every failover
  notice for the new entry) so children spawned after boot ride the
  pinned window (AC5). `ContextWindowRegistry.publish` docstring spells
  out the exception: a pin is never displaced by a report.
- fix(app): branded web builds now forward the product `drive` block into
  the emitted runtime profile (`product_config.js` /
  `product_config.json`), exactly like the gh-2567 rail. The web app reads
  ONLY that profile, so no web product could ever enable the drive seam
  shipped by gh-2573/gh-2574: `driveConfig` stayed null and the slot stayed
  hidden regardless of `product.json`. The validated block rides as its
  public three-field shape (`{provider: "jsr", extensionId,
  cacheBudgetBytes}`) and the runtime re-parses it with the same
  `FaDriveConfig.fromJson`; the key is absent when undeclared, so stock and
  drive-less profiles stay byte-stable. A declared-but-invalid block now
  fails the branded build (and `--validate-only`) BEFORE Flutter runs —
  build-time strictness only: the runtime keeps parse-or-drop and desktop
  reads `product.json` directly, unchanged.
- feat(js-ext): gh-2589 JS drive seam — extensions trusted with the `drive`
  capability get the `jsr.ext.drives.registerProvider({id, capabilities?,
  methods})` namespace (exposed only on a granted manifest; the namespace is
  absent otherwise) and their buffered descriptor is validated by the host's
  `JsrDriveBridge` at commit; rejections are logged and never break the
  extension. Extension unload/disable unregisters the provider (replays on
  re-enable), and `JsrBridgeRemoteDriveProvider` now resolves the owning
  connection's session token per call and injects it as `args.sessionToken`
  (null when no credentials; rotated tokens propagate on the next call).
  Token bytes are redacted from crash messages and in-band error envelopes
  before they can reach a log, and byte-scan tests pin the registration
  message, handle table, and host/bridge logs token-free.
- fix(network): a PATH-launched `fa` could never start the connector daemon —
  `wakeExecutable` used `Platform.script`, which in a compiled binary is
  argv[0]-based (`<cwd>/fa`, nonexistent), so the spawn died with "No such
  file" and the error was swallowed: after `fa network login` the machine was
  off the network until someone ran `fa connector run` by hand (mailbox wakes
  were hit the same way). Now `Platform.resolvedExecutable` + a `fa`-on-PATH
  fallback; `fa network login/enroll` also install a per-user launchd agent /
  systemd unit that keeps the daemon alive across reboots (`logout` removes
  it) (gh-2592).
- fix(network): a device-identity conflict is diagnosed in plain words —
  4+ consecutive `4001 duplicate-device-connection` closes within a minute
  mean another machine holds this device id's socket (a cloned
  `device.json`); the daemon backs off 5 → 60 s instead of dialing every
  5 s, and `fa connector status` / `fa network status` print the remediation
  (`fa network logout && fa network login` on the machine that must not keep
  the identity) (gh-2592).
- fix(network): `fa network devices --forget <id-prefix>` deletes a stale
  device enrollment (`DELETE /api/devices/{id}`, never the current device);
  the listing marks `(this device)` and warns about same-name duplicates
  (gh-2592).
- fix(network): roster PATCH no-op filter + stable snapshot fingerprint —
  `lastActivity` drift and row order no longer re-patch an unchanged roster
  every 2 s (the 429 wall on a shared NAT IP) (gh-2592).
- fix(network): presence frames carry session metadata for the newest
  sessions only, within a 16 KiB budget (the 2026-12-01 socket storm was this
  frame growing past the relay read limit) (gh-2571).
- fix(providers): the provider editor's model quick-select fetches with the
  credential the saved entry already stores (gh-2597) — after a restart the
  CodeMie SSO entry (`codemie_personal` shape) sent `/llm_models` with an
  EMPTY credential and failed silently, so the entry kept the one modelId
  chosen during the SSO flow. The app controller resolves the entry's stored
  secure-store credential through a new `ProviderRegistry.storedKeyFor` (the
  same host-scoped `FA_KEY_<HOST>` slots + the entry-scoped Copilot fallback
  the boot hydration reads, strictly read-only, `''` on a locked store) and
  passes it ONLY into the fetch — the key field stays empty, a typed/session
  key still wins, and an unresolvable credential on a keyed entry names
  `no-credential` without a fetch. A stored-credential fetch shows the
  «via the stored credential · models: N» provenance note, and a named
  failure keeps a previously listed answer instead of silently blanking it.
  The CodeMie and generic OpenAI `/models` dialects name every empty answer
  (the gh-1990 provenance reaches both): 401/403 → `auth` with the
  flow-specific remediation (SSO vs JWT by the credential shape), other
  non-2xx → `http(<status>)`, timeout/transport/unparseable branch names,
  and a listed answer carries `models: N`. `fetchModelsForEndpoint(Report)`
  accept a `project` the CodeMie dialect rides as `x-codemie-project`
  (issue #1941 parity with the CLI). `ModelListDialect.fetchReport` gained
  the optional `project` parameter — out-of-tree dialects overriding only
  `fetch` are untouched.
- fix(cli): gh-2602 role chains carry the credential's real provider kind — a chain entry pairing a Copilot credential (`*.githubcopilot.com` baseUrl or a `FA_KEY_COPILOT_*` key slot) with a non-copilot `provider:` serves as copilot (self-heal) and boots with one aggregated warning naming the affected roles and the `/model` re-pin fix; the chain writers (settings-hub agent models, `/model` re-pin, `models:` definitions, boot restore re-pin, provider switch) write the Copilot kind for such credentials and keep every non-Copilot write byte-identical; the boot restore heals the folder model state the same way (the incident's `model-state.json` with a generic kind on a Copilot host restores through the token exchange and the healed kind is persisted back — a trimmed resume whose model pin sat outside the resident window says so instead of falling through silently); the Copilot host detection carries a dot boundary (`githubcopilot.com` or `*.githubcopilot.com` — a host merely ending in the suffix is not a Copilot credential); the 401 enrichment names «entry kind must be copilot (token exchange required)» instead of blaming the valid `ghu_` key, while a correct copilot chain with a dead GitHub token keeps the re-issue hint. The stored config is never rewritten silently.
- feat(memory): agent-shared memory that survives ephemeral runners (gh-2607) —
  project memory now syncs to the hosted store (memory.sync: url + tokenEnv,
  the identity the legs already carry; no new secrets): adds/deletes
  replicate through Lamport-stamped per-op event objects (one
  whole-object write per op — no shared-file read-modify-write, so
  concurrent runners can never lose an event), every replica gets a
  machine-unique default runner id (stem + per-process nonce; pin a
  stable one via the FAH_RUNNER_ID env var or memory.sync.runnerId —
  the fallback fires a visible degrade note), offline writes queue
  durably under .fah/memory/sync/queue and drain on connect (never a
  silent drop, a boot note says «memory: offline»), and two runners see
  each other's notes with exactly-once effect.
- feat(memory): the git file layer (gh-2607 revision v1.1, AC8/AC10-12) —
  `.fah/memory/` joins the git whitelist as a content-addressed mirror
  tree (notes/answers/questions/<id>_<fingerprint8>.md, tombstones
  under deleted/; an edit is a rename, the convergence sweep keeps
  exactly one live file per id): boot import feeds a fresh checkout
  into the store (tombstones win — a deleted note never resurrects) and
  a mirror pass after every project mutation + sync round re-projects
  the winners, so a runner leg sees prior legs' memory with NO hosted
  backend; the store's write-through cache, ledger/clock derivatives,
  offline queue and revisit reports stay local via the store's own
  .fah/memory/.gitignore plus the re-ignored root rules.
- feat(memory): deletion that actually deletes — tombstone events with
  total-order stamps (delete beats an add at an equal-or-older counter;
  ids are never reused, so a newer same-id add is a new note) converge
  every replica to deleted, and a stale add racing a delete never
  resurrects.
- feat(memory): the full revisit pass (inside /memory maintain) —
  duplicates (same content fingerprint) and explicitly self-timed
  notes ("for now", "temporary workaround", "superseded by") are named
  in a removal report under .fah/memory/revisit/; tombstoning them is
  the explicit /memory maintain --reap opt-in (a scheduled maintain
  only reports, it never silently deletes across replicas); the write
  path redacts credential-shaped values (new: sk-proj-/sk-svcacct-/
  sk-admin- vendor token shapes) and AGENTS.md carries the
  never-store-secrets policy.
- feat(js-ext): gh-2608 the Fa web app loads JSR extensions — the product
  web build gains a repeatable `--ext <dir>` input: every dir's
  `manifest.json` is validated with the SDK parser before any output is
  written (malformed manifests, duplicate names, source-dir trust.json
  collisions, and token-shaped bytes in staged files all fail the build),
  and the accepted extensions stage byte-for-byte under `ext/<name>/` with
  one derived `trust.json` per extension (the manifest capability snapshot,
  `ExtTrustSource.product`, hashed over the staged files) plus an
  `ext/ext_manifest.json` index. Without `--ext` the output stays
  byte-identical. At boot the web shell instantiates `AppExtensionService`
  over a read-only `WebExtStore` that reads the staged assets (no `<cwd>`
  filesystem, no write path — trust on web comes only from the product
  build; a staged trust snapshot exceeding the manifest is rejected at
  load, a missing one tombstone-skips) after routes mount, off the boot
  critical path: products without staged extensions boot exactly as
  before, load failures are typed and non-fatal, and teardown
  (`host.unloadAll()`) unregisters every drive provider. Non-web shells
  keep their existing install flows unchanged.
- fix(ci): the release-train `binaries` macOS legs no longer stall to their
  45-minute ceiling in checkout (gh-2612) — the v1.0.828 train red'd when
  BOTH self-hosted macos-m5 legs sat in the raw actions/checkout's
  un-guarded full-history `git fetch` for ~44m40s (run 47270068196: x64 on
  fa-m5-1, arm64 on fa-m5-2) until `timeout-minutes: 45` cancelled them,
  and the missing `fa-macos-*.tar.gz` assets fail-closed the train
  (`Sign release checksums` died at the gh-1832 required-assets gate,
  `Advance vpinned marker` at `pin_release.sh`'s provenance gate; v1.0.828
  stayed a draft). This is the gh-1644/gh-2453 flaky-link class already
  banned for the fa-m5 pool in build-macos.yml (desktop matrix +
  build-macos-cli) and build-mobile.yml (iOS legs) — the ci.yml job was
  simply left on the raw fragile path. The macOS legs now update the
  persistent local git mirrors first (bootstrapped
  `scripts/update_git_mirror.sh`) and check out mirror-seeded blobless
  FULL with the stall guard (a wedged transfer aborts in ~60s) + 3 bounded
  attempts per network phase + the gh-1600 stale-workspace semantics; the
  hosted windows/linux legs keep the raw checkout, now gated
  `matrix.os != 'macos'`. Pinned by
  `test/ci_2612_binaries_macos_mirror_checkout_guard_test.dart`.
- fix(js-ext): gh-2615 web product extensions never committed —
  `AppExtensionService` fed EVERY engine the flutter_js send-message
  bootstrap, and `WebWorkerExtRuntime` (which needs the post-message
  transport) threw
  `ext: send-message transport requires the flutter_js sendMessage global`
  during worker script evaluation, so no product extension could ever
  register on web and the drive pane stayed blank forever. The host now
  prefers a runtime-owned bootstrap: engines implementing the new
  `ExtRuntimeBootstrap` seam (`jsr_runtime.dart`) supply their own
  transport + core composition — the web worker declares the new
  `kExtBootstrapWebWorkerJs` (`kExtTransportPostMessageJs` + core) — while
  every other engine (flutter_js, qjs-process, fakes) keeps evaluating the
  host-configured default, so CLI/parity compositions are unchanged. The
  drive-capability prefix (`globalThis.__extCaps = {drive: true}`) composes
  over either source. A chrome reproduction test drives the production
  `AppExtensionService` wiring through a real `WebWorkerExtRuntime` and
  asserts `__extCommit` resolves and `jsr.ext.drives.registerProvider`
  lands (quota round-trips the worker).
- feat(drive): gh-2618 Files = Drive — lazy cross-device sync of the sandbox
  through DriveSyncEngine (on-demand hydration, no bulk download). New
  `DriveSyncMode.lazy` (opt-in per product profile; `eager` stays the
  byte-identical default, REG-EAGER-1): remote pull records cloud-only
  placeholders (size/mime/mtime, zero `download` calls — I2, test-counted),
  `hydrate(scope, identity, path)` fetches bytes on first read with
  single-flight dedupe (I1: a placeholder is never read as empty content —
  a failed hydration is a typed `FileError`), and `evictToBudget()` returns
  only synced, non-dirty content to placeholder state under
  `driveSync.cacheBudgetBytes` (I3). `HydratingEnv` wraps the sandbox env
  for driveSync products: placeholder metadata, hydrate-on-read, write
  capture (write/append/binary/exclusive-create/rename/delete; dirs are
  implicit in the platform namespace — documented), `/sessions` ↔ `/drive`
  path mapping. `AinPlatformDriveProvider` speaks `/platform/v1/drive/*`:
  item-wise path validation (I4), pagination cursor rides the page (no
  shared mutable cursor), error bodies redacted before they persist
  (UT-SECRET-1), 401→reauth, 409/412→precondition, changes-404→capped
  listing fallback, quota→`quotaExceeded` (never drops local bytes),
  no-token=zero network (AC8). The per-file upload cap defaults to the AIN
  platform value (4 GiB — the real gate is the quota, never a small fixed
  cap). `FaProductConfig.driveSync` block: off by default, HTTPS-gated,
  `lazy` default; products with `driveEnabled=false` suppress the legacy
  «Диск» rail (I7). `DriveSyncController` triggers: debounced flush (2 s),
  pull on Files-visible/focus/60 s cadence — every scheduled arm is quiet
  (errors land in `lastError`, never an unhandled zone error), sign-out
  fences to `localOnly` with zero network and sign-in re-fences + flushes.
  l10n: `cloudOnly`/`tooLargeForDrive` status labels (en/ru).
- fix(agent): the provider-phase steering interrupt (`_SteeringYieldWatch`)
  no longer kills an in-flight provider request into a fatal
  `StopReason.aborted` (`✗ agent aborted: Request was aborted`, exit 1)
  when the run's `maxSteeringTurns` budget is exhausted or a drain race
  comes back empty (gh-2623). Two gates: Gate 1 — the watch evaluates a
  loop-supplied `canInterruptForSteering` guard
  (`steeringExtensions < maxSteeringTurns || a cap-exempt notice is
  pending`) before every fire and stall arm, so at-cap steering never
  cancels the live request: the attempt finishes and the run settles at
  the boundary with the undelivered steering queued for the next run.
  Gate 2 — when the interrupt DID fire and `drainSteering()` returns
  empty (lost race, guard filter, cap reached in the gap),
  `_resolveAttemptOutcome` resets the cancel token and resubmits the same
  context with steering interrupts disarmed for the rest of the streamed
  response (zero `StopReason.aborted` leakage, zero AC4 notices, zero
  retry budget, no cancel/resubmit spin). The tool-phase soft-yield
  (`_runToolCallPhase`) respects the same guard — capped steering no
  longer backgrounds a foreground tool for a steer that cannot be
  delivered this run. Local background shell-job lifecycle notices
  (`agent_cli_waiting.dart` `onShellJobSettled` / `onSurvivorsAdopted` /
  `onAdoptedLiveness`) move from `agent.steer` to the new cap-exempt
  system-notice lane (`Agent.steerNotice`, `AgentLoopConfig`
  `getPendingSystemNotices` + `hasPendingSystemNotices`): drained as one
  batch at every poll outside the 20-turn anti-chatter budget, so 20+
  background bash jobs in one dev leg (the gh-2620 run
  47385128157 failure: 22 notices aborted the 174th request) deliver
  every completion notice without starving or aborting the run. Genuine
  user esc / SIGINT / `agent.abort()` and run-idle watchdog aborts are
  untouched. Pinned by `UT-STEER-CAP-1/2`, `UT-STEER-RACE-1`,
  `UT-TOOL-YIELD-CAP-1` in `test/agent/agent_loop_steering_yield_test.dart`
  (the #1923 cap contract test rewritten to the fixed semantics) and
  `IT-SHELL-STEER-25` in `test/cli/agent_cli_waiting_integration_test.dart`.
- test(hub): the `hub_plugin_menu_flow_test` fixture teardown no longer
  fails the whole run on a straggler write (gh-2627). `HubPluginHost.register()`
  seeds scoped memberships fire-and-forget, and `/dap start` keeps driving
  that chain (the atomic `channels.json` overlay rename) after the test body
  returned; a recursive temp-dir delete that listed the tree before the
  rename landed threw `errno = 39` (ENOTEMPTY) in tearDown, red'ing the
  v1.0.832 hostile-env leg, the Quality gate aggregate and the downstream
  vpinned pin step (run 47425985444, 16,796 passed / 1 failed). The teardown
  now uses the bounded-retry best-effort delete already established by the
  sibling `hub_plugin_host_test` fixture (10 × 20 ms, then rethrow if the
  directory vanished mid-delete). Test-only; no product-code change.
- feat(agent): fa prints ONE grep-able token-usage line at every run exit
  — `token usage: requests=N input=X inputCached=Y output=Z compactions=K
  duration=D` — on the diagnostics channel (stderr on headless hosts;
  stdout stays the pipeable prose stream, issue #774 AC3), so every
  captured leg log carries the leg's token economics without
  session-JSONL archaeology (gh-2632). The pure meter
  (`lib/src/usage/run_usage_line.dart`, `RunUsageMeter` + the
  `tokenUsageLine` builder) counts every finished assistant turn and sums
  ONLY provider-reported usage (the same all-zero-means-unreported rule
  the usage-chain scanner applies): a provider that reports nothing
  prints `input=unknown inputCached=unknown output=unknown` — never
  zeros-as-data — while `requests` / `compactions` / `duration` stay
  real counts. `input` is the uncached prompt tokens, `inputCached` the
  cache-read split; `compactions` bumps exactly where the
  `compacted:` / `auto-compacted:` / `compacted at exit:` marker renders
  (failed, no-op and local-trim passes print no marker and never count);
  `duration` reuses `formatPassDuration` (`4h12m` / `2m05s` / `45.0s`).
  Printed on headless `-p` exit (success, provider error, and the
  CancelToken abort path alike — the runHeadless finally), line-mode REPL
  exit and wire-serve session close (both via `teardownAfterRepl`); TUI
  keeps the diagnostics channel clean with the line in fa.log
  (gh-1292 pattern). The meter is leg-scoped — `/sessions` switches
  reset the per-session accumulator but not the run's totals. The line
  aggregates the WHOLE run: task children's assistant turns fold into
  the same meter through the executor's billing path
  (`TaskExecutor.onChildTurnUsage` → `SubagentServices` → the CLI's
  meter), with the raw uncached/cache-read/output split the subagent
  registry row folds away. Documented as the standard leg-economics
  record in `docs/bench.md` (AC6). Pinned
  by `test/usage/run_usage_line_test.dart` (pure meter/line),
  `test/task/child_usage_sink_test.dart` (child-turn sink: full split,
  multi-turn, unreported turns, null-manager) and
  `test/cli/agent_cli_run_usage_test.dart` (AC1 exact reported sums,
  AC2 abort partials, AC3 no-usage unknowns, AC4 exit-pass counter, AC5
  stable single-line prefix, line-mode REPL exit, task-child fold into
  the printed line).
- test(drive): gh-2635 chrome E2E for the Files = Drive web persistence
  layer (AC1/AC7 over real IndexedDB). `test/browser_ext/drive_web_e2e_test.dart`
  drives a headless Chromium page that loads the PRODUCTION IndexedDB
  helpers (`fs_store.js` + `drive_store.js`) and a dart2js-compiled entry
  wiring the real stack — `IdbFsSnapshotStore` + `PersistentWebExecutionEnv`,
  `IdbDriveSyncStore`, SDK `DriveSyncEngine` (lazy) + `HydratingEnv` over the
  whole-sandbox mount (the `DriveSyncWiring._buildStack` composition; the
  remote is a scripted localStorage provider, engine semantics stay with
  IT-DEV-*). Real `Page.reload` navigations exercise the paths the VM
  suites cannot: flush → reload keeps bytes/geometry/CAS revision; device B
  (separate storage namespace) pulls a cloud-only placeholder with zero
  downloads and hydrates on read exactly once (IT-DEV-1 mirror); placeholder
  geometry survives a reload; a hydration interrupted by a reload recovers
  typed with the CAS record untouched and no half-written bytes. The spec
  caught a real prod bug on its first red: `IdbDriveSyncStore.save` mapped
  the `drive_store.js` CAS rejection by string-matching the Dart `toString`
  of the thrown plain JS object (`[object Object]` under dart2js) — the
  typed `DriveStoreConcurrencyException` never fired in the browser. The
  mapping now reads the rejection's `name` through interop (source-scan UT
  in `drive_store_js_test.dart` + the E2E CAS spec pin it). The E2E runs in
  the `browser-ext` CI leg, which now supplies the Flutter SDK so it can
  compile the bundle; `persistent_web_env.dart` annotates with meta's
  `@protected` (the identical foundation re-export) so the file is
  web-compilable by plain dart2js.
- fix(app): a run on the placeholder boot connection never reaches the wire
  (gh-2640). The web/office shells boot the post-onboarding home on
  `openai-completions/placeholder` (empty endpoint, empty key); the first
  turn before a provider sign-in used to ship a real HTTP request at that
  doomed endpoint and surface the provider's `405` HTML page as assistant
  error text. The connection shape is now the registry's NON-RUNNABLE
  marker (`isPlaceholderConnection` / `placeholderModelId`):
  `providerConnectionProblem` refuses it everywhere a connection is
  applied or restored (reconfigure, boot restore, relay, provider
  linkage), the send guard refuses the turn with a localized
  "no provider connected — sign in / pick a model" message (new
  `chatNoProviderConnected` arb key, en+ru, resolved context-free via
  `processL10n()`), and `completeOnce` (the JS-app/subagent LLM handler)
  fails fast the same way — no request is built on any path.
  Non-JSON provider error bodies are summarized, never dumped raw
  (AC2): `formatProviderError` renders HTML/other non-JSON non-200 bodies
  as `"<status>: <endpoint> answered with a <HTML|non-JSON> response
  instead of a provider error"` — JSON bodies keep the classic bounded
  status+body diagnosis. Pinned by
  `flutter_app/test/pre_sign_in_placeholder_turn_test.dart` (AC4:
  zero provider calls on sendText en/ru, sendImage, completeOnce; the
  signed-in shape still runs), the AC3 cases in
  `flutter_app/test/provider_connection_guard_test.dart` (predicate,
  reconfigure refusal, boot-restore refusal) and the AC2 cases in
  `test/providers/provider_common_test.dart`.
- ci(goldens): the label-triggered macOS golden workflow now verifies committed
  baselines before re-capturing and automatically commits changed macOS PNGs
  back to same-repo PR branches as `ai.teammate`. The `[golden-regen]` commit
  tag prevents regen loops without suppressing other CI, fork pushes are
  blocked, and the legacy `ci.yml` pixel comparison is informational rather
  than a blocking merge gate; Linux stays out of golden comparisons.
- ci(goldens): `ci.yml` auto-arms the `golden-regen` label for same-repo PRs
  whose validated diff touches app/shared paths (fork PRs keep the manual
  opt-in), restoring automatic PR-time drift repair; the arm is drift-driven,
  not one-shot — a failed informational comparison on any validated head
  removes and re-adds the label, re-running the repair on exactly that head
  (the `[golden-regen]` loop guard keeps re-arms loop-free); a red verify
  whose re-capture is byte-identical now emits a `::warning::` and uploads
  the failure diffs instead of ending silently green.
- fix(core): agent media tools no longer overheat the device or freeze the
  host UI (gh-2645). Three harness-side fixes behind one ticket:
  **cancellable tool execution** — the loop's plain-path executor call
  (supervision-excluded tools) now races the run `CancelToken`, so Stop
  settles an in-flight call that ignores its token instead of pinning the
  run forever; the abandoned call reports "tool not started or abandoned
  mid-flight". **Off-isolate media pipeline** — new
  `ImagePipelineExecutor` seam (`ProcessImageJob`/`KeepOriginalImageJob`/
  `StitchTilesJob`; only bytes/strings cross the seam): `read` and
  `inspect_image` consult the boot-published `imagePipelineExecutor`
  instead of calling `package:image` directly, so heavy decode/resize/
  re-encode leaves the UI isolate via `IsolateImagePipelineExecutor`
  (exported from `lib/io.dart`, published at CLI and flutter_app boot;
  web keeps the byte-identical inline default).
  **Back-pressure + re-read cost** — `AgentTool.maxConcurrent` lets a tool
  declare a decode budget the parallel batch executor enforces as a FIFO
  queue (`inspect_image` declares 2); queued calls abort promptly on Stop.
  The isolate executor caps concurrent decodes at 2 (the yoclip fix's
  budget), and the read tool caches the processed inline image keyed
  path+mtime+size (`ProcessedImageCache`, LRU 8) — a re-read of an
  unchanged photo costs a stat, not a full read + decode.
  Pinned by `test/agent/gh2645_stop_unblocks_tool_test.dart`,
  `test/agent/gh2645_max_concurrent_test.dart`,
  `test/tools/image_pipeline_executor_test.dart`, and
  `test/tools/read_image_cache_test.dart`.
- fix(scripts): `build_product_web.dart` now EMITS the product profile's
  `driveSync` block into the generated `product_config.{json,js}` (gh-2647).
  The generator parsed the gh-2618 block (`FaProductConfig.fromJson` →
  `FaDriveSyncConfig.fromJson`, HTTPS-gated) but never wrote it back, so a
  branded web build silently shipped `driveSync: null` and the Files =
  Drive lazy sync never wired — with zero build-time signal. The validated
  config is serialized back to its public four-field shape (`endpoint`,
  `mode`, `cacheBudgetBytes`, `maxFileBytes`) — the same one-parser,
  two-readers contract as the `drive` block above it; absent when
  undeclared, so stock profiles stay byte-stable. Validation parity: a
  DECLARED-but-invalid block (non-map, non-HTTPS endpoint, unknown mode,
  non-positive budget) now FAILS the branded build (and `--validate-only`)
  before Flutter runs — `_validateDriveSyncBlock` mirrors
  `_validateDriveBlock` — instead of the runtime's warn-and-drop. Pinned by
  the `gh-2647` group in `test/scripts/build_product_web_test.dart`
  (round-trip + desktop-parity corpus, byte-stability, invalid-variant
  matrix, failure-message shape, validate-only, runtime tamper still
  drops with a warning).
- fix(ci): the `windows-app` release-train leg dispatches `build-windows.yml`
  with its full argument set again (gh-2649). The gh-2638 explanatory
  comment block sat INSIDE the step's backslash-continuation chain, so
  bash joined `\<newline>` through the next line — a `#` comment — which
  terminated the logical line there: the dispatch ran without `--title`
  and without the `-f version` / `-f create_release=false` inputs, and
  the orphaned tail executed as the command `--title` → exit 127
  (v1.0.840, run 47579919622). The child therefore built with
  `build-windows.yml` defaults (`version=auto`, `create_release=true`),
  minted a stray auto-versioned v1.0.841 draft release, and the parent
  never attached the windows installer set — cascading the gh-1832
  required-assets assert (no `fa-setup-windows-x64.exe` → no publish)
  and the vpinned marker gate (`E_PIN_PROVENANCE_MISSING`, no
  SHA256SUMS) red. The comment block now lives above the command, and
  `test/ci_2649_windows_dispatch_continuation_guard_test.dart` pins the
  shape: the whole `dispatch_and_watch` invocation must stay one logical
  line, and NO `run:` block in ci.yml may ever carry a `#` comment line
  inside a continuation chain (the shape `bash -n` cannot catch — the
  broken script was syntactically valid).
- fix(app): the chat message list keeps the full visible history during
  streaming (gh-2651). Investigation verdict: the fa_ui list layer holds —
  the rendered list was proven stable across full streaming runs at the
  ticket's scales (30-message history, and the AC4 100+-message scale,
  both pinned in `packages/fa_ui/test/fa_chat_history_stability_test.dart`:
  mixed in-place assistant-bubble edits + tool-tile appends in one
  debounce window, frame-by-frame counts never dropping below the
  pre-stream count), so the reported yoclip_player drop lives in its
  out-of-tree adapter, not here. Two in-repo fixes behind the same
  contract: **AgentService live rows survive mid-run transcript
  rebuilds** — `rebuildTranscriptFromSession` (the over-window relief
  path runs while the agent is mid-task) cleared the transcript to
  records only, stranding the streaming assistant/thinking bubbles and
  the in-flight tool tiles; it now re-appends `liveTranscriptRows()`
  (the capture `_applyJumpedTailView` already had, hoisted onto the
  transcript facade extension — off the God class per the 2800-line
  loc ceiling). **fa_ui sync self-heal** — a diff pass that throws
  halfway used to leave `_lastSynced` diverged from the rendered
  controller list forever; the failure path now rebases the mirror on
  the controller's actual list so the next sync reconstructs instead of
  re-diffing from a stale baseline. Plus the gh-2651 diagnostic: one
  `fa_chat: stream start/end` line with the host transcript count vs
  the synced window count per stream transition. Pinned by
  `packages/fa_ui/test/fa_chat_history_stability_test.dart`
  (AC1/AC2/AC4 at both scales + E2/E3) and
  `flutter_app/test/agent_service_history_stability_test.dart`.
- fix(providers): dotted Outlook tool ids no longer reject OpenAI-compatible
  requests (gh-2653). The OpenAI Completions adapter serialized canonical
  registry ids verbatim across the wire — definitions, assistant-history
  `tool_calls`, optional tool-result names, and streamed inbound names — so
  strict endpoints answered `Function at index 18 has an invalid name:
  "outlook.read_current_item". Only a-z, A-Z, 0-9, underscores, and dashes
  are allowed.` before the model could read mail. One deterministic
  bidirectional name plan per request now covers all four crossings:
  grammar-safe names pass unchanged, dotted ids serialize to `fah1_` UTF-8
  aliases (`outlook.read_current_item` → `fah1_outlook_dread_ucurrent_uitem`),
  inbound names decode exactly once at ingestion through a reverse map
  allowlisted to ACTIVE tools (unknown/history-only names never execute),
  and a canonical↔wire collision fails locally before HTTP naming both
  canonical tools. Canonical registry keys, approvals, Settings/load modes,
  semantic messages and persisted JSONL stay dotted — pre-fix histories
  replay as aliases with no migration.
- fix(office): the outlook.* family registers only after a REAL
  `Office.onReady` (gh-2653). The builder wired the mail surface whenever
  the bridge existed, advertising callable tools before the host could
  serve them (a direct call answered `host not ready — Office.onReady has
  not fired yet`), and the js adapter memoized the failed handshake
  forever. A readiness coordinator shared by the parent and every clone
  keeps pending/unavailable sessions clean (no registry entry, no
  provider-schema entry), installs the three canonical tools exactly once
  on ready, publishes content-free status (Settings reason + agent prompt
  note), and bounds recovery to single-flight explicit Retry attempts at
  the 60-second ceiling with zero automatic retries. The early
  fire-and-forget boot handshake (issue #202) is unchanged, and a
  user-disabled outlook toggle still wins after a late install.
- fix(app): host-only products can finally sign into the network account —
  boot now ADOPTS the host app's persisted session when the product profile
  declares `hostConnection.sessionAdopt` (gh-2657). A branded host-only
  product (`channels: "host-only"` + `faNetwork` + `driveSync`) had no
  reachable in-app sign-in (every dialog entry is gated behind
  `networksVisible`), so Files = Drive stayed inert despite the host app
  holding a perfectly good session. When the wallet has no account, boot
  reads the two same-origin storage keys the host app publishes
  (shared_preferences JSON-quoting tolerated), requires a usable
  unexpired-JWT pair (drive-usable `sub`, fresh `exp`), seeds the wallet
  account (`provider: host`), and lets the UNCHANGED refresh cycle own it
  (`POST {authEndpoint}/api/auth/refresh`). Absent section or closed gate →
  stock behavior, byte-identical: no bridge read, no wallet write. Pinned by
  the `gh-2657` groups in `test/boot/host_session_adoption_test.dart`,
  `test/boot/app_boot_test.dart`, `test/network/network_session_manager_test.dart`
  and the adoption IT in `test/drive/drive_sync_wiring_test.dart`.
- fix(app): the Files surface no longer fails silently while drive sync
  awaits an identity — the drive area renders a truthful «Sign in to sync»
  affordance (`DriveSignInPrompt`, en+ru) instead of a blank panel. The
  action is the product's reachable sign-in path: the host `signInUrl` on
  host-only channels, the connection settings elsewhere. Golden-covered
  (`test/goldens/drive_sign_in_prompt_golden_test.dart`, guard-map entry).
- fix(providers): gh-2660 keyless custom providers survive roles-mode switches and the
  provider queue — a custom Local LLM saved with a deliberately empty token now pins
  `keyless` (empty credential, no secret-name probing) through `/provider`, `/model`,
  `models:` defs, Settings → Agent models, session restore and the queue, instead of a
  scoped key name no credential resolves (the old pin failed the switch, kept the
  previous provider serving — a fake token was the only workaround). The intent is
  explicit three-state (keyless / named / inheritMain): `CustomProviderEntry.keyless`,
  `TaskRoleConfig.keyless`, `MediaSlotOverride.keyless` and `ProviderQueueEntry.keyless`
  markers (optional, legacy configs keep the legacy interpretation; `keyless` +
  `keyName`/`apiKeyEnv` are hard errors), the wizard/pickers write the marker on
  empty-token saves, a failed pin rolls the previous chain back (visible error, no false
  success, no silent cross-provider request), an all-keyless queue serves instead of
  skipping, the legacy smol fallback never reuses the main connection's key for a
  keyless role, and keyless media slots serve without an Authorization header. Hosted
  presets, CodeMie cookie/SSO, host-session inherit and non-roles/headless boot keep
  their exact behavior.
- fix(model_roles): explicit provider selections now fail truthfully instead of serving another provider (gh-2661). Two mechanisms fixed. **A — atomic roles pin:** `ModelRolesResolver.setRoleChainAtomically` resolves a proposed pin through the same entry-building the live chain uses BEFORE any mutation; a failed `/provider`/`/model` pin (missing key, unknown provider) leaves config, `runtimePinned` marks, and cached wrappers untouched, and the CLI failure line names both identities (`cannot switch provider: … — still active: openai/kimi-for-coding`). Wired into `switchProvider`, the `/model` custom-definition switch, the same-provider re-pin, and the session-restore re-pin (`session_commands.dart`). **B — no skip into a keyed sibling:** queue entries written by an explicit provider/model pick carry `provider_config.selection: explicit` (`ProviderQueueEntry.selectionExplicit`); `buildProviderQueueChain` FAILS the queue build (`ConfigException`) on an unresolvable explicit entry instead of silently serving the next keyed provider (the kimi_ira masquerade). Legacy (unmarked) entries keep the documented gh-1781 skip+warn behavior — user-authored resilience queues keep transient failover; no config migration. The Flutter queue editor's picker-created entries (`_pickEntry`) mark themselves explicit; the settings-hub role pin stays eager by design (its key material can resolve from the secure store at stream time, so pick-time resolution would produce false negatives).
- fix(model_roles): a runtime failure of an explicitly selected queue entry never serves a later provider (gh-2661 AC2/AC7). The `selection: explicit` marker now rides the chain (`ChainEntry.selectionExplicit`) and the failover stream treats it as a chain terminator: the explicit entry STARTS every call (a legacy sibling never steps ahead of the selection), a death surfaces verbatim instead of advancing onto the next entry, the sticky cursor stays on the selection after a mid-answer death, and rate-limit waits out on the selection rather than switching. Legacy (unmarked) queues keep the gh-1781 failover semantics unchanged. Pinned at the stream level (zero wrong-provider request ledgers, `providers_queue_explicit_failover_test.dart`) and end-to-end with REAL `HttpServer.bind(loopback)` provider fakes carrying request ledgers: the CLI headless turn (`providers_queue_e2e_loopback_test.dart` — canary + credential reach only the selected fake; 401/missing-key failures send the sibling ZERO requests) and the app-side persistence/restart/resume path (`flutter_app/test/providers_queue_e2e_resume_test.dart` — the editor's yaml survives restart with the marker, the resumed session re-binds the real lane, a corrupted explicit queue fails the resume loudly). Merged cleanly with gh-2660's keyless-provider semantics: a keyless entry (no key anywhere on a non-default endpoint) is a legitimate provider that serves; the explicit-selection refusal applies only where a selection would otherwise be SKIPPED, and hosted catalog defaults keep the loud missing-key refusal.
- fix(cli): switches never land under a streaming run (gh-2661 AC4). `/provider` and `/model` dispatched mid-stream used to swap the live stream and append `model_change` while the OLD provider's run was still in flight — every late old-stream event landed after the new identity's record. `switchProvider`, `switchModel` (bare `/model` stays a mid-run-safe read) and the `/model` custom-definition switch now refuse with the line-mode busy note (`a run is already streaming — wait for it to settle (or Ctrl+C to stop it), then retry`), so a switch only ever takes effect between runs. Related truthfulness: a failed queue-edit reload no longer claims `live from the next turn` (the previous queue stays active and says so), and `providersQueueYamlBody` keeps the `selection: explicit` marker for explicit entries.
- feat(fa-ui): the chat transcript can now update its one streaming row
  incrementally instead of reprojecting the whole history per token
  (gh-2668). Hosts opt in by implementing the new `FaChatDeltaSource`
  capability (snapshot `revision` + broadcast `Stream<FaChatDelta>` of
  `append`/`update`/`remove`/`batch`/`reset` envelopes with stable message
  ids); `FaChatScreen` then drives the transcript through the new
  `FaChatTranscriptSynchronizer`, which after the initial snapshot applies
  single-row deltas through an O(1) id index — no whole-list mapping,
  projection, hashing, or prefix diff on the streaming path, and
  instrumentable via the new content-free `FaChatHost.onDeltaDiagnostic`
  events (operation type, revision, row id, row counts, timing — never
  message text). The revision handshake queues events that arrive during
  the snapshot read, drops already-applied revisions idempotently, and
  recovers from unknown ids, revision gaps, or malformed deltas through
  exactly one fresh snapshot (bounded — no reset storm); `reset`
  re-baselines across session switches, `batch` carries history paging and
  compaction, and notice runs regroup with run-local recomputes only.
  Hosts without the capability keep the legacy whole-list snapshot path
  with identical rendering (all existing suites pass unchanged), and
  seeded randomized parity tests (20 scripts × 60 operations) pin the
  delta path to the same ordered transcript as the snapshot path —
  including notice-run splits/merges, replays, and gap recoveries.
- fix(app): the product_web generator now EMITS `hostConnection.sessionAdopt`
  into `product_config.{json,js}` — gh-2659 taught the parser and the boot
  adoption, but `scripts/build_product_web.dart`'s `_publicHostConnection`
  serialized only `sessionBridge`, so the web runtime (which reads ONLY the
  emitted profile) saw `sessionAdopt: null` and the adoption never fired on
  web. The declared block now rides the emitted profile verbatim (storage +
  accessKey + refreshKey, the three public fields of
  `HostSessionAdoptConfig`); an absent block stays absent — stock profiles
  are byte-identical. Same emitter gap and fix shape as gh-2647 (driveSync,
  gh-2648). Pinned by the `gh-2672` group in
  `test/scripts/build_product_web_test.dart` (declared-block round trip,
  adopt-less absence, invalid-block rejection before Flutter).
- docs(network): document that the device-WS lifetime is capped by Cloud
  Run's request timeout (platform behavior, not idleness — activity does
  not extend the link, close arrives as 1006 without a close frame), why
  periodic 1006 reconnects are expected, and that only 4001/429 are
  actionable close signals. Measured 2026-12-06/07: exactly ~300 s link
  lifetime with the default `timeoutSeconds: 300`; the service now runs
  with `--timeout=3600`.
- fix(network): presence frames now carry each agent's `dmPub` (additive
  wire field) via `PresenceEngine.dmPubFor` ← `DeviceRegistry.dmPubOf`,
  wired in the CLI connector and the app. Before, presence agents carried
  only `{address, name, state}`, and the server's wholesale
  `ApplyPresence` write replaced the agent row with a keyless one on
  EVERY presence frame — wiping the dmPub delivered by roster PATCHes and
  failing every phone DM with `no roster dmPub` (2026-12-07, all devices,
  all clients). The server now also merge-preserves the key, so this is
  defense-in-depth: even replace-semantics peers cannot strip it anymore.

- fix(network): presence decoding now preserves `agentDmPubs` on received
  frames (matching the send side), and snapshot evaluates the key delegate
  once per agent instead of repeating it for present keys.
- fix(app): device enrollment no longer crashes on the web shell with
  `Unsupported operation: Platform._operatingSystem` — the enroll call and
  the fallback device-name computation now use `'web'` and skip
  `Platform.environment` under `kIsWeb`. Previously My devices on the
  browser build showed the raw unsupported-operation error instead of
  enrolling (2026-12-07).
- fix(network): a standalone CLI presence now writes ONLY its own session
  roster row — no whole-catalog fan-out, no cross-session retractions, and
  `stop()` marks only its own session offline instead of ALL ~800 catalog
  sessions. fa_network applies roster rows last-write-wins per device with
  no publisher identity, so every standalone CLI (used whenever the daemon
  is unreachable) could wipe the daemon's live rows: `offline` +
  `networks=[]` deletes the row and the daemon's no-op filter never
  re-sent it. This was the root cause of live sessions and their names
  (`network_poc`, `goal_builder`) vanishing from the phone roster
  (2026-12-07). The connector daemon remains the single catalog owner.

- fix(network): subagent sessions no longer appear in the network roster
  (owner 2026-12-07): the daemon filters `isSubagent` rows out of every
  upsert and authoritatively retracts rows published before the filter
  (offline + networks=[] deletes them server-side), so the phone's
  session/agent list shows real sessions only.

- fix(network): presence heartbeat frames now stamp each session row's
  `networks` (daemon and standalone CLI). Before, EVERY heartbeat wrote
  `{id,state}`-only rows with networks=[] and the server's last-write-wins
  apply hid the sessions from every network on read — the second publisher
  behind the invisible live sessions was the daemon's OWN WS presence
  (fa_network trace 2026-12-07). Server-side merge (fa_network 2bbdb00)
  preserves stored fields on empty input; this client fix makes the wire
  itself honest so new sessions are visible even before the first rich
  roster PATCH.

- fix(network): roster and presence session titles are clipped to the
  server's 64-Unicode-codepoint display limit (with an ellipsis), including
  long session names and cwd-folder fallbacks; previously one overlong
  title could reject the whole session row.
- fix(cli): the connector daemon logs its selected session-catalog root and
  emits an explicit Full Disk Access warning when macOS privacy protection
  forces the App Group fallback. The launchd daemon was observed receiving
  `EPERM` on a directory listing; this is an operational access failure,
  not a roster-title serialization failure.

- fix(network): uncatalogued live sessions now publish their cwd folder as
  the roster title when no display name is available, instead of making the
  app render `CLI · <folder>`; daemon and standalone `stop()` also publish
  an offline row for those sessions so they cannot remain ghost-live.
- fix(network): standalone WS presence heartbeats now expose only the CLI's
  own session, matching REST PATCH ownership rather than overwriting every
  daemon-owned session state every heartbeat.
- fix(app): the 'Reconnecting — messages will send when back' banner no
  longer flashes on EVERY DM chat open. A fresh NetworkSession starts
  offline for the first connect (~1 s), so the ungated banner appeared on
  each open and disappeared right after (owner report 2026-12-07). The
  banner is now grace-gated: it shows only after 3 s of CONTINUOUS
  offline, and never when the link recovers inside the grace window.
  Layout and the once-visible banner are unchanged (goldens green).
- feat(cli): cubes now isolate agents for A/B runs — the session store
  (`~/.fah/sessions`) is unreachable and `<cwd>/.fah/cubes` plus the loaded
  manifest are read-only inside any cube, whatever the manifest grants
  (fs tools, the policy engine and the macOS/Linux kernel profiles).
- feat(cli): new `spec.agentTools` allow/deny narrows the agent's tool set
  while a cube is active; the L1/L2/L3 presets ship level surfaces (L1 local
  tools + `session_search`, L2 adds web and subagents, L3 everything).
- fix(cli): `fa connector restart` restarts an installed and active managed
  daemon via `launchctl kickstart -k` or `systemctl --user restart`.
  Manual and automatic binary updates, pub-global activation, the macOS zip
  fallback, and `install.sh` now invoke the NEW executable's restart command
  after replacing it. Stopped or unmanaged daemons stay stopped; a restart
  failure is disclosed as a warning without failing the successful update.
- feat(shell): declare shell identity and syntax contract at spawn (gh-2691)
  — `ShellFlavor` gains `cmd`: on Windows the interpreter behind the `bash`
  tool is pinned by the spawn code itself (`LocalShell._childCommand` spawns
  `cmd /c`), so the probe no longer answers `unknown` there
  (`windowsSpawnShellFlavor()`), the one-shot runtime guidance teaches the
  cmd.exe contract (`%VAR%`, bare `cd`, quote mangling through the spawn
  layer, `where`/`findstr`/`dir` instead of POSIX coreutils,
  `powershell -Command` escape hatch), and a new spawn-time shell-facts
  section (`shellFactsPromptSection`, prompt sources
  `prompts/cli/shell_facts_cmd.md` / `shell_facts_posix.md`) composes into
  the system prompt at boot from the env's `ShellFlavorReporting`
  capability — a fresh session knows its shell before the first command
  instead of discovering cmd.exe semantics through command failures.
  `unknown` keeps rendering nothing (honest silence); POSIX hosts keep the
  gh-2497 contract unchanged.
- perf(chat): cache resolved Markdown styles by immutable `ThemeData`
  identity and font size instead of rebuilding them for every visible text
  bubble. On the 100-row delta/history profile suites this reduced total
  instrumented time by 24.5% and `ChatMessageTile.build` time by 54%;
  allocated memory stayed within measurement noise.
- perf(chat): production local, relay and network-channel services now publish
  incremental `FaChatDeltaSource` events with stable row ids and explicit
  reset/batch boundaries. Assistant and thinking tail updates inspect one row
  and copy no snapshot list; relay transcript reads no longer copy the full
  message list. Includes real 100-history/100-token mobile coverage.
- fix(chat): jump-to-message follows the stable row ids the delta publisher
  binds. A positional `msg-<index>` target resolves to the live row key before
  the key pass (the index-fraction pass is the mount fallback, not the landing),
  and a loaded row id is no longer mistaken for a record id — the byte-offset
  record seek silently dropped it.
- fix(drive): a second signed-in device now sees the chats Drive already
  holds. The Files = Drive wiring pulls once right after it resolves
  (previously the first pull only ran on a Files-surface open, focus or the
  60 s timer) and publishes `DriveSyncWiring.remoteContentReady`; the
  session manager subscribes to it through `externalContentChanged` and
  drops its cached listing plus notifies listeners, so the boot listing
  that ran against the passthrough namespace («0 persisted sessions»)
  catches up without an app restart. Wired at every manager construction
  site — boot restore, the empty-manager home and the setup connect flow.
- fix(drive): the refresh covers EVERY pull, not just the boot one:
  `DriveSyncController.contentPulled` fires once per settled pull (focus
  arm, Files-visible cadence, `synchronize`) and the wiring forwards it to
  `remoteContentReady`, so a chat created on another device mid-session
  appears without a restart.
- fix(factory): `.github/workflows/ai-teammate.yml` maps the `ZAI_CODE_KEY_1`
  fallback slot into the factory call. The reusable factory workflow passes
  the declared `ZAI_CODE_KEY_1..5` secrets verbatim into the run step, and an
  unmapped declared secret resolves empty — so the gh-1381 fallback key never
  reached fa-repo legs: the gh-2703 dev leg (2026-12-08) ran with a
  weekly-exhausted `ZAI_CODE_KEY` demoted to the tail, no slot appended, and
  a rate-limited kimi head. Only the provisioned `_1` slot is mapped; add
  `_2.._5` mappings if/when those secrets appear (empty = "no fallback").
- fix(compaction): a structured fold is no longer treated as a context
  boundary for resume calibration pricing (gh-2710). Only a classic
  compaction — or a complete walk to the file head — vouches for a
  provider report; a mid-chain tail whose newest boundary is a structured
  fold (`compact_checkpoint` / hidden range) now resumes unmeasured
  (`budget=none`) instead of pricing the report against the short slice
  after the fold, whose collapsed denominator clamped the overhead ratio
  at the x4 ceiling and drove pass-after-pass re-compaction of a healthy
  session. When a context does open, the report is priced against the
  projection the request really carried (`Session.projectPathMessages`:
  classic transform + hidden markers + checkpoint text), not the raw
  records of the span.
- fix(compaction): the same completeness rule now decides which loaded
  usage anchors survive the projection (`Session._staleUsageAnchorEntryIds`)
  — a mid-chain path whose newest fold is structured vouches for no anchor,
  so the app and embedded hosts stop deriving the overhead calibration from
  a report whose request carried the history the residency window dropped
  (the same phantom, reached through `AgentState.messages`). Such a turn is
  priced on the honest heuristic until the first live reply re-anchors it.
- ci(tests): the AC5 session-search budget gate measures steady state instead
  of a single cold run — 10x untimed JIT warm-up, median of 5 timed runs per
  attempt, gated on the min of 3 attempt medians (the wrap gate's PR #1785
  rule) with scripted-clock pins for contention and genuine regression.
  The single-shot gate red'd the v1.0.859 tag train twice at the same SHA
  (21.6ms / 24.8ms vs the 16ms budget) while the steady state sits ~4-8x
  under budget.
- ci(release): every tag train now WAITS (bounded) for the macOS app set
  before it signs + publishes — the daily build-macos pre-stager stopped
  losing the publish race every day (gh-2718: releases shipped the Windows
  app daily but no macOS DMG, and latest-mac.yml — the macOS in-app
  auto-update feed — degraded with the download page). A new ci.yml
  `macos-app` leg probes the draft for the 13-asset set
  (`scripts/release_macos_app_assets.sh`), adopt-watches an in-flight
  build-macos run read-only (gh-1903) or dispatches one pinned to THIS tag
  (gh-2637 precedent), and release-provenance's pre-publish window covers
  the attach — the DMGs ride the signed SHA256SUMS like every other fa-*
  asset. A miss is a LOUD red (`macos-app-gate`), never the green
  RELEASE_GATE_PUBLISHED_SKIP that shipped nothing; DMGs deliberately stay
  out of release_required_assets.txt, so a dead fa-m5 still only delays
  the train, never holds the CLI/web/extension publish hostage.
- fix(network): named long sessions kept rendering as folders in the device
  session list. Live presence now pages for the name (`resolveSessionName`)
  instead of reading only the resident tail, and the session exit mirrors the
  resolved name into the listing index after the last shutdown append.
- fix(network): a connector whose launchd process is denied the macOS App
  Group store no longer publishes `~/.fah/sessions` rows as this device's
  catalog (wrong sessions, folder labels that "jump"); it degrades to live
  sessions only. Grant Full Disk Access to the installed `fa` to restore the
  persisted catalog.

- fix(app): the Devices session list kept its first-frame order forever, so
  the live conversation could sit under an idle `dmtools` row. Live sessions
  now rank above the frozen layout (sorted by activity among themselves);
  offline rows keep their positions, including a live row's remembered slot
  when it goes offline again.
- feat(network): DM agent rows from `GET /api/inbox` now carry `unreadCount`
  and `dmChannelId` through the inbox projection; Chat entries keep the thread
  id (`ChatListEntry.dmChannelId`).
- feat(network): opening a DM agent in Chats (or from a device session/agent
  row in Devices) sends `PATCH /api/channels/dm:…/read` with the last seen
  `envelopeId` (or `{"all": true}` without history) and clears the row badge
  immediately. The server cursor is authoritative: the next inbox read
  recomputes `unreadCount`; no local counter is kept.
- feat(network): Devices session and agent rows render the server-computed
  unread badge (live and local rows included); channel behaviour is unchanged.
- ci(release): the macOS build-macos lanes retry the `--config-only` pass
  when the SwiftPM generated-floor bump skips (gh-2726: one skipped bump in
  the v1.0.864 no-sandbox pass floored the generated package at 12.0, the
  gh-1814 min-platform gate failed closed, the whole producer reddened, and
  the train published without the 13-asset macOS app set). The bump is a
  per-invocation flake — a silent `xcodebuild -showBuildSettings` read
  inside `SwiftPackageManager.updateMinimumDeployment` whose failures are
  swallowed (the same job's pass 25 minutes earlier landed 14.0). New
  `scripts/build_macos_config_pass.sh` drives config-only + the gate and
  re-runs the pass ONLY on the gate's generated-floor signature (3 attempts;
  each pass re-rolls the read, the migration early-returns on an
  already-migrated pbxproj); exhausted retries still fail loud through the
  gate — fail-closed preserved. Wired into the build-macos.yml release lane
  and `flutter_app/scripts/build_macos_nosandbox.sh`; behavior pinned by
  test/build_macos_config_pass_retry_test.dart (fixture tree + stubbed
  flutter, no macOS needed).
- ci(release): the assert-builtin-skills gate prewarms the sqlite3
  native-assets hook cache through the shared composite instead of the
  legacy 3-attempt script (gh-2729: a ~8.3-minute GitHub release-download
  brownout exhausted the legacy budget — 3 attempts × 60s ≈ 3.5 min — in
  BOTH v1.0.865 desktop build jobs at the gate, the dispatched producer
  died before any build minute was spent, and the train published without
  the 13-asset macOS app set; the gh-2718 gate red'd loudly per contract).
  The gate was the last CI caller riding the retired budget that gh-2105
  already documented as below the measured storm class. The composite
  (8 attempts, exponential backoff ± jitter ≈ 10-minute window,
  status-gated, sha256-verified into the hook's own reuse cache) is the
  contract every other CI leg already rides; best-effort inside it keeps
  the gate's fail-closed shape — the verify run still executes the hook,
  so a cache miss after the full budget reds the leg exactly as before.
  The legacy `sqlite3_hook_prewarm.dart` keeps ZERO CI callers and
  survives as a standalone, unit-tested fetcher. Wiring pinned by
  test/ci_sqlite3_hook_prewarm_guard_test.dart AC3/AC7 (guard flipped
  first — RED — then the action: GREEN).
- ci(release): the tag train's `macos-app` draft-wait job can actually SEE
  the draft it waits on (gh-2733, [ci-red] v1.0.866): the job's token held
  `contents: read`, GitHub hides draft releases from read-only tokens, so
  every `gh release view` probe of the still-draft release answered 404,
  `probe_release` classified it rc 3 "draft pending", and `judge()` silently
  computed a full-set miss — the final-wait loop spun with zero output from
  the child's success (03:20:04) until the job's 200-minute
  `timeout-minutes` cancelled it (run 48448247255, job 148831409538), the
  publish was delayed ~2 h, and the run filed a ci-red although the release
  shipped correctly (the dispatched build-macos child — its own token has
  `contents: write` — had attached the full 13-asset macOS set to the draft
  at 03:18:59, and the post-publish gate passed on the now-published
  release, which a read token CAN see). The permission now rides the
  gh-2637 windows-app precedent (`contents: write` — the elevation exists
  solely for draft visibility; the job never writes repository content), so
  the "already-attached" exit, the adopt-watch win and the post-dispatch
  "attached" verdict all fire at the first poll. Draft-window waiters are
  pinned by `test/ci_2733_macos_app_draft_visibility_guard_test.dart`
  (guard flipped RED on `contents: read` first, then the permission flip
  GREEN).
- ci(release): the build-mobile Android release lanes (store/god flavor
  APK matrix + the AAB fastlane lane) build through the new shared
  bounded-retry composite `android-gradle-build-retry` (gh-2736: the
  2026-12-11 play leg red'd on ONE transient Maven Central 429 that hit
  a mid-build KGP-marker download — Gradle treats the 4xx as fatal and
  disables the repository for the rest of the invocation ("Repository
  MavenRepo is disabled due to earlier error"), so
  `:app_links:compileReleaseJavaWithJavac` died resolving the flutter
  embedding, the flutter tool's single 100ms re-entry failed inside the
  same rate-limit window, and the store-APK job failed while its AAB and
  god-APK siblings on other runners built green on the identical commit).
  The action rides the window out (3 attempts, 60s/120s pre-attempt
  backoff ≈ 3 min of ride-out; each attempt is a fresh Gradle invocation
  with a clean resolution state over the warm artifact cache) and fails
  loudly when the budget is spent — the same valve gh-1655/gh-1757/
  gh-2072 installed for the NDK, CMake and sqlite3-hook downloads and
  #726/gh-1310 for pub resolution; Gradle-driving builds were the last
  unretryable mid-build network path in the mobile leg. Wiring pinned by
  test/ci_android_gradle_retry_guard_test.dart (flipped RED first — both
  ACs red on the bare run-steps — then the action: GREEN); the
  gh-1655/gh-2072 guards learned the `with.command:` shape so the
  pre-install/prewarm ordering keeps its meaning.
- feat(network): a selected **remote** device in the Devices pane now has a
  **Remove device** overflow action (confirmation dialog → `DELETE
  /api/devices/{id}` through the account JWT → roster refresh); the own
  device keeps Rename only so a pane cannot revoke its own live socket —
  another device can remove it. The selected avatar strip's accent capsule
  moved to the **right** edge in every strip (Devices, Networks, local-folder
  sessions), facing the content column; goldens updated.
- fix(web): the network OAuth popup now closes after the grant even though
  the proxy redirect leaves it cross-origin — the `popup.closed` probe is
  unreliable under COOP (Chrome: "policy would block the window.closed
  call"), so `_completeGrant` / `close()` call `popup.close()`
  unconditionally with a defensive catch; `_isUsable` remains only for the
  polling path.
- test(devices): pin the clock on the seven Devices-page widget tests the
  v1.0.871 ci-red run (gh-2740) caught: their fixtures are stamped
  2026-11-12 and the Devices page drops sessions inactive for more than
  the 30-day `deviceOfflineSessionRetention` — on the CI date 2026-12-12
  the fixtures crossed the retention boundary, the idle/offline rows
  were classified as expired and dropped from the tree, and the
  `sessionRow:*` finders failed in both `flutter test` shards (Quality
  gate + Advance vpinned marker red as downstream stamps). The retention
  itself is intended, tested product behavior; the tests now pass
  `now:` to `DevicesPage` (the same seam the dedicated TTL tests
  already pin), so the suites stay deterministic on any run date.
- feat(chat): the selected avatar in every identity strip (Devices,
  Networks, Local folders) now wears an **accent frame around the avatar**
  instead of a separate vertical capsule/bar; the frame keeps a fixed
  54×54 outer box so selection never shifts the avatar. Local-folder
  session rows now expose the same vertical **⋮** actions menu as the
  chat list — always visible on compact hosts and on hover/focus on
  desktop — wired to the existing Rename/Delete session actions with the
  deletion confirmation. Device and chat overflow icons are vertical too.
  Goldens regenerated and reviewed.
- fix(network): deleting a grouped machine from Devices no longer sends
  the synthetic `machine:<host>` id to `DELETE /api/devices/{id}` (the
  owner's 404); every real member enrollment is revoked instead.
- fix(network): aggregate agent chats use the server's friendly session
  title and device label, with a short UUID fallback instead of full
  hashes; reconnects reset the roster no-op baseline so session titles
  are republished after a server deploy.
- feat(app): a product rail `balance` entry shows the live host balance in
  the wide rail and in the narrow More sheet. `HostBalanceController` reads
  `{hostConnection.baseUrl}/balance` with the adopted host session (the JWT
  stays in Dart), and the row is the top-up action — it opens the host
  purchase page. Stock profiles render nothing and never fetch.
- fix(app): product rail Material icons (`sell`, `vpn_key`, …) now also
  reach the narrow bottom navigation, which renders `Icon(destination.icon)`
  and never consulted `iconWidget` (product apps showed a generic glyph).
- feat(app): product-bundled JSR apps (`bundledApps`) seed into the stock
  Apps store, and product rail `app` entries accept an optional `title`
  that is preserved in the emitted web runtime profile and used as the
  rail / narrow bottom-navigation label before the app manifest loads.
  `railDestinations(includeProductApps: true)` exposes product rail apps
  in the narrow bottom navigation, and `present: true` opens them in the
  standard Apps presentation.
- feat(site): document first-class Linux support across the capability matrix, install guidance, and headless server/CI FAQ; simplify hero downloads and improve mobile matrix and card readability.
- fix(site): hide the empty Benchmarks section and navigation link until real ledger results are rendered.
- fix(compaction): one post-fold basis (gh-2759) — a durable windowed
  checkpoint is now the single live-and-resumed context basis. The
  structured engine builds its `RecordSeqIndex` branch-complete
  (`RecordSeqIndex.branchComplete`: below-window `_appendedBelow`
  records join the resident window in stable order), so covered records
  the resident window does not hold resolve aliases, ledger entries and
  receipt counts — a standalone checkpoint that really summarized N
  records can no longer report `summarizedCount == 0` and log as
  `no-op`. The session projection uses the same branch-complete basis,
  so live markers (`covers:` ranges, hidden indexes) render what a
  resume renders. The anchor curation gains the fresh-boundary rule: on
  a mid-chain path, a fold appended this open resets every usage anchor
  at or before its newest boundary — per-open freshness no longer
  vouches a pre-fold anchor against the post-fold projection — while
  genuine post-boundary anchors keep the gh-2237 exemption. The CLI
  no-op predicate never classifies a written checkpoint pass
  (`structured·ckpt`, `structured·ckpt-escalation`, `structured·hand-over`)
  as a no-op even when the estimate stayed flat. Together: the stale
  pre-fold basis can no longer gate a spurious second summarizer while
  the prompt pre-flight holds input busy.
- fix(task): `task_cancel` now stands a settled child down (gh-2761) — a
  `completed` child whose inbox still held unread mail used to resurrect
  forever via the wake-on-mail sweep while cancel only ever answered
  "already completed". Cancel on a terminal row (tool and `/tasks cancel`)
  now cancels any in-flight wake-run, drains the pending inbox mail into
  the host-visible `read/` log (undelivered, never lost) and tombstones
  the row `aborted`. Mail to a stood-down child is refused UNDELIVERED in
  every address shape — the bare child id AND the mailbox form
  (`<prefix>/<childId>`, which used to bypass the refusal and could
  trigger the detached headless wake of the cancelled session) — so no
  mail, wake, `task_send` or `task_resume` can lift the stand-down. A
  stand-down tombstone also outranks the cancelled wake-resume's settle
  (the row stays `aborted`, never flips back to failed-resumable), and
  `task_status` renders `running via mail wake` for a queued-mail
  resurrection so a zombie loop is visible as such.
- fix(providers): `finish_reason: repeat` is a catalogued non-replayable
  repetition loop (gh-2763). A new `FinishReasonClass.nonReplayable`
  entry (exact normalized `repeat` only — speculative aliases stay
  unknown under #312) is final for the answer: the shared replay
  predicate (`finishReasonClassReplays`, positive allowlist
  `transient|unknown`) drives the transient ladder, the mid-answer
  wrapper, the model-roles fallback and the queue classifier, so a
  provider-stopped repetition loop makes exactly ONE answer attempt —
  no same-context retry, no resume anchor, no key/model rotation, no
  queue advance — and the structured verdict reaches the host verbatim.
  The failed partial is quarantined from model-bound context: the next
  answer request rides a content-stripped twin
  (`quarantineRepetitionPayload`), and summarization prompts serialize
  the turn as a fixed one-line marker so the compaction fold's hide
  bookkeeping still removes it. The console renders a repetition-loop
  category (`provider stopped a repetition loop (finish_reason:
  repeat); the partial answer was not replayed`) — never a connection
  failure, exhaustion story, raw SSE/JSON, or provider payload. Over
  the compaction trigger the post-run pass runs under an explicit
  failed-turn framing (`recovering context after a failed repetition
  turn` → `context recovery complete; original turn failed`); below it
  the turn simply ends failed. The turn status stays error throughout,
  headless exits non-zero even when recovery succeeds, and no synthetic
  `continue` or original-prompt resubmission ever fires.
- fix(ci): the `hostile-env` leg budget clears the leg's measured wall
  (gh-2769). The v1.0.881 tag run (49451824971) red'd the release gate:
  `Hostile ambient env` was killed by its own `timeout-minutes: 15` at
  15m11s mid-suite with every completed test GREEN — the full
  non-integration suite measured 13m15s–13m19s on the very same commit
  (runs 49408912138 / 494761525), only ~11% headroom, and the tag
  fan-out's checkout/pub-get/LFS variance tipped past the wall. The
  Quality gate followed (`a leg is cancelled (hostile-env)` — the leg is
  a PACKAGE leg), the publish chain was skipped, and the vpinned advance
  correctly refused an unsigned release (`E_PIN_PROVENANCE_MISSING`).
  The budget is now 25 (~1.9x the wall, gh-1778 doctrine band) and the
  watchdog keeps `hostile-env` in `needs` so a kill landing after the
  scan still gets its one-shot retrigger (the gh-2389 invariant, same
  hole gh-2455/gh-2538 closed for their legs). Guard:
  `test/ci_2769_hostile_env_timeout_guard_test.dart`.
- fix(ci): the `Hostile ambient env` leg runs SHARDED, not on a growing
  fixed timeout (gh-2773). The leg re-ran the entire non-integration
  suite (`dart test --exclude-tags integration`, 17,358 tests as of
  PR #2770) in one unsharded `ubuntu-latest` job, so its wall grew
  monotonically with the suite and gh-2769's emergency 15 → 25 budget
  bump was palliative — the next cap hit was a matter of time. The leg
  now follows the proven test-core template: `hostile-shards` (matrix
  0..3, `ubuntu-24.04-arm`, the poisoned ambient env verbatim on every
  shard) selects files through the SAME weekly-rebalanced manifest
  (`scripts/test_shards.json` + `shard_files.py` runtime bin-pack, so a
  new test file lands in exactly one shard with no list maintenance),
  wraps the run in the #2331 `load_drop_retry.sh` heal, and the
  `hostile-env` fan-in keeps the ONE required check context (name and
  job id unchanged — quality-gate and watchdog wiring untouched),
  failing the leg loudly when any shard is not green and green-skipping
  out-of-scope diffs in seconds. Per-shard budget is the derived,
  documented 20 (test-core's degraded-cache doctrine number for the
  same suite, minus hostile's coverage tax) — the interim 25 is gone;
  the leg's wall now scales with shard count, not suite size. REG-1
  teeth: the fan-in runs `check_shard_durations.py --shard-prefix
  hostile-` over the four shard reports (budgets `hostile-0..3` seeded
  at 630 s in `scripts/test_shard_budgets.json`, down-only ratchet, a
  breach auto-files the `duration-budget-hostile` issue even when every
  test is green) and `assert_shard_manifest.py --exclude-tag
  integration` re-proves union-equality with the old single-job
  enumeration, zero overlap, no integration leak. Guards:
  `test/ci_2773_hostile_env_shard_guard_test.dart`,
  `test/ci_2773_hostile_shard_manifest_test.dart`,
  `test/ci_2773_hostile_classifier_fastpass_test.dart`; the gh-2769
  guard evolves to the new structure (not deleted).
- fix(ci): the shard duration-budget gate scopes its "budgeted shard did
  not run" check to its own namespace (gh-278). Run 49784021566 red'd
  BOTH shard-budget gates with every wall comfortably green: gh-273's
  hostile-env sharding shares `scripts/test_shard_budgets.json` (pty
  `0..2` @ 420 s + hostile `hostile-0..3` @ 630 s) and each gate saw the
  OTHER leg's budgets as shards missing from its own reports — the pty
  gate failed on `hostile-0..3`, the hostile gate on `0..2`. The
  auto-filed issue's measured-wall and slowest-test tables were EMPTY
  because no shard breached anything. The gate now ports
  `--shard-prefix` (gh-273) onto main and the did-not-run check only
  enforces budgets the gate's own namespace could have written (prefix +
  bare digits, or its own report stems); `--update-budgets` likewise
  only writes its namespace's keys. Replay of both gates on the red
  run's real downloaded artifacts exits 0 — the gate's green path closes
  the auto-filed issue per the law.
- fix(outlook): accept either official Office initialization handshake. The
  real JS adapter now races `Office.onReady()` with `Office.initialize`
  under the existing bounded attempt, preserving/restoring the previous
  initialize handler. Hosts that deliver initialize while the Promise stays
  pending can therefore reach ready and install `outlook.*` tools instead of
  timing out after 60 seconds with no mail surface.
- fix(release): correlate the macos-app adopt-watch by producer tag. The
  daily build-macos pre-stager is dispatched on `main` and derives
  latest-tag+1 itself, so with overlapping tag trains the ref-blind
  adopt-watch could spend its whole bounded window on a producer that
  would never deliver to this train's tag (gh-2792, run 4996821771: train
  v1.0.890 watched the daily child build v1.0.891 for 155 of its 200
  minutes, then dispatched into a remainder no ~160-min fa-m5 child fits —
  the release published without the macOS app set and the gate redded).
  `release_macos_app_assets.sh` now reads each candidate's derived tag
  from its `Derive version` job log (`Using manual version: vX` /
  `Previous tag: … → auto-increment to vX`): only a producer deriving this
  tag is adopt-watched; a foreign or dead producer (failed version job)
  stops blocking the dispatch immediately; an undetermined one (log not
  yet observable) keeps a bounded grace (`FA_ADOPT_UNKNOWN_MAX_POLS`,
  default 8 polls). The macos-app bound moves 200 → 360 with #351 sizing
  (own-child server-side worst 335m + margin; realistic foreign-remainder
  + own-child ≈ 320m). The gh-2718 contract's selftest is now wired into
  the static gates (it was referenced in comments but never executed in
  CI) with new ACs: foreign-producer poll-1 dispatch, ours-producer
  adoption preserved, undetermined grace, dead producer.
- fix(extension): fa-extension artifacts now carry their real source
  version (gh-2794). `scripts/build_browser_ext.sh` gained a single
  version-resolution step
  (`scripts/ext_release_version.py`): release builds stamp the workflow
  tag (`ci.yml build-extension` now passes
  `--release-version "${GITHUB_REF_NAME}"`; `v1.0.78` → `1.0.78`),
  non-release builds derive a deterministic git identity
  (`git describe --tags --long --dirty`: exact tag stays `1.0.78`,
  commits ahead map to `1.0.78.5`, a shallow/tagless checkout uses the
  declared `0.0.0` fallback with the reason in `version_name`), and the
  resolved identity is stamped into the ONE staged manifest that both
  `build/fa-extension.zip` and `build/fa-extension/` derive from — no
  more permanent `0.3.0` in shipped zips, no zip/unpacked skew. Failures
  (malformed/overflowing tag, dirty release tree, ambiguous describe)
  fail the build before any packaging or upload; the source manifest
  keeps its placeholder + dev key (both still stripped at packaging).
- feat(memory): make durable entries addressable and correctable through the
  agent tools. `memory_add/search/list` now print the stable `id=...`
  (`MemoryEntry.toolLine`); new `memory_update` calls the package's
  `updateRecord` and keeps the id, replicating a same-id upsert for project
  scope; `memory_delete` accepts exactly one of `id` or exact normalized
  `text` (package `deleteRecordByText`, tombstone per id); `memory_list`
  supports `all`, `scope` and any-of `tags`; `memory_search` supports the
  same scope/tags filters. The ordinary `sensitive` tag is the interim
  marker for private facts until flutter_agent_memory 0.2.6 adds the
  first-class flag (package reads both, no data migration). Owner feedback
  2026-12-17 — see flutter_agent_memory#6 for preview/duplicate-honesty,
  merge and retrieval phases.
- fix(compaction): receipts keep ONE measurement basis per run — a fold
  append that resets the usage anchors no longer re-prices the survivor
  unanchored × calibration (the `375654 → 256632 ok=true` fiction that
  looped compaction forever); the provider-earned basis carries forward
  and `basisReadTokens` reports the signed basis switch, and a ladder
  ending still over the trigger exits with a named exhaustion reason.
- feat(voice): voice2voice live mode over the active chat agent — new pure-Dart
  `fa_voice` package (VAD, smart end-of-turn, barge-in, sentence chunker,
  transport-neutral live session), OpenRouter STT/streaming-TTS adapters in
  `fa_llm`/`lib/src/voice`, `voice` model role + reused ASR/TTS media slots,
  thinking-level selection in the Flutter model picker, `/voice` live mode in
  the CLI, and a Gemini-Live-style overlay pinned over the active chat session
  in the Flutter app (steers transcripts into the ONE active agent; TTS
  streams back with barge-in).
- fix(voice): show a guided voice-model setup card when the ASR/TTS media slots
  are not configured (with direct ASR/TTS model pickers and a voice-models
  action, never an implicit fallback provider), and collapse duplicate local
  session ids in the chat list so creating a session in a folder no longer
  trips the Sliver child-order assertion.
- fix(voice): auto-stop the Flutter app microphone take on a real pause
  (`VoicePauseDetector` + macOS/iOS AVAudioRecorder metering), auto-listen
  again after the agent finishes speaking, show a guided ASR/TTS model setup
  card (with direct pickers, no implicit active-provider fallback), sniff
  speech MIME types so macOS/iOS AVPlayer plays streamed reply bytes, and
  collapse duplicate local session ids in the chat list.
- fix(voice): keep the live overlay and TTS alive across session-manager
  notifications (only a real session switch tears voice down), queue all
  reply sentences so each one is spoken and flush the final fragment on
  turn completion, retry auto-listen while the agent is still streaming,
  persist thinking-level choices from the quick model chip, and send
  explicit `reasoning_effort: none` to AIIN-compatible models when thinking
  is off so they stop reasoning by default.
- fix(voice): prefetch TTS synthesis for queued sentences in parallel while
  the previous sentence plays (playback stays ordered), sanitize noisy ASR
  transcripts (`<|speaker:0|> [noise]` never steers the agent), and restore
  the saved `thinkingLevel` on boot so the model picker rung really applies
  to the next call.
- chore(voice): add millisecond timing logs across the live pipeline (record,
  STT, first assistant delta, TTS enqueue/request/response, play start/done,
  audio set_source/resume) and log the effective model thinking/reasoning
  state on reconfigure and session start, so the end-to-end voice latency
  budget and thinking-off resolution are visible in the console.
- fix(voice): keep live voice audio playing across: tab switches (the shell owns
  the VoiceLiveService bound to the active chat session instead of the tab's
  ChatScreen disposing it); make mic-tap barge-in stop TTS immediately (reset
  the pending speak chain, abort the active agent run through
  `VoiceChatInterrupt`, drop stale assistant deltas until the next steer);
  log mic-tap, pause-end silence and total recording time so tap barge-in and
  end-of-turn delay are visible.
- feat(voice): play OpenRouter-compatible TTS progressively from chunked
  `response_format: pcm` responses (MediaGateway.speakStream wraps each
  32 KiB PCM segment into a WAV chunk so playback can start before the whole
  clip finishes; falls back to mp3 when a provider rejects pcm; caches the
  full wav); log the resolved STT model/base URL (the legacy
  `WhisperTranscriber` class is the OpenAI `/audio/transcriptions` wire
  adapter, the actual model comes from the transcription media slot, e.g.
  `aiin/aiin_transcribe`).
- fix(voice): play each TTS sentence as one gapless WAV instead of 32 KiB
  PCM chunks (per-chunk `audioplayers.setSource` added ~100 ms of dead air
  at every boundary and made speech choppy); start a sentence's TTS request
  only after the previous sentence's first audio arrived (parallel first
  requests contended at the gateway: first audio 2.0–3.6 s vs 1.4 s
  sequential); strip stray leading `m<digits>` markers from spoken text.
- perf(voice): split long sentences at natural clause punctuation
  (`,` `;` `:` `—`) once they reach 95 chars (`SentenceChunker.softChunkChars`)
  so a 220+ char first sentence no longer blocks TTS on its full synthesis
  (log: 3.88 s first audio for a 220-char first chunk); short sentences keep
  one WAV, long ones get natural comma pauses between clause WAVs.
- feat(voice): when the `transcription` media slot is set to "Same as main
  connection" (`useMainConnection`), live voice skips separate STT and sends
  the recorded audio straight to the active chat session as an audio content
  block (`AudioContent` → OpenAI-compatible `input_audio`); the chat bubble
  carries a `[voice message]` caption. Requires an audio-capable main model
  (current `aiin/aiin_flash` route rejects `input_audio` with 404; use an
  audio-capable provider/model).
- fix(voice): quiet-room noise no longer triggers a 2 s empty recording —
  `VoicePauseDetector` now defaults to a higher speech gate (0.35), a
  300 ms minimum voiced duration and a clear 0.45 peak, and logs
  `voiced_ms`/`peak` with the pause event.
- feat(voice): live voice now runs a dedicated voice-chat subagent on the
  `voice` routing model; it only speaks and sends heavy tasks to the main
  agent through the `send_to_main_agent` tool (system prompt included).
  Its own dedicated "Voice chat" settings section picks the routing model,
  TTS and ASR with the same provider→model flow as the other model settings.
- feat(voice): an assistant reply containing `[[END_VOICE_CALL]]` ends the
  live call; the marker is stripped from visible text/TTS and the audio
  message prompt tells the model how to end a call.
- feat(chat): voice messages render as an inline audio player in the user
  bubble (no more raw `[voice message]` bubbles); the internal voice prompt
  instruction is stripped from the visible transcript.
- fix(voice): an empty/error voice turn no longer leaves the overlay stuck in
  Thinking — the session returns to listening and surfaces an actionable
  "model returned no answer / check audio input" error; the voice subagent
  aborts a stalled run after 25 s.
- fix(voice): an unconfigured `voice` routing role now falls back to the
  chat's CURRENT model, not the yaml default role (which could be a
  non-audio model and make direct audio hang).
- feat(ui): voice buttons redone — the composer now has a circular waveform
  "Start voice chat" button (accent while active); the live overlay is a
  compact call bar with settings gear, mute, waveform + mic, and a red
  end-call button; golden updated.
- fix(voice): voice chat uses the configured `voice` router model from the
  Voice chat settings whenever it is pinned (store or yaml); only an
  unconfigured role falls back to the current main model.
- feat(ui): live call bar shows the assistant avatar and an elapsed-call
  timer; voice chat button/overlay restyled; golden refreshed.
- fix(voice): reasoning-only voice router endpoints (e.g. `meta/muse-ember-1.1`)
  now get `thinkingLevel: minimal` instead of `off` (which the endpoint
  rejects with 400), and voice errors are logged (`[voice] error ...`).
- fix(ui): the live call bar now sits ABOVE the composer input (not as a
  top overlay); golden refreshed.
- feat(voice-settings): Voice chat now shows Speed slider, 2-column voice
  cards with preview play, and Language selector (persisted on the `audioTts`
  slot override: `voiceSpeed`, `voiceLanguage`, `voice`); ElevenLabs presets
  added; voice/language are wired into the live session config.
- fix(voice): when the voice routing model rejects raw audio, the live
  session retries the SAME turn through speech-to-text instead of dying with
  "no answer" (meta/muse-ember-1.1 accepts text/reasoning but not audio).
- feat(voice-agent): the live voice subagent registers in the session's
  SubagentManager (`voice`), sends work to the main agent via the messaging
  fabric (`agent_message`, not a user chat bubble), and polls its own inbox
  so main-agent replies are spoken back to the user.
- feat(voice-settings): the Transcription picker now offers "Same as voice
  router model" — copies the `voice` role's endpoint/model (e.g.
  google/gemini-3.1-flash-lite) with the audio chat-completions wire.
- fix(voice): `send_to_main_agent` now both records an agent message in the
  fabric and injects an attributed `from voice: ...` turn into the main chat
  (visible + wakes the main agent even without the inbox watcher); the voice
  prompt forbids claiming a hand-off without an actual tool call.
- fix(providers): text-only models no longer receive `input_audio` from old
  voice messages in session history — `downgradeUnsupportedAudio` replaces
  audio blocks with an omission placeholder, and a provider audio rejection
  retries once with all audio downgraded (fixes OpenRouter 404 "No endpoints
  found that support input audio" on the main chat after a voice call).
- fix(voice): AIIN managed speech alias (`aiin/aiin_speech`, `ain_speech`) and
  pcm/wav-only TTS providers no longer fail live TTS with HTTP 400
  `response_format "mp3" is not supported`: managed alias requests omit
  `response_format` and sniff/wrap the returned wav/pcm; OpenAI-compatible
  TTS retries `wav`/`pcm` when the provider rejects the requested format;
  `speakStream` tries pcm→wav→mp3 and saves with the honest extension.
- fix(voice): managed AIIN speech alias retries with the server-routed
  default voice when the saved TTS voice is stale from a previous model
  (e.g. ElevenLabs `sarah` -> provider 400 "Request contains an invalid
  argument"); verified against `aiin/aiin_speech` directly.
- fix(voice): the managed `ain_speech` alias always leaves `voice` empty
  (server-routed default) — saved/argument voices from other TTS models are
  not sent, so a stale `sarah` can no longer cause a 400.
- feat(voice): voice subagent now has `agent_directory` and `agent_message`
  (parent main shown, "you" = `<prefix>/voice`), carries a compact snapshot
  of the current main-session context in its system prompt (refreshed each
  turn), and delegates to main as an explicit agent-message envelope telling
  the main agent to reply with `agent_message(to: "voice")` (a normal chat
  reply is not delivered back).
- perf(voice): live TTS sentence requests start in parallel (ordered playback
  preserved), and a short first exclamation/question (`Привет!`) is merged
  with the next sentence (minFirstChunkChars=12 in the app) so it is not
  followed by a multi-second TTS gap.
- perf(voice): cap live TTS concurrency at 2 (`VoiceLiveConfig.maxConcurrentTts`):
  the 4-sentence reply in the 21:04 log fired 4 parallel AIIN `ain_speech`
  requests, contended, and pushed first audio to 29 s (queue waits 29/42/54/59 s);
  with the cap the first two start together and the rest follow in order.
- feat(voice): finished live calls append a Grok-style `voiceCall` row to
  the chat history (waveform icon, title from the first user utterance,
  duration, expandable transcript); stored as a `voice_call` custom record
  and replayed on session load.
- feat(voice): trim leading/trailing silence before STT. Native mic recording
  moved from AAC `.m4a` to PCM16 WAV 16 kHz mono (macOS/iOS `fah/mic`), and
  `trimWavSilence` (fa_voice, pure Dart) cuts silence to 120 ms pre-roll /
  250 ms post-roll in `VoiceLiveService._finishRecording` — a take is no
  longer sent with seconds of leading silence (`record done bytes=...
  raw_bytes=...`).
- fix(voice): replay `voice_call` cards in EVERY transcript rebuild path
  (external-append watch rebuild, paging, reproject), not only on session
  load — the live card added on call end was wiped by the watch rebuild;
  transcript lines are selectable and carry a copy-transcript button.
- fix(voice): sanitize assistant text before TTS (`sanitizeSpeechText`):
  `...`/`…` becomes a comma pause instead of being read as three dots,
  Markdown bold/code/links/bullets are stripped.
- fix(voice): a voice-router model picked in Settings now applies to the
  voice subagent. The app roles resolver snapshots its role map at service
  init, and an already-open call kept the model it started on; `_resolveLeg`
  pushes the live `task_models.json` override into the resolver
  (`setRoleChain`, new `removeRoleChain` on clear) and `_adoptVoiceLeg`
  switches the live subagent before the next turn.
- feat(voice): Grok-style voice-call conversation card in the chat history
  (`voiceCall` row): header (`graphic_eq` title · duration, thumbs, open),
  inline user/assistant bubbles, header tap opens `FaVoiceCallDetailPage`
  with the full call transcript and a per-turn replay button (TTS through
  the host speech backend). New widget test `voice_call_card_test`.
- fix(voice): render `voiceCall` rows through the custom projection
  (`chat_message_projection.dart` had no `voiceCall` case, so the card
  fell back to a plain system text row); strip the `[voice from user]`
  attribution from call titles/turns (new + replayed records); skip
  punctuation-only TTS chunks (`.`) so ellipses split by the streaming
  chunker are never spoken as a standalone mark; log the recorded call.
- feat(voice): voice-call history entry is now a collapsed one-line row
  (`waveform · title · mm:ss`); tapping opens the call as an ordinary chat
  session (`FaVoiceCallDetailPage` now renders stock `ChatMessageTile`
  bubbles with the existing copy/speak action buttons). `plainSpeechText`
  also normalizes ellipses for replay.
- feat(voice): one REAL child session per voice call — the voice agent now
  creates a `voice-<ts>` subagent JSONL (`agent: subagent`, `parent`), flushes
  its messages, attaches the session to the `voice` handle, and the
  `voice_call` record carries `sessionId`; tapping the history row opens that
  session through the host's normal session-open path (`FaChatHost.openSession`
  wired by the wide shell) instead of the custom full-screen route (kept as
  fallback for old records). The voice session has its own context limit
  (`voice.contextWindowCap`, default 200000, main session keeps the full
  model window); the compact main-session snapshot is precomputed while the
  user is still recording; closing a call ALWAYS runs a forced end-of-call
  compaction so the final digest remains in the child session.
- feat(voice): AIIN streaming speech protocols (docs.aiin.by): STT realtime
  WebSocket (`/v1/speech-to-text/realtime`, `input_audio_chunk` with
  base64 PCM16 16k, `commit_strategy=manual`, `partial_transcript` /
  `committed_transcript`) routed from `WhisperTranscriber` whenever the
  transcription endpoint is `ain/ain_transcribe_stream` on aiin.by; TTS
  WebSocket (`/v1/text-to-speech/stream`, `session.update` → `text.delta` →
  `text.done`, binary PCM24k frames + `audio.done`) used by
  `MediaGateway.speakStream`/`speakCached`/`speak` for `ain/ain_tts`
  endpoints (wrapped to WAV for playback/cache). Transport is injectable
  (`AiinWsConnector`) with conditional IO/web connectors; tests use an
  in-memory fake.
- fix(voice): AIIN streaming detection accepts the settings catalog aliases
  (`ain/aiin_speech` → canonical stream model `ain/ain_tts`,
  `ain/aiin_transcribe` → realtime STT) as well as the docs names
  (`ain/ain_tts`, `ain/ain_transcribe_stream`); verbose `[voice] AIIN ...`
  connect/event/frame/close logs for live verification.
- feat(voice): explicit **Voice transport** choice (`Auto` / `Streaming` /
  `Non-streaming`) in the TTS and transcription model pages, persisted as
  opt-in `streaming: true|false` on the slot override (`media_models.json`);
  null keeps auto-detection. AIN host auto uses the AIIN WebSocket with
  canonical docs models (`ain/ain_tts`, `ain/ain_transcribe_stream`); the
  settings aliases are the double-i provider/model ids
  (`aiin/aiin_speech`, `aiin/aiin_transcribe`). Streaming forces WS,
  Non-streaming forces HTTP.
- fix(voice): AIIN realtime STT is ElevenLabs-compatible — client sends
  `message_type: input_audio_chunk` (not `type`), server events accept
  `message_type`/`type`/`event`, raw event frames are logged (bounded),
  error frames without a type are detected, and any streaming failure logs
  the exact error and falls back to the batch `/audio/transcriptions`
  endpoint instead of freezing the call.
- feat(voice): true realtime STT during recording — `MethodChannelAsrApi`
  exposes `recordingPath` (macOS/iOS) and tails the live WAV PCM16 stream
  (`AsrLivePcmSource`); the AIIN ElevenLabs-compatible WebSocket
  (`AiinRealtimeStSession`) opens when recording starts, receives PCM chunks
  while the user speaks, and commits on stop for a fast final transcript
  (turn-based WAV upload remains the fallback on error/unsupported
  platforms). Live TTS (`speakStream(liveChunks: true)` for the voice path)
  yields one playable WAV per AIIN PCM frame immediately instead of buffering
  the whole sentence until `audio.done`; frame logs include `at_ms`.
- feat(voice): Handy-style 32 ms live STT framing — `AiinRealtimeStSession`
  sends 1024-byte PCM16 chunks (512 samples = 32 ms, matching Handy's
  default Silero VAD frame; Earshot uses 16 ms) with a 20 ms file poll so
  chunks stream at audio cadence; AIIN `partial_transcript` is surfaced live
  in the voice overlay transcript chip via `onPartial` → `_onLivePartial`
  (cleared when a new recording starts), then replaced by the committed
  transcript on stop.
- fix(voice): streaming TTS sends ONE request per assistant turn —
  `VoiceStreamingTtsClient.streamsWholeText` is implemented by
  `_GatewayVoiceTts` when the `audioTts` slot uses the AIIN streaming
  endpoint; `VoiceLiveSession` buffers the assistant turn text (end-call
  marker filtered) and calls `synthesize` once with the whole reply instead
  of per-sentence requests, removing cross-sentence TTS contention and
  choppy joins. Non-streaming TTS keeps sentence splitting.
- feat(voice): `/break` interrupts current TTS playback and a live playback
  position is passed to the voice subagent. `VoiceLiveSession.playbackStatus()`
  reports speaking/elapsed_ms/pending_segments/current_text; the session
  parses a leading `/break` command from assistant deltas (stripped from
  visible text, handles split deltas), cancels in-flight TTS, clears the
  sink and immediately speaks the rest as a new utterance. The voice
  subagent's system prompt includes `## Current playback position` before
  every turn, instructs the model to start with `/break` when it wants to
  cut in, and asks it to use natural linking words/connectors in speech.
- chore(voice): keep the voice-subagent system prompt English-only — linking
  words guidance now uses English examples ("well", "look", "by the way")
  and tells the model to use the natural equivalent in the spoken language.
- feat(voice): voice subagent gets the main agent's available tools (bash,
  read/write/edit, web_search, task, …) layered under its voice-specific
  `send_to_main_agent`/`agent_directory`/`agent_message` tools, with the
  same approval gate and secret redaction attached. The prompt now allows
  direct/background tool use and requires a natural linking phrase before a
  tool call; `AgentVoiceChatBridge` flushes assistant text on MessageEnd (not
  only AgentEnd) so the linking phrase reaches TTS while the tool runs,
  including before a multi-step tool batch.
- feat(voice): voice-mode `bash` is wrapped background-only — the schema
  drops the foreground/background choice and every call forces
  `background: true`, returning a job id immediately (`bash_job` inspects or
  stops it); synchronous shell runs are unavailable to the voice agent.
  Prompt also forbids Runglish: speak one clean language, and when combining
  is needed use a natural Russian sentence plus English technical words
  verbatim instead of hybrid/transliterated forms.
- feat(voice): AIIN TTS voices from `GET /v1/audio/speech/models` — the
  media voice picker now lists `auto` + the 15 BlueV3 speaker names
  (`maya, noa, lily, tamar, shira, yael, emma, sara, adam, daniel, david,
  jonathan, ethan, michael, ariel`) for `aiin/aiin_tts`/`ain/aiin_speech`
  instead of OpenAI voices, and `aiinVoiceName` preserves those names
  (plus `ru`/`en` language-forcing values) instead of collapsing them to
  `auto`; unknown legacy voices still fall back to `auto`.
- feat(voice): reuse persistent AIIN TTS WebSockets across live replies —
  `AiinTtsSession` keeps the `text.done → audio.done` stream open for the
  next phrase (with lazy reconnect after cancel/error/close) and
  `MediaGateway` keeps a 2-slot pool so sentence prefetch concurrency is
  preserved while sequential replies skip the 0.5–0.8 s handshake to
  `api.aiin.by`; the live session closes the pool on dispose via
  `VoiceTtsLifecycle`. Tests cover same-socket phrase reuse, gateway pool
  reuse/close, and protocol ordering.
- fix(voice): remove hardcoded AIIN voice lists — the media picker now fetches
  the voice enum from the endpoint's public `GET /audio/speech/models` and
  clears legacy out-of-provider values (e.g. `alloy`); `aiinVoiceName` passes
  the configured name through (no speaker set in code). The generic TTS hint no
  longer suggests `alloy`.
- fix(voice): coalesce small AIIN TTS PCM frames (the server now streams ~8 KB
  frames) into ~3 s WAV batches before playback — one `audioplayers`
  `setSource` per 0.17 s frame caused ~300 ms stutters; large legacy frames
  still play immediately (first audio stays ~0.4–0.7 s with the reused WS).
- fix(voice): end-of-call voice-child digest is a `branch_summary` instead of
  classic compaction, so reopening a call still shows the full transcript and
  past messages under the digest card; prompt now explicitly forbids Markdown
  in voice mode and asks for one consolidated main-agent message per task;
  provider-phase steering interrupts are logged (`[Fa] steering interrupt …`)
  to explain `finalizeAssistant … aborted, contentBlocks=0` from mid-stream
  voice/mail steering.
- fix(voice): honour the live-call speed slider — `voiceSpeed` now reaches
  playback via `FaChatHost.playSpeechAndWait(..., speed:)` /
  `FaSpeechPlayback.setPlaybackRate` (0.5×–2.0×; audioplayers requires the
  rate after resume). Chunk playback skips the redundant `stop()` when the
  previous chunk ended naturally (was ~130–200 ms per boundary), the first
  AIN TTS batch yields at 48 KB for faster first audio while later batches
  stay 144 KB — smooths the remaining stream gaps.
- feat(voice): new `packages/fa_stream_audio` package (`fah/stream_audio`
  method channel): one continuous PCM16 player per utterance —
  macOS/iOS `AVAudioEngine` + `AVAudioPlayerNode` + `AVAudioUnitTimePitch`
  (pitch-preserving speed), Android `AudioTrack` `MODE_STREAM`; `push`
  enqueues frames without restarting playback, `drain` waits for all queued
  frames, `stop` is barge-in; `VoiceStreamingAudioSink` in `fa_voice` lets
  `VoiceLiveSession` enqueue every TTS chunk then drain once; hosts without
  the channel (web/older) fall back to the chunked `FaChatHost` path.
- fix(voice): AIIN STT live interruption hang — the batch fallback maps the
  streaming alias (`ain/ain_transcribe_stream`, `aiin/aiin_transcribe_stream`)
  to `aiin/aiin_transcribe` (the batch endpoint rejects `*_transcribe_stream`
  with `model_not_transcription`), a live STT error before `finish()` is
  marked handled instead of surfacing as an unhandled async exception, and an
  interrupted turn cancels its in-flight live STT socket before the next
  recording connects (avoids server `model busy: a stream is already active`).
- fix(voice): streaming PCM clicks — live chunks arrive RIFF/WAVE-wrapped
  (the chunked fallback needs the header); `pcmPayloadFromChunk` strips the
  44-byte header before `PcmStreamPlayer.push`, so the native graph no longer
  plays header bytes as PCM at every boundary (raw PCM passes through).
- fix(voice): live STT silence/empty stalls — the realtime STT commit waits
  at most 5 s (was 45 s) before falling back to the batch transcript;
  empty/whitespace live transcripts log and return to listening instead of
  leaving the call in `thinking`.
- fix(voice): background shell-job settle notices no longer wake the main
  chat for jobs the live voice agent started/cancelled — `ShellJobEntry`
  records `ownerSubagentId` from the zone-scoped subagent at start
  (`runWithSubagentScope` in the voice child run); `AgentService` routes an
  owned job's settle notice to the voice subagent via
  `shellJobOwnerSettleHandler` instead of `sendText` (which started a fresh
  main turn on exit `-15`); `bash_job stop` suppresses the settle notice
  when the stopping agent owns the job (its inline result already reports
  the exit), keeping the notice for a different agent's stop.
- fix(voice): wire the live-STT commit timeout through
  `_GatewayVoiceStt.startStreaming` (5 s; the earlier change missed the
  call site, so a silent/short utterance still waited the 45 s default
  before the batch fallback — the «опять завис» log ended at `commit=true`).
- fix(voice): the main agent can answer the live voice subagent —
  `agent_message` keeps an absolute `<ownSessionPrefix>/<child>` mailbox
  verbatim when the child is not in this process's registry/directory (the
  Flutter app's `<prefix>/voice` mailbox lives in another process sharing the
  session repo); previously truncated-prefix matching reported "ambiguous id
  prefix" and the status reply never reached voice.
- fix(voice): live-STT fallback no longer re-opens a one-shot realtime stream
  (another 45 s stall): `_GatewayVoiceStt.transcribe` passes
  `preferBatch: true` to `WhisperTranscriber` (which maps the streaming alias
  to `aiin/aiin_transcribe`); live commit timeout lowered to 4 s.
- fix(voice): when the assistant starts speaking while a listening take is
  still open (tool call finishing after the first sentence), the take is
  cancelled — previously the mic recorded our own TTS and transcribed it back
  as a fake user turn.
- feat(voice): `[[IGNORE]]` control tag lets the live voice agent stay silent
  on speech clearly not addressed to it (background chatter, someone talking
  to another person — e.g. «жду» meant for someone else, or an echo of its
  own previous speech): the system prompt and `voiceLiveControlInstruction`
  instruct the model to reply with exactly the marker and no tool calls; the
  live session strips holds/tag across deltas, suppresses TTS, skips the
  empty-answer error and returns to listening. Tests cover split marker.
- feat(voice): voices are per MAIN session agents, and can coexist — the
  shell keeps one `VoiceLiveService` per session (`_voiceLives` map), so a
  call launched from session A stays bound to A (its `main`, its child call
  session/history, mailbox `<A>/voice`) while a call from session B runs
  alongside it; switching sessions no longer stops the background call; a
  shell-owned chat screen no longer tears down its per-session controller.
- feat(voice): voice agents are discoverable and can talk to each other —
  `VoiceChatSubagent.start` registers its `<sessionId>/voice` mailbox in the
  shared fabric with capability `fa.voice` and heartbeats it on the inbox
  pump; the voice system prompt/tool description explains that peer voices
  (`<otherSessionId>/voice`) have their own main sessions/histories and are
  addressable via `agent_message`; incoming peer mail is no longer labelled
  as "from the main agent".
- feat(voice): AIN TTS voice catalog is fetched for the Voice chat settings
  (`GET /audio/speech/models` → voice cards/picker; previously AIIN showed
  only the fallback `auto` card because no hardcoded list exists).
- feat(voice): per-session voice override — `MediaModelsStore` persists
  `voiceSessions` (voice / speed / language per main session); the live
  overlay now carries the session's own Voice picker and Speed slider (with
  a reset-to-global-defaults affordance once overridden) — NOT the shared
  settings page, where only the global default voices stay; the live
  service resolves session tuning over the global `audioTts` slot (voice
  resolved per TTS phrase, speed via the audio sink, language for STT), so
  two sessions' voice agents can speak with different voices while global
  settings stay the default.
- feat(voice): listening waveform redesigned after YoLoIT's assistant arms —
  smooth Catmull-Rom sine curves with layered glow, centre-bright edge-fade
  gradient and amplitude driven by the normalized mic level; the animation
  phase advances on each mic-meter poll (`VoiceLiveService.wavePhase`), so
  the wave travels while listening without a wall-clock ticker (goldens stay
  deterministic: `voice_live_wave_arms`).
- fix(voice): long TTS replies could stall silently in the speaking state —
  the macOS `fah/stream_audio` `AVAudioPlayerNode` underran when the next
  TTS chunk arrived later than the 1 s first chunk and an `isPlaying` guard
  skipped `play()`, leaving queued buffers unrendered and `drain` pending
  until the call was closed (70 s stall observed); `push` now restarts the
  engine/player when starved.
- feat(voice): Grok-style session voice UX — the live voice bar stays lean
  (no inline Voice/Speed fields); the gear opens a floating popover above
  the bar with the Speed slider, a two-column scrollable voice-card grid
  (selected card highlighted with check badge, per-voice sample preview
  when published), a Language selector and compact Voice models / Reset
  links. All values are session-scoped (`VoiceSessionSettings`), including
  `auto` language override handling; goldens: `voice_live_voice_settings_popover`.
- feat(voice): Voice Chat is now a native Flutter panel app
  (`voiceChatPanelAppId` / `VoiceChatPanelApp`, resolved by the shell panel
  host — no JSR engine). Starting voice from a chat composer opens the
  right-docked panel instead of pushing chat messages up; the inline overlay
  is no longer mounted in `ChatScreen`. The panel is a Teams/Zoom-style call
  surface: a "Voice agents" roster (one agent per main session, live status
  + roster navigation through `VoiceAgentsHub`), a call stage with avatar,
  YoLoIT-style waveform, state/timer, transcript/assistant bubbles and
  start/mute/speak/settings/end controls, and per-agent Grok-style settings
  popover (voice/speed/language) writing that session's own
  `VoiceSessionSettings`. Closed panels keep calls alive in the shell hub;
  panel goldens: `voice_chat_panel`.
- fix(voice): Voice Chat is hosted through the SAME presented-app pipeline
  and chrome as JSR apps (including 2048) instead of the gh-2620 dock header:
  `MessengerAppPresentation` gains an optional `nativeBody`, `JsAppView` can
  mount a native Flutter body under its existing panel chrome (no JSR engine
  booted), and `JsAppPanelChrome` supports hiding JS-only permission/reload
  actions plus a host overflow entry. The Voice Chat app now gets the exact
  1:1 app header/behaviour — leading minimize, icon+title, expand/pin/close
  + ⋮ overflow, full screen, pin, minimize/restore, running-apps dock and
  quick-apps chooser. Legacy persisted `voice_chat` dock placements are
  closed on restore; `VoiceChatPanelApp`/panel-registry wiring removed.
  New golden `voice_chat_app_chrome` locks the shared header.
- fix(voice): the Voice Chat stage no longer clips transcript/assistant
  bubbles with `maxLines: 3` + ellipsis — long replies wrap and scroll in
  full inside the call stage.
- feat(voice): Teams-style Voice Chat follow-ups — the agent roster is now
  a responsive grid of call tiles (2/3 columns, live waveform + running-tool
  badge + folder/status) when multiple agents exist; folder basenames and
  custom session names are shown for each agent (`voiceAgentTitle` falls
  back to the project folder); tool calls are visualized in the selected
  stage (running/failed/done rows with tool name, argument digest and result
  preview) and in the grid tile; two live voice agents no longer race the
  native microphone — `VoiceAgentsHub` parks non-selected agents and a
  process-wide mic lease serializes recording/releases waiters
  (`voice_live_mic_lease_test`); the Grok-style voice picker cards were
  redesigned as compact rows with initials, trait, selected check and
  preview button (no more empty tall boxes). Updated goldens:
  `voice_chat_panel`, `voice_chat_app_chrome`,
  `voice_live_voice_settings_popover`.
- fix(voice): in a multi-agent Voice Chat the *non-speaking* agents must
  keep listening while one agent talks. `VoiceAgentsHub` no longer parks
  every non-selected agent's microphone; all active agents enter the mic
  lease and wait as listeners. When a service enters
  `VoiceTurnState.speaking`, it cancels its own take and drops its mic
  lease/waiter so the next waiting agent immediately records the speech
  (the speaking agent is effectively muted for its own TTS). Selection in
  the call grid is now UI-only and no longer silences other agents.
  `voice_live_mic_lease_test` covers: two active agents, one recording +
  the other waiting (no `busy` error), A finishing its take -> B starts;
  A enters speaking -> B keeps recording; switching selection keeps B's
  mic. Added status handling without the old "In call" park state.
- feat(voice): call tiles now embed per-agent mini controls — mute/unmute
  (mic icon, active when muted), end call (red hangup) for active agents,
  and start call for idle agents; the `VOICE AGENTS` grid header carries a
  compact `Mute all` / `Unmute all` toggle (`hub.toggleMuteAll`) covering
  every active agent. `VoiceLiveService.setMuted` mutes a recording take
  immediately and resumes auto-listening after unmute; hub exposes
  `allActiveMuted`. Updated `voice_chat_panel` golden and tests.
- fix(voice): theme-color audit for the new call controls — destructive
  mute/end buttons now use `colorScheme.onError` on `colorScheme.error`
  (was `onPrimary`), selected agent tiles pair `primaryContainer` with
  `onPrimaryContainer` text, and the voice settings popover shadow uses
  `colorScheme.shadow` instead of hardcoded `Colors.black`. Regenerated
  voice goldens.
- fix(voice): **multi-stream TTS playback** — the `fah/stream_audio`
  channel had one global native player, so two live voice agents appended
  their PCM frames into one sequential queue (and one agent's `start`
  stopped the other's graph), making their speech sound chopped/sequential.
  `PcmStreamPlayer` now carries a `streamId`; Dart sinks get a unique id per
  agent; macOS/iOS `StreamAudioHub` keeps one `AVAudioEngine` per stream
  (mixed concurrently by the OS/engine) and Android keeps one `AudioTrack`
  per stream. Legacy payloads without `streamId` still stop all streams.
  Updated `pcm_stream_player_test` (independent stream ids). Also fixed the
  mic-start race: `VoiceLiveService` uses a `_micRequest` epoch + manual
  flag so a pending `startRecording` is cancelled/stopped cleanly when the
  agent enters `speaking` or is muted/stopped, and it no longer errors or
  leaks the mic lease (which could leave every agent deaf).
- feat(voice): **per-agent playback pause/resume + stop** — each voice
  agent can now pause its TTS playback (audio buffered in Dart, no native
  Android track deadlock; other agents keep talking), resume it (buffered
  chunks flush in order), or stop the current response entirely (drops
  queued speech and returns the session to listening). Added `pause`/`resume`
  to `PcmStreamPlayer` and the `fah/stream_audio` native channels
  (macOS/iOS `StreamAudioHub`, Android per-stream `AudioTrack`). UI: mini
  roster tiles and the stage control bar carry pause/resume and stop
  buttons (`voice-agent-pause/stop-<sid>`, `voice-chat-pause/stop-<sid>`),
  tile/stage status shows `Paused`. Refreshed `voice_chat_panel` /
  `voice_chat_app_chrome` goldens and extended panel test.
- feat(voice): **multi-agent room prompt + labeled transcript + barge-in**
  — `VoiceLiveSession` now emits `VoiceLiveSpokenEvent` for each utterance
  that actually starts playing. Every active `VoiceLiveService` registers
  in a process-wide room; a spoken line is broadcast directly to the other
  active agents as `[voice agent "<folder>"] <text>` (folder label, never a
  session hash), so peers hear each other even with headphones and without
  acoustic mic capture. `AgentVoiceChatBridge` keeps that label instead of
  adding `[voice from user]`; `VoiceLiveConfig.transcriptFilter` plus
  `_looksLikePeerEcho` drop acoustic STT echoes of peer speech. The voice
  system prompt now gets a fresh `## Live voice agents in this call` roster
  (title/folder/state/muted) every turn and explicit anti-loop rules:
  peer lines are not user lines, don't ack goodbyes («на связи» etc.),
  reply `[[IGNORE]]` to farewells/own echo, answer peers only for direct
  questions/actions, don't duplicate speech via `agent_message`. User
  barge-in heuristic: while a listener records over a speaking peer, a live
  STT partial that does not match the speaker's text pauses all speaking
  peers automatically (`pausePlayback`). Tests: voice mic-lease direct
  delivery label, subagent prompt roster/loop rules, bridge label
  passthrough; fa_voice 62 pass, app voice tests 24 pass.
- fix(voice): **barge-in no longer false-pauses speakers; pause/resume
  recover cleanly** — the live-partial echo check compared word tokens, so
  ASR splitting a spoken word (`поздороваюсь` → `по здоровой`) looked like
  a user interruption and left the speaker paused forever. New
  `voice_room_echo.dart` matches compact (space-free) character bigrams +
  common-prefix ratio, tolerating partial words and garbled STT; echo is
  never a barge-in. Confirmed barge-in now calls `stopPlayback` (stops the
  current reply and returns the speaker to listening) instead of leaving a
  persistent `paused` state. Manual pause/resume restores speaking state
  and cancels any listening take before resuming; a paused speaker may take
  the microphone as a listener so the user can always interrupt the other
  agent when one is paused. Tests: new `voice_room_echo_test` (log cases),
  mic-lease pause/resume; app voice tests 27 pass.
- feat(voice): **single-agent barge-in + unfinished-phrase continuation**
  — while an agent speaks, `VoiceLiveService` now runs a barge-in mic monitor
  (`_startRecording(bargeIn: true)`): live STT partials matching the agent's
  own spoken text via `looksLikeSpokenEcho` are ignored; a non-echo partial
  stops playback (`VoiceLiveSession.interrupt`) and keeps recording the user,
  so interruption works in a one-agent call too. `VoicePauseDetector` silence
  raised to 1.8 s, and while an agent is `thinking` a continuation monitor
  records the user again: the first real partial aborts the current request,
  and on silence the transcript is sent through
  `VoiceLiveSession.continueTranscript` → new optional
  `VoiceContinuationChatBridge.continueUserText` → `VoiceChatSubagent`
  merges the continuation into the last user message and restarts that same
  turn (stale partial assistant output removed). Bridge/fake/test coverage:
  new continuation test (merged user text, single user message), fa_voice 62
  pass, bridge 5 pass, app voice tests 23 pass (incl. pause/resume).
- feat(voice): **interruption context + stream control tool** — when the
  user interrupts (single-agent barge-in monitor, multi-agent barge-in,
  manual stop/mic barge-in), the host remembers what the agent was saying
  (`_assistant` / currently spoken text) and decorates the next user
  utterance via `VoiceLiveConfig.transcriptDecorator`:
  `[voice interruption] Your previous speech was interrupted … while you
  were saying: "<text>"` + the user utterance + explicit instructions
  (continue from the exact stop point without repeating / stop-wait →
  reply `[[IGNORE]]` / new topic → drop old answer and handle the new
  request). The UI transcript stays clean; `AgentVoiceChatBridge` keeps
  `[voice interruption]` unprefixed and `submitTranscript(..., userUtterance:
  false)` keeps peer speech undecorated. Added `voice_stream` tool
  (pause/resume/stop) to `VoiceChatSubagent` wired to the service playback
  controller; prompt documents interruption context, `/break`, `[[IGNORE]]`
  and `voice_stream`. Tests: fa_voice transcript decorator (63 pass),
  bridge `[voice interruption]` passthrough (5 pass), subagent
  voice_stream tool + prompt (24 app voice pass).
- fix(voice): **soft voice interruption + microphone-transcript prompt** —
  barge-in no longer stops the speaking agent's audio stream immediately:
  the stream keeps playing while the user's phrase is recorded, the next
  model input carries `[voice interruption]` and the prompt tells the agent
  to act (`[[IGNORE]]` for "continue", `voice_stream stop` + `[[IGNORE]]`
  for "stop/wait", `/break` + new answer for a new request). The prompt now
  states that user lines are automatic speech-to-text transcripts from the
  live microphone and that the subagent is a voice agent. Self-echo
  detection was hardened for long spoken sentences with ASR typos (e.g.
  `AX5` vs `AX55`), removing the leading echo before barge-in/final
  checks via `stripLeadingVoiceEcho` (edit-distance prefix alignment with
  character-budget mapping to whole words); the barge-in monitor retries
  when the mic lease is momentarily still held. This fixes both the false
  self-interruptions and the miss of a real user interruption mixed with
  the agent's own echo.
- fix(voice): **real barge-in stops playback + echo-tolerant transcript
  alignment + TTS ducking** — pure self-echo partials (including long
  sentences with ASR substitutions like `ICB-база` vs `ai_kb` and
  `Айкби` vs `ai_kb`) are now fully recognized as echo by word-aligned
  matching in `stripLeadingVoiceEcho`; mixed echo+user transcripts yield
  the user's remainder (`стоп подожди`). A detected user barge-in stops
  the agent's current playback again so the microphone/STT can hear the
  user instead of only the agent's own voice. While the barge-in monitor
  listens during speech, TTS playback is ducked to 35% via new
  `PcmStreamPlayer.setVolume` (macOS/iOS `AVAudioPlayerNode.volume`,
  Android `AudioTrack.setVolume`); volume restores on barge-in/stop.
- feat(voice): **AEC + Silero VAD barge-in (pipecat/livekit model)** —
  macOS microphone capture now runs through `AVAudioEngine` input with
  `setVoiceProcessingEnabled(true)` (VoiceProcessingIO acoustic echo
  cancellation) and writes the same 16 kHz PCM16 WAV stream for batch/live
  STT; recording level/RMS is computed from captured frames. Live voice
  barge-in is driven by `VoiceVadDetector` (pipecat 4-state QUIET/STARTING/
  SPEAKING/STOPPING machine with confidence + RMS volume gates, 64 ms start
  and 200 ms stop windows) fed by Silero VAD v5 ONNX (`assets/models/
  silero_vad.onnx`, `onnxruntime` plugin): speech onset ducks playback,
  confirmed speech stops playback and records the user's utterance; VAD
  inference failure falls back to energy VAD. Text-echo barge-in heuristics
  remain only as fallback on platforms without native AEC (iOS/Android get
  VAD once their AEC capture lands). Tests: VAD state machine, single-frame
  click rejection, volume gate, energy fallback, RMS (5 pass); existing
  voice/echo/subagent/service suites green.
- fix(voice): **single reusable AEC mic engine + immediate TTS frame
  streaming** — the second and later recordings opened a 44-byte WAV with
  no audio (AVAudioEngine voice-processing engine recreated per take);
  native capture now keeps one AVAudioEngine with VoiceProcessing enabled
  and stops/starts that same engine per take, with an NSLog on start.
  AIIN TTS live frames are yielded immediately (one WAV per ~8 KB server
  frame) instead of 48 KB/144 KB batching, which delayed the second batch
  until phrase completion and starved the native stream player (~3 s
  stutter).
- fix(voice): **transcript-confirmed barge-in + conversation archive** —
  VAD no longer stops playback/peers on noise or echo by itself; it arms a
  candidate and the live STT transcript confirms a real interruption (or a
  paused monitor take with real text is promoted instead of discarded).
  Echo stripping now removes only a contiguous leading echo prefix.
  Garbled/filler interruptions get `[[IGNORE]]` instead of a clarification
  question. Every user take is saved under
  `generated/voice/<sessionId>/user-*.wav`, assistant TTS audio to
  `assistant-*.wav`, and a `conversation.jsonl` transcript log is appended
  for later analysis. AIIN TTS live holds the first ~24 KB as a jitter
  cushion, then streams each frame immediately.
- feat(voice): **archived diagnostics** — alongside `conversation.jsonl`
  and the WAV takes, the call archive now writes `events.jsonl`
  (`session_start/stop`, state changes, `mic_rms_peak`, VAD candidates,
  `stt_partial/final`, `echo_stripped`, `barge_in`, `monitor_promoted/
  discarded`, TTS first-audio/stream-done timings, stream-audio start/first
  push, errors) so a past conversation can be diagnosed without the
  transient console log.
- fix(voice): **reaction latency metrics, smoother long TTS, Voice Chat
  survives section switches, stable running-apps dock hover** — `[voice]
  latency <stage> ms=... since_submit_ms=...` logs + `events.jsonl`
  `latency` rows for first_partial, stt_final, first_delta, first_spoken,
  tts_first_audio, stream_audio_start/first_push, tts_stream_done. Native
  macOS streaming player coalesces incoming 8 KB frames into ~24 KB (0.5 s)
  buffers before scheduling (hundreds of tiny AVAudioPlayerNode buffers
  sounded choppy on long replies). Switching the left navigation no longer
  auto-minimizes the live Voice Chat app (user minimizes/closes explicitly).
  Running-apps dock exit is debounced 300 ms so hover near the edge no
  longer blinks the mic app icon in an expand/collapse loop.
- fix(voice): **phrase never ending (hung in listening) + headphones mic
  silently dead** — the pause detector now treats a live STT partial as
  speech (`VoicePauseDetector.noteSpeech`) and uses lower level thresholds
  (0.18/0.16 s/0.28), so a quiet phrase closes after the trailing silence
  instead of waiting for a loud peak or the 120 s cap. macOS mic: observe
  `AVAudioEngineConfigurationChange` and compare the default input device
  id, rebuilding the voice-processing engine/tap (keeping the same take
  file) when headphones/another input are selected mid-call or between
  takes; logs `fa.mic rebuilt fmt=... device=...`.
- fix(voice): **two voice agents could not talk to each other** — the live
  room summary now prints each peer's live voice address
  (`<mainSessionId>/voice`); `agent_message` to a live peer folder/title/
  address is delivered directly into that peer's voice session instead of
  the shared mailbox (the old path could queue into a stale 8h-old dmtools
  voice mailbox because `agent_directory` listed an old session; the first
  attempt `to:"dmtools"` failed with `unknown subagent`). Direct peer
  delivery logs `[voice] direct peer message` / `[voice] peer message from`
  + `peer_message_sent/received` archive events. Prompt: use the live room
  address (agent_directory may be stale), and answer a peer that directly
  addresses you (greeting by name / direct question / live direct message)
  once, then let the user speak — meta lines like "сейчас ему напишу" stay
  [[IGNORE]] so the ack-loop guard still holds.
- fix(voice): **two live voice agents talked over each other (каша)** —
  peer speech was submitted to the other agent sentence-by-sentence while
  the speaker was still playing, and each agent's TTS played on its own
  sink with no room-level turn-taking (observed: dmtools #2 playing
  20:58:25.8–39.3 while ai_kb #5 played 30.47–33.17, then ai_kb #6 from
  40.16 while dmtools #3 from 46.45). Peer speech (+ direct
  `agent_message`) is now buffered per sender and delivered as ONE peer
  turn only after the sender's turn settles (listening/idle, playback
  drained) and the receiver is free (not speaking/thinking) and no peer is
  currently speaking; multiple spoken sentences are joined. Logs
  `[voice] peer turn buffering from A -> B until the sender finishes
  speaking` / `[voice] peer turn delivered from A -> B sentences=N
  chars=M` + `peer_turn_delivered` archive event. Test updated: peer text
  is NOT steered while the speaker's playback is gated, delivered after
  the gate drains.
- feat(voice): **recall — the same voice agent session is reused across
  calls**. Starting a new call on a main session now looks up its most
  recent persisted voice-call child session (`metadata.name == 'Voice call'`,
  `metadata.parent == <mainSessionId>`, same cwd), opens it instead of
  creating a fresh child, and restores its context messages into the live
  voice agent (`agent.state.messages`, `_flushedMessages` aligned). The
  agent remembers the previous call (recent turns per the 24-message voice
  window, plus the end-of-call digest); the history card keeps pointing at
  the same child session. Logs `[voice] recall previous call id=...` /
  `[voice] recalled previous call id=... messages=N`. If no previous voice
  child exists, a new one is created as before. Test added: new
  `VoiceChatSubagent.start()` recalls the persisted child messages.
- feat(voice): Voice Chat UI round — **Voice Chat in the app list**, group
  call, shared transcript, tile settings, recent sessions:
  - the Apps launcher lists a built-in **Voice Chat** tile
    (`voice_chat`, mic icon) whenever the shell supplies the callback;
    tapping opens the native Voice Chat app for the active session. No
    publish/remove tile menu entries; layout sync treats it like any tile.
  - **Start call** in the center now starts the **group** call (every idle
    voice agent) when the panel has more than one agent (`hub.startGroupCall`);
    each agent tile's phone button still starts ONLY that agent.
  - the center stage shows the **shared call transcript**: an interleaved
    chronological list of all agents' user/assistant turns (speaker label +
    time; live partial user transcript highlighted), driven by new
    `VoiceLiveService.transcriptLines` (filled from the same voice log that
    writes `conversation.jsonl`). Selected agent header/status/waveform,
    tool activities, errors and setup buttons stay above it.
  - **Voice settings** added to each agent tile (`voice-agent-settings-…`
    tune button) opening the same per-session `FaVoiceSettingsPopover`
    dialog (voice/speed/language/reset + model settings), editing only that
    session's store.
  - **Recent voice sessions**: the panel loads persisted `voice_call`
    records from each agent's main session (`recentVoiceCallSessions`) and
    shows a `RECENT VOICE SESSIONS` strip (agent: title + duration); tapping
    opens that persisted child session via `onOpenSession`. Records are the
    already-persisted call history entries, so they survive restarts.
  - tests: tile settings + group/individual start + shared transcript in
    `voice_chat_panel_test`; `recentVoiceCallSessions` in
    `voice_chat_subagent_test`; built-in launcher tile in
    `app_launcher_screen_test`. Voice/app goldens updated and reviewed
    (`voice_chat_panel`, `voice_chat_app_chrome`, desktop apps goldens);
    golden suite still has pre-existing unrelated drift on this machine.

- perf(voice): AIIN instant-start streaming integration (PR aiin#468):
  - **Prewarm**: when an AIIN streaming voice call starts, the persistent
    TTS WebSocket is connected and `session.update` (voice) sent in the
    background while the user is still speaking (`AinTtsSession.prewarm`,
    `MediaGateway.prewarmAiinTtsSession`; `_ensureConnection` is now
    single-flight so prewarm races never open a second socket). Best effort —
    a failed prewarm leaves lazy reconnect intact.
  - **Live text streaming**: the assistant's visible deltas are forwarded to
    the AIN TTS WebSocket as `text.delta` **while the LLM is still
    generating**, with `text.done` at turn end (`AinTtsSession.startLive` /
    `AiinLiveTurn`, new `VoiceLiveTextTtsClient` / `VoiceTtsTurnStream`
    capabilities in `fa_voice`; `_GatewayVoiceTts` wraps raw PCM frames in
    WAV envelopes for both the native PCM graph and the legacy player).
    Previously the whole answer waited for `assistantTurnCompletes` before
    one request; now audio can start after the first clause (verified
    against prod after deploy: first 8 KB frame ~0.7 s after first delta,
    `audio.done` ~1.3 s for a 6.6 s utterance, on a prewarmed socket).
  - `fa_voice` live path: `_feedLiveVisible` / `_enqueueLiveTurn` /
    `_flushPendingSpeech` finish the turn; barge-in, `/break`, stop and
    new-turn resets cancel the live turn; session-level transcript still
    receives assistant deltas and the spoken event at first audio.
  - tests: `fa_voice` live-text turn test (audio before `text.done`),
    `AiinTtsSession` live delta test, prewarm test; existing voice/panel
    tests green.

- fix(voice): call UI overflow, roster removal, group restart, and
  multi-agent audio/STT coordination:
  - **Stage overflow**: tool activity cards are constrained to a 132 px
    scrollable region (newest 3, summaries max 2 lines with ellipsis) so
    many tool calls no longer overflow the stage column (RenderFlex 7.8/46
    px bottom overflow from the owner's log); the shared transcript keeps
    its Expanded area.
  - **Remove agent from call**: every agent tile carries a top-right
    remove (X) button (`voice-agent-remove-<sessionId>`): stops the live
    call service when active and removes the agent from the roster via
    `hub.remove`; the remaining selected agent falls back cleanly.
  - **Central Start call restarts everyone**: `hub.startGroupCall()` now
    starts every non-active agent (no `needsModelSetup` skip) — after a
    call ended all agents start again; individual tile phone buttons remain
    per-agent.
  - **One voice at a time**: `VoiceLiveSession` serializes playback across
    all agents in the process (`_playbackQueue` gate, released on
    break/barge-in/stop) so a reply triggered while another agent is
    speaking waits its turn instead of overlapping it (the dmtools answer
    was playing under ai_kb's speech). Peer-turn buffering stays as before.
  - **Echo while a peer speaks**: a transcript captured while another
    agent is audible is ignored unless it is a real user barge-in
    (`looksLikeUserBargeIn` or ≥3 words/12 compact chars); an accepted
    barge-in stops the speaking peer first. Prevents short ASR echo
    fragments (e.g. "Thank you.") from triggering overlapping replies.
  - **AIN STT model-busy**: live STT start has a 250 ms cooldown after the
    previous stream closed; if live fails with `model busy` the recorded
    PCM is replayed through a fresh live STT session with short backoff
    (up to 3 attempts) before falling back to batch transcription — the
    two-agent logs' `model busy` → slow batch path (`Them tools.`) is
    avoided when the server releases the model.
  - tests: panel remove-button and 5-tool-cards-no-overflow tests; voice
    goldens refreshed (remove X visible); fa_voice 65 + flutter voice
    suite green.

- fix(voice): shared-transcript stage, per-agent Voice settings, and
  selected-agent microphone ownership:
  - **Stage header**: the shared transcript stage no longer shows the
    selected agent's name, folder, Listening status or waveform — it is
    labelled `Shared transcript` / `All voice agents in this call`.
  - **Voice settings** moved from the bottom call controls to the stage
    header (`voice-chat-settings-<sid>`, per selected agent); the bottom
    per-agent duration indicator and settings button were removed. Agent
    tiles keep their own per-agent settings.
  - **Selected agent owns the call microphone**: `VoiceAgentsHub` now
    drives `VoiceLiveService.setMicSuspended` on register/select/remove/
    start and on every service state change; only the selected active
    agent (or first active when the selected is idle) records and opens
    the AIN realtime STT stream, all other active agents stay parked
    (they still receive peer turns and speak). Switching the selected
    tile transfers the mic immediately; parked cards show `In call`
    instead of a false `Listening…`.
  - This fixes the group-call routing bug from the 12:00 log: ai_kb held
    the mic, captured `Эй Дент Дулс проверил.`/`[clear throat]` and
    stered them into ai_kb while dmtools never received a turn; now the
    selected dmtools owns the mic, answers, and the second live STT
    stream (AIN `model busy`) no longer races.
  - tests: mic-lease test updated for selection-driven mic ownership
    (select transfers mic, parked agent cancels take); panel tests
    assert the neutral `Shared transcript` / `Voice settings` header;
    voice goldens refreshed. fa_voice 65, panel/shell 16 green.

- fix(voice): shared microphone fan-out (replaces selected-only mic):
  - `VoiceAgentsHub` no longer suspends non-selected agents; the mic is
    shared conceptually — one physical native recorder (the existing
    `_VoiceMicLease` serializes the AVAudioEngine capture with its AEC)
    captures the call audio, and the captured user transcript is now
    broadcast to **every active agent** in the room.
  - Each receiving agent applies its own echo handling before accepting
    the turn: strips its own currently-spoken text (`_stripSelfEcho`),
    drops pure self/peer echo (`_looksLikeSelfEcho`/`_looksLikePeerEcho`),
    cancels any duplicate take it had already opened (releasing the mic
    lease), and stops its playback if it was speaking. The native mic
    already runs `AVAudioEngine` voice processing (AEC); text-level echo
    stripping removes what leaks through.
  - Fallback batch transcription now transcribes once in the service and
    goes through the same broadcast path (user line logged once in the
    shared transcript); live path broadcasts before steering its own
    session.
  - tests: mic-lease test now asserts the shared-microphone broadcast
    (`hello` reaches both agents; duplicate take cancels) instead of
    selected-only ownership; flutter voice suite 46 + fa_voice 65 green.
- fix(voice): group End call, user-turn LLM interrupt, simultaneous shared-input
  indicator state:
  - **End call ends the whole group**: `VoiceAgentsHub.endGroupCall()` stops
    every active agent; the stage's bottom End-call control uses it, so both
    dmtools and ai_kb return to idle (tile end-call stays per-agent). Test
    asserts both agents are inactive after the bottom End call.
  - **User speech interrupts in-flight LLM**: `VoiceChatSubagent.
    steerUserText` now treats genuine user text as interrupting (peer/
    system mail still queues): if `agent.state.isStreaming`, it calls
    `agent.abort()`, clears stale steering, waits for the aborted run to
    settle and starts the user turn immediately (latest user utterance wins
    via a sequence counter). `_receiveSharedUserTranscript` also calls
    `VoiceLiveSession.interrupt()` first (cancels TTS + stale deltas) before
    submitting, so a processed peer reply never starts playing over the
    user's new message. Test covers abort-and-replace ordering.
  - **Shared input state**: the capturing agent sets `thinking` + shared
    transcript before broadcasting, and receivers flip to `thinking` in the
    same synchronous fan-out (duplicate take cancelled, playback cancelled),
    so both agents show Thinking together when the user finishes speaking.
  - tests: panel 6, subagent 16, mic-lease 1, flutter voice suite green.
- fix(voice): visible single-agent roster, no duplicate child voice agent,
  real barge-in when live STT is down, spoken answers after tool calls:
  - **Always show the roster/recent calls**: the `VOICE AGENTS` grid and
    `RECENT VOICE SESSIONS` are no longer hidden when only one agent is
    added (single agent gets a full-width tile); recent calls are visible
    next to the roster so past speakers are reachable from Voice Chat.
  - **Duplicate third agent**: persisted voice-call child sessions (opened
    from Recent Voice Sessions) are subagents and must never be registered
    as voice agents — `openVoiceChatPanelFor`/`openVoiceChatForActiveSession`
    now resolve the parent main session (or keep the existing roster)
    instead of registering the child; the child title `ai_kb` duplicate
    disappears.
  - **Barge-in with broken live STT**: `AiinRealtimeStSession` tracks
    `isFailed`/`activeStreams`; `_transcribeLiveReplay` refuses to open a
    replay stream while any live stream is active (no more `model busy`
    retry storms). When the live STT died during a barge-in monitor or a
    peer-speaking listen, VAD-confirmed speech now stops playback/speakers
    immediately and keeps the take for batch transcription instead of
    waiting for a transcript that will never arrive; stale continuation
    monitor takes are cancelled when the turn returns to listening.
  - **Final answer after tool calls is spoken**: `VoiceLiveSession` now
    detaches and finishes the live TTS turn at each `assistantTurnCompletes`
    boundary (e.g. the linking phrase before a tool) and starts a fresh
    live turn with its own text buffer for the next assistant message —
    previously `_liveTurnFinished` stayed true and dropped the final PR
    summary from TTS (visible in transcript, never spoken).
  - **Transcript cleanup**: user transcripts are sanitized
    (`sanitizeVoiceTranscript`) before the shared log/broadcast, stripping
    `<|speaker:0|>` / `[noise]` markers.
  - **Voice Chat icon**: curated SVG (`552`/`AppIconArtwork._voiceChat`)
    replacing the mic glyph for `voice_chat` — three headset agents +
    waveform in a speech bubble on a blue plate, used in launcher, header
    and nudge tiles.
  - tests: panel single-agent visibility; fa_voice live-turn-after-tool
    test; all voice suites 58 + fa_voice 66 + app goldens green.
- fix(voice): live microphone waveform at the bottom, animated speaking
  waves, clean assistant transcript segments, shorter VAD barge-in:
  - **User microphone wave**: the bottom bar now renders a `You` waveform
    (`voice-user-wave`) driven by the shared microphone level/phase of the
    active recording agent (`VoiceAgentsHub.userMicLevel/userMicActive`),
    so it vibrates while the user talks.
  - **Agent waves**: each active tile wave (`_AgentWave`) animates with a
    repeating controller while the agent is `speaking` (and shows the mic
    level while recording); previously it used only the mic meter and sat
    still during TTS playback.
  - **Transcript clean segments**: `fa_voice` emits
    `VoiceLiveAssistantTurnCompleteEvent` at each assistant-segment
    boundary; the service resets `_assistant` and appends/updates ONE line
    per segment, so the post-tool answer no longer overwrites/concatenates
    the pre-tool phrase or duplicates bubbles in the shared transcript.
  - **Short barge-in accepted**: VAD-confirmed self barge-in now accepts
    short partials (compact length ≥3 / one word) instead of requiring
    two long words — `«Ні ти»` during dmtools playback now interrupts.
  - tests: voice panel 7, fa_voice 66, golden voice panel refreshed
    (bottom `You` waveform visible).
- feat(voice): remove selected-agent state, assign shared user turns, idle
  TTS watchdog, room prompt rules:
  - **No selected agent**: `VoiceAgentsHub.selected/selectedSessionId/select`
    removed; tiles are no longer selectable/highlighted; the stage is a
    shared surface (anchor = first active agent for settings/tool/error
    only) and bottom controls are group-wide (`voice-chat-pause/stop/mute/`
    `mic/end/start` call `togglePauseAll/stopPlaybackAll/toggleMuteAll/`
    `onSharedMicTap/endGroupCall/startGroupCall`).
  - **Turn assignment** (agent feedback): `_resolveUserAddressee` matches
    the agent name/folder in the utterance, then explicit cues («отвечай
    ты», «продолжай», «ответь», "your turn"), then the agent who answered
    last, then the first active agent; the resolved agent gets
    `[voice from user → you]`, others get `[voice room: the user addressed
    "<name>", not you … [[IGNORE]]]`; single-agent calls keep raw text.
    `AgentVoiceChatBridge` preserves `[voice …]` envelopes (no double
    prefix).
  - **Room prompt rules** (`voiceChatSubagentSystemPrompt`): treat user
    transcript as a complete utterance delivered after the pause; ignore
    lines ending on unfinished connectors; closure cues («ясно»,
    «дальше», «готово») close the topic; «неактуально»/«уже прошло» drop
    stale topic; don't repeat a peer's answer or your interrupted answer
    (continue only on «продолжай»).
  - **Long TTS answers finish**: `AiinTtsSession` live/batch watchdog is
    now an INACTIVITY timer reset on every audio frame (`onActivity` +
    `_waitTtsDone`) instead of a fixed 45 s wall timeout — a 5-point reply
    that streamed >45 s previously died with `AIIN TTS stream timed out`
    and cut off the last point (owner report «пятое не дочитал»).
  - tests: voice panel/mic lease/shell 18, voice_live_service 10,
    aiin_voice_stream 16 (new streaming-past-timeout test), fa_voice 66;
    voice panel golden refreshed (no selected highlight, bottom group
    controls + You wave).
- feat(voice): voice agents are first and foremost the main agent's
  companion; the main-agent project guidance (AGENTS.md / CLAUDE.md /
  GOAL.md / DESIGN.md `<project_context>` section from the main prompt
  suffix) is now appended to the voice system prompt as a reference
  (`_projectContextReference`; skills index excluded). Prompt states the
  companion role explicitly and tells the voice agent to match main's
  rules/conventions while keeping voice-specific rules.
- fix(voice): source-labelled shared room transcript (no `→ you`/room
  envelopes):
  - removed `_resolveUserAddressee` / `_userTurnEnvelope`: every active
    agent receives the raw shared-mic user utterance (`[voice from user]`
    applied at the bridge) — there is no per-agent `from user → you` or
    `[voice room: addressed ...]` wrapper anymore.
  - peer audio is labelled with the speaker's TITLE (fallback folder):
    `[voice agent "<name>" — audio from the room, not the user] ...`;
    direct peer messages: `[voice agent "<name>" — direct message to you]`;
    while a peer is speaking the live room section shows
    `audio playing: "<current text>"`.
  - prompt rules now explain the one-shared-mic/one-room source labels
    (`[voice from user]` = human on shared mic; `[voice agent "<name>" —
    audio from the room, not the user]` = peer audio, never user/own
    speech; interruption/agent-message labels) and name/cue turn-taking
    without envelopes: named agent answers, others [[IGNORE]]; «отвечай
    ты»/«продолжай» → interrupted/last speaker; otherwise first reply
    starts, peers stay silent.
  - tests updated (mic lease: both agents get raw `hello`, no `→ you`/room
    prefix; subagent prompt tests).
- fix(voice): consistent source labels — peer audio is now
  `[voice from <name> agent] ...` (e.g. `[voice from dmtools agent]`),
  matching `[voice from user]`; direct peer mail is
  `[voice from <name> agent] (direct message to you)`. Prompt/room summary
  and `VoiceChatSubagent._isPeerVoiceLine` (also treats the new form as
  peer, never as a human interruption) updated; tests adjusted.
- feat(voice): interruption context now carries the playback position —
  `[voice interruption] ... interrupted by the user at ~N.N s of playback
  (elapsed_ms=...) while you were saying: ...` (`_rememberInterruptedSpeech`
  captures `playbackStatus` elapsed_ms before interrupt; shared-transcript
  path also remembers the interrupted speech when the other agent was
  speaking; reset with the speech). Tests: voice_live_service 11,
  voice_live_mic_lease — green.
- test+prompt(voice): verify the interrupting utterance follows the
  interruption context (`[user utterance] а тут теперь подробнее`), and
  teach «а тут теперь подробнее» → continue from the interrupted point and
  expand there instead of restarting the answer.
- fix(voice): duplicate assistant transcript line when LLM turn completes
  before live-TTS first audio — `_assistantTurnCompleted` keeps the current
  transcript line open for the late `VoiceLiveSpokenEvent`; only the next
  delta starts a fresh line.
- prompt(voice): pre-tool linking phrase must be ONE short phrase and must
  NOT restate the user's request/details (say «Сейчас проверю.», not the
  full echo of parameters); keeps voice answers from duplicating the user.
- fix(voice/audio): silent/stuck "Speaking":
  - macOS `StreamAudioEnginePlayer.scheduleChunk` now calls `player.play()`
    on every scheduled buffer (not only when `pending <= 1`) — after an
    underrun `isPlaying` can stay true while rendering nothing;
  - Dart `_FlutterVoiceAudioSink.drain` has a duration-based watchdog
    (`expectedMs*1.6+1.5s`, min 4s) with `stream_drain_stalled` archive
    event + native player reset, so a stalled AVAudioPlayerNode cannot
    leave the room stuck in Speaking forever.
  - tests: voice_live_service/voice_live_mic_lease/voice_chat_subagent 29
    green.
- prompt(voice): removed ALL Russian text from the voice prompts (linking
  phrase, interruption, turn cues, closure/topic cues, echo example) —
  English-only instructions; interruption prompt drops the Russian example.
- fix(voice/tts): `AIN TTS stream closed before audio.done` on the next
  request after a long spoken reply — the reused AIIN TTS websocket was
  server-closed while idle (reply audio lasted ~100 s). `AiinTtsSession`
  now tracks `_lastActivityAt` and reconnects a socket idle longer than
  `idleReconnectAfter` (20 s default) before sending the next phrase; test
  added (aiin_voice_stream 18; voice prompt/service/mic-lease 45 total).
- fix(voice/macos): crash SIGABRT when AirPods/route changes — micro
  `micCreateEngine()` called `-[AVAudioIONode setVoiceProcessingEnabled:]`
  which raises an ObjC NSException (not caught by Swift do/catch).
  Added `FAExceptionCatcher` (ObjC @try/@catch + Runner bridging header),
  pre-validate input/output format before voice processing, debounce
  AVAudioEngineConfigurationChange (0.25 s), retry rebuild when the input
  format is not ready yet (AirPods route transition, 0.6 s).
- fix(voice/macos): TTS silence after AirPods plug-in — `StreamAudioEnginePlayer`
  now observes `.AVAudioEngineConfigurationChange` and rebuilds the
  AVAudioEngine graph (speed preserved, pendingPcm kept), matching the mic
  route-change recovery.
- fix(voice): room roster now also lists recently heard voice peers that are
  not in the active `_room` (their speech still arrives in the transcript);
  `_rememberPeerName` tracks `[voice from ...]` labels, and the prompt warns
  they may have left / live in another window instead of claiming they are
  unknown. Tests voice 29 green.
- fix(voice/macos): Start call recorded nothing — `micHandleConfigurationChange`
  rebuilt the mic engine in a ~1.1 s loop: starting the voice-processing
  graph itself posts `AVAudioEngineConfigurationChange`, which triggered
  another rebuild; each rebuild tore down the tap and captured only
  fragments. Added a no-op guard: if the engine is running and the default
  input device + input format are unchanged, ignore the notification.
  Verified `flutter build macos --debug` succeeds.
- fix(voice): interrupt/continue no longer reports "The voice model returned
  no answer" and drops the turn. When a user barges in or continues, the
  host aborts the in-flight run; the aborted run's trailing
  `MessageEndEvent`/`AgentEndEvent` arrived after the new transcript reset
  `_sawDelta`, so `VoiceLiveSession._flushPendingSpeech` treated it as an
  empty answer and returned to listening. `AgentVoiceChatBridge` now marks
  an abandoned run on `interruptAssistant` / `steerUserText` /
  `continueUserText` and suppresses that run's completion events until its
  `AgentEndEvent`; the next real run still completes normally. Test added
  (`test/voice/agent_voice_chat_bridge_test.dart`, 6 green).
- chore(voice): keep the app quality gates green after the voice work —
  extracted the pure support classes (`VoiceToolActivity`, `VoiceTranscriptEntry`,
  `GatewayVoiceStt/Tts/LiveTurn`, `FlutterVoiceAudioSink`) into
  `voice_live_support.dart` and `appMemoryUserRoot` into
  `agent_service_memory_root.dart` (re-exported, no API change) so
  `voice_live_service.dart` (2783) and `agent_service.dart` (2794) fit the
  ≤2800-line loc gate; named the inline record typedefs
  (`VoiceCallTranscriptTurn`, `RecentVoiceCallSession`,
  `OpenedVoiceChildSession`, `VoiceModelLeg`); fixed `identical_branches`
  findings in `asr_service_io.dart` / `media_tools.dart`. Verified
  `crap4dart check` (app: 8 passed / 7 warned; core: 8 passed / 4 warned),
  voice tests 39 green.
- fix(voice): address review threads — changelog entry `type: feat`;
  `downgradeUnsupportedAudio` now passes audio through unless the model
  explicitly declares text-only input (fixes the OpenAI-completions
  `input_audio` wire tests and the direct-audio voice path);
  `SentenceChunker` only strips artifact-shaped `m<2 digits>` markers
  (keeps `M4`/`M12` product names); `VoiceLiveSession.updatePartialTranscript`
  is fed by live STT partials (enables the extended end-of-turn silence)
  and invalidated in-flight STT transcripts are surfaced instead of dropped;
  live-voice logs no longer persist transcript content (lengths only,
  `kDebugMode` logger gate); `playBytesAndWait` releases on
  stopped/completed playback state so async playback failures cannot park
  the sentence queue; chat screen rebuilds only the composer on voice-live
  changes instead of the whole chat.
- fix(release): publish `fa_voice` 0.1.0 to pub.dev (first manual upload;
  hosted `fa_voice: ^0.1.0` now resolves for consumers), allow the
  sub-package tree through the root `.pubignore` (`!/packages/fa_voice/`,
  exclude its generated `build/`), update `test/publish_staging_test.dart`
  for the explicit negation allowlist, and add the mirrored
  `publish-fa-voice.yml` tag workflow (`fa_voice-v*`).
- fix(deps): unblock validation — vendor the OpenRouter audio wire into
  `lib/src/voice/openrouter_audio.dart` and drop the core's direct
  `fa_llm` dependency, resolving the hosted `flutter_agent_memory ^0.3.1`
  (`fa_llm ^0.1.0`) conflict in the dependency audit/static/office-addin
  legs; restore the Dart-3.14 `test`/`test_api`/`test_core`/`listen` lock
  entries from main in `flutter_app/pubspec.lock` while keeping the new
  `fa_stream_audio`/`fa_voice`/`onnxruntime` additions.
- feat(voice): **AEC + Silero VAD on iOS** — port the macOS native
  AVAudioEngine voice-processing (acoustic echo cancellation) capture to
  the iOS `fah/mic` channel (16 kHz PCM16 WAV, route-change rebuild,
  AVAudioRecorder removed) and enable the pipecat-style Silero VAD
  barge-in on iOS (`_ensureVad` now treats macOS + iOS as native-AEC
  platforms). `onnxruntime` 1.4.1 (dead `onnxruntime-objc 1.15.1` iOS pod
  archives, 404) is replaced by latest `onnxruntime_v2` 1.23.2+2; iOS
  `Podfile` fetches the official Microsoft.ML.OnnxRuntime 1.23.0 NuGet iOS
  xcframework into gitignored `ios/.onnxruntime`, synthesizes local
  `onnxruntime-c`/`onnxruntime-objc` pods (an ObjC anchor keeps
  `OrtGetApiBase` linked for `DynamicLibrary.process()` FFI), and
  regenerates the iOS/macOS Podfile locks. Silero ONNX loading is behind
  a conditional import so web builds fall back to energy VAD.
- fix(ci): bump the repo Flutter pin to latest 3.50.4 across workflows and
  guard tests/docs (local + CI SDK synced to Flutter 3.50.4 / Dart 3.14.4);
  refresh iOS pods lock (GoogleUtilities/GoogleDataTransport patches).

- feat(voice): **AEC + Silero VAD on Android and Windows** — Android `fah/mic`
  (`MicChannel.kt`) now captures PCM16 16 kHz WAV with `AudioRecord`
  `VOICE_COMMUNICATION` + `AcousticEchoCanceler`/`NoiseSuppressor`, sets
  `MODE_IN_COMMUNICATION`/speakerphone during a take, requests
  `RECORD_AUDIO` at runtime and streams live bytes for the Dart PCM tap;
  `RECORD_AUDIO`/`MODIFY_AUDIO_SETTINGS` are declared in the manifest.
  Windows `voice_audio_channels.cpp` adds `fah/mic` (WinMM `waveIn`, PCM16
  16 kHz WAV, level/path/auto-stop, UTF-8 path) and `fah/stream_audio`
  (per-stream `waveOut` PCM16 player with queue, volume, speed resampling,
  pause/resume/stop and drain), wired into `FlutterWindow`. Voice live
  now enables Silero VAD on macOS/iOS/Android/Windows; Android/Windows
  native ONNX Runtime comes from `onnxruntime_v2`; the MSIX manifest declares the microphone `DeviceCapability`.
- fix(ui): localize the voice call panel copy (`context.l10n`, en+ru arb),
  route its controls through `FaButton`/`FaIcon`/`FaSemanticIcon`, and
  refresh the two voice-panel goldens (clears the l10n and styleguide
  ratchets).
- chore(quality): temporarily raise `flutter_app` CRAP threshold to 1162.0
  with the documented `# raise-issue: gh-2825` restore issue (voice live
  stack landed with 85 methods above 12.0; restore plan: decompose CC > 12
  methods, cover 0%-coverage VAD/monitor/AIIN paths); core ratchet stays
  at 12.0 after decomposing `_decodeDelta`/`_onBytes`/`createCliVoiceAudioEdge`
  and covering `_validateVoiceSection`/`_replaceAudio`.
- fix(cli): gh-2821 Windows OAuth/SSO browser launch — `openBrowser` ran
  `Process.run('start', …)`, but `start` is a cmd.exe builtin, not an
  executable: every Windows invocation threw ProcessException (swallowed to
  `false`), so no browser ever opened for CodeMie SSO (`/provider codemie
  sso`) or any other OAuth flow. The Windows branch now routes through
  `cmd /c start "" "<url>"` with the URL PRE-QUOTED — Dart's argument
  quoting wraps spaces/tabs only, and cmd splits an unquoted `&` into a
  second command. The platform dispatch is extracted into the injectable
  `browserLaunchCommand(url, {isMacOS, isLinux, isWindows})` (the repo's
  standard seam pattern), pinned by tests for every branch including the
  metacharacter URL; macOS `open` / Linux `xdg-open` paths are unchanged.
- feat(web_search): Perplexity Search through the AIIN proxy (`AIIN_API_KEY`,
  optional `PERPLEXITY_SEARCH_URL`), selected first in the auto chain when
  configured; CLI help and environment docs updated.
- fix(ain): consolidated AIIN host/session consistency, drive sync, auth and
  role wiring, subagent registry/popover, pipelined speech/TTS playback,
  audioTts default voice, pricing unit labels, web-sandbox workers, and
  steering abort handling.
- feat(voice): any active agent can enter voice mode through the shared
  `VoiceAgentMode` controller; the CLI `/voice` toggles with `/voice on`,
  `/voice off`, bare `/voice` switch (and `/voice stop` alias), loads the
  voice-agent prompt plus `VOICE.md` into the agent prompt, and refreshes it
  before every turn so the voice agent can persist standing rules in
  `VOICE.md` (project root or `~/.fah/VOICE.md`).
- feat(voice): `VOICE.md` is auto-included in the project context and the
  voice-agent prompt now lives in `prompts/voice/agent_system.md`.
- refactor(voice): the Flutter live voice stack lives in the `fa_voice_app`
  package; the app keeps thin host adapters, and the app CRAP threshold is
  restored to 12.0 (resolving gh-2825) after moving the big live methods out
  of `flutter_app/lib` and decomposing the residual panel/inbox/media
  methods.
- fix(ci): reseed the fa-ios size floor for the voice2voice shape —
  commit 26946bb (gh-2813) deliberately added real ONNX Runtime on iOS
  (`onnxruntime-c`/`onnxruntime-objc` 1.23.0 static pods link into the
  Runner executable: 10,178,400 -> 28,815,088 bytes, +183.1%) plus the
  `silero_vad.onnx` VAD model asset (2,327,524 bytes, NEW row), so the
  #1331 size-manifest ratchet (+5% per line / first-party TOTAL) failed
  the "Size manifest ratchet + wasm keep-set" step of every daily-publish
  testflight leg (gh-2826). Applied the ratchet's documented
  intentional-growth escape hatch — a `size_manifest.py check --reseed`
  equivalent — rewriting `scripts/size_budget/fa-ios.tsv` from the
  failing run's manifest (TOTAL 127,304,572 -> 149,863,062); the owner
  wasm keep-set (python/qjs/coreutils/lua) stays pinned and the +5%
  ratchet stays fully armed for future unintended growth. New
  `IosFaVoiceOnxRatchetTest` in `scripts/test_size_manifest.py` pins the
  ack end-to-end through the exact build-mobile invocation (gh-2073
  precedent).
- fix(ci): detach stale DMG mounts and retry `hdiutil create` on the
  fa-m5 pool (gh-2827). Six consecutive macOS packaging attempts
  (runs 51716821153 / 51731494099 / 51737871039, 2026-12-25) died in
  ≤14 ms at `hdiutil create -srcfolder` with "Resource busy": create
  ATTACHES the sized image to copy the staging folder in, and that
  attach fails with EBUSY when the host already holds the resource — a
  stale "Fa <version>" volume left mounted by an interrupted prior
  create (a leg timeout TERMs the runner mid-copy and orphans
  diskimages-helper). The fa-m5 pool is ONE persistent Mac under one
  user hosting three runner registrations, so the state survives
  between jobs: the failure persisted across two different version
  strings and a ≥4 h window with no repo run in between. Both create
  sites (sandboxed "Package as DMG" + the no-sandbox packaging step,
  cwd flutter_app/) now (1) detach stale `/Volumes/Fa …` mounts BEFORE
  the first attempt — covering both volname variants, old versions and
  `" 1"`-suffixed duplicate mounts, (2) wrap create in the same bounded
  retry idiom the codesign block in the same step already uses
  (5 attempts, linear backoff), and (3) dump `df`/`mount`/`hdiutil
  info` plus the workspace DMG files on final failure so any further
  recurrence is explainable from the log alone. Packaging contract
  (volnames, `-ov` UDRW staging create, `cp -R` staging, UDZO convert,
  output names) is unchanged; pinned by
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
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
- perf(drive): split the Drive sync queue so network I/O no longer blocks
  hydration or outbox capture. `DriveSyncEngine` replaces the single
  `_operationTail` with a short store mutex held only around snapshot
  load/merge/CAS save, and a flush/pull lane that keeps their relative order
  without holding the mutex across provider calls. Saves made after network
  I/O rebase onto the latest snapshot, so concurrent enqueues and hydrations
  are kept and a lost CAS race is retried. `hydrate` runs outside the lane
  (bounded to 4 concurrent downloads, per-path single-flight kept) and never
  overwrites a local write that landed during its download. Concurrent
  `flush` calls share one in-flight flush. Pull sandbox mutations skip a path
  whose local bytes changed after the pull started (`noteLocalMutation`).
  `HydratingEnv` caches snapshot metadata for `exists`/`fileInfo`/`listDir`
  and reloads it after engine saves or a controller refresh; write, delete
  and rename capture await only the short enqueue, so the outbox stays
  durable without waiting on the network. Adds the pure-Dart
  `lib/src/runtime/runtime_protocol.dart` message and host-service RPC
  definitions shared by the planned native isolate and Web Worker runtime.
- fix(ci): second busy tier + process-table diagnostics for
  `hdiutil create` on the fa-m5 pool (gh-2838). The gh-2827 stale
  detach proved insufficient: every build-macos run since
  2026-12-25 03:25 UTC (v1.0.908–v1.0.913, main publish legs —
  10 packaging attempts in run 51996893443 alone) died in ≤18 ms with
  "Resource busy" while the mandated machine dump showed a HEALTHY
  image table — no `/Volumes/Fa…` mount, `hdiutil info` listing only
  6 root-mounted system images with all backing files present, no
  leftover workspace `.dmg`, and the stale-image detach firing 0
  times. The busy holder is invisible to `hdiutil info`: a leaked
  user-owned `diskimages-helper` from an earlier half-failed attach
  still holding the workspace `tmp-fa*.dmg` backing path open, or a
  DiskImages2 daemon wedge. Both create sites (sandboxed "Package as
  DMG" + "Build and package no-sandbox release") now (1) kill leaked
  helpers between retries — `pkill -9 -u "$USER" -f
  "diskimages-helper.*$PWD"`, scoped to THIS runner registration's
  workspace (one job at a time per registration → provably
  sibling-safe on the shared pool) with the user pin keeping
  root-owned system helpers untouched, (2) add the process table to
  the final dump so the invisible-to-info holder is explainable from
  the log alone, and (3) on exhausted retries emit an explicit
  `::error::` telling the host owner to restart the fa-m5 Mac and
  re-run — the daemon-wedge variant is not clearable from inside a
  job, and the mac-less release is delivered by the next healthy
  train (gh-2042: never hand-attach). Packaging contract unchanged;
  pinned by the gh-2838 ACs in
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
- ci(release): `release_tag_mint.sh` now EXECUTES its own RED-train
  prescription — on the same-sha "train is RED" refusal it arms
  `gh run rerun --failed` on the newest failed push run (recovery rides the
  existing train, never a second tag; nothing is cancelled, gh-1903), watches
  it bounded (`RELEASE_TRAIN_RECOVERY_TRIES` × `RELEASE_TRAIN_RECOVERY_SLEEP`),
  then re-judges: green mints, still-red/in-flight refuse with the recovery
  outcome recorded. Closes the quiet-main deadlock where every publishing leg
  re-failed at the refusal daily until a human reran the train (gh-2842/
  gh-2843, the v1.0.914 incident).
- fix(ci): macOS DMG packaging no longer uses `hdiutil create -srcfolder`
  (gh-2843 / gh-2841). The `-srcfolder` code path attaches the fresh
  image and then must detach it, and that detach stalls on the shared
  fa-m5 host's CoreSimulator ("Simulators are still shutting down") for
  ~54 s before failing with `Resource busy` — every packaging attempt in
  the daily-publish cli leg (runs 52061793651/52062418864) and in the
  v1.0.914 train (run 52036945457) died that way in 15-20 ms with a
  clean `hdiutil info` table, no stale `/Volumes/Fa…` mount, no leaked
  helper and 89-94 GiB free. Both create sites (sandboxed "Package as
  DMG" and "Build and package no-sandbox release") now build the image
  in pieces instead: a blank sized APFS image (`hdiutil create -size`,
  proven to work in ~1 s on the same host — it never attaches) →
  `hdiutil attach -nobrowse -mountpoint <workspace dir>` → `ditto` the
  staging folder in → bounded `hdiutil detach` loop (kills only a
  `diskimages-helper` that holds THIS image's backing path, then
  `diskutil unmount force` as a last resort) → `hdiutil convert
  -format UDZO`. The retry loop, stale-detach tier, leaked-helper kill
  and machine-state dump of gh-2827/gh-2838 stay. Packaging contract
  (volnames, staging copy of `Fa.app` + /Applications link, UDZO
  convert, output names) is unchanged; pinned by the gh-2843 ACs in
  `test/build_macos_dmg_resource_busy_guard_test.dart`.
- fix(ci): reseed the macOS size floors for the voice-onx shape — the
  `onnxruntime_v2` Flutter plugin (voice2voice Silero VAD, gh-2813
  lineage) bundles its native runtime as
  `Fa.app/Contents/Frameworks/libonnxruntime.1.21.0.dylib` into the
  macOS app (arm64 31,679,008 / x64 35,866,048 bytes, NEW rows) next to
  the `silero_vad.onnx` VAD model asset (2,327,524 bytes, NEW row below
  the 5% share), so the #1096 size-manifest ratchet (+5% per line /
  first-party TOTAL) failed the "Size manifest + budget gate (mac zip)"
  step of the v1.0.917 build-macos legs on BOTH arches (run
  52239103490: TOTAL-1P +43.8% arm64 / +47.4% x64, 80017015 ->
  115035663 / 82733285 -> 121980767); the macOS app set never landed on
  the already-published release and the gh-2718 gate red'd
  (gh-2042: never hand-attach — the next tag train re-ships the set).
  The gate had not run since v1.0.907 (last green, TOTAL 80,082,680) —
  every train after it died earlier at the gh-2827/gh-2838/gh-2843 DMG
  failures before reaching the gate. Applied the ratchet's documented
  intentional-growth escape hatch — a `size_manifest.py check --reseed`
  equivalent against the observed v1.0.917 manifests — rewriting
  `scripts/size_budget/fa-macos-arm64.tsv` and `fa-macos-x64.tsv`; the
  #1096 size diet stays pinned (no wasm/interpreter rows in the floor,
  regrowth still fails as a NEW line) and the +5% ratchet stays fully
  armed for future unintended growth. New `MacosFaVoiceOnxRatchetTest`
  in `scripts/test_size_manifest.py` pins the ack end-to-end through the
  exact build-macos invocation for BOTH arches (gh-2826/gh-2073
  precedent).
- fix(release): gh-2848 daily-publish watcher correlates the dispatched child run from
  the `gh workflow run` dispatch response first (the created run's URL — our run by
  construction), so a GitHub run-list index lag can no longer fail a leg with
  "dispatched run never appeared" while its child is already building; the #343
  (title, createdAt-window, newest) list correlation stays as the fallback for
  endpoints that answer 204 with no details, and the failure diagnostic now names the
  missing response URL.
- fix(ci): `scripts/shard_files.py` `file_has_tag` strips triple-quoted string
  literals before matching `@Tags` — a fixture string (e.g. a test embedding a
  sample tagged file) no longer phantom-tags a file into a tag-filtered shard
  selection, where it ran zero tests and turned a #2331 loader drop into an
  unrecoverable shard red.
- feat(voice): Fa sends stress_mode=mix to AIIN BlueTTS on the streaming
  WebSocket session.update and on HTTP /audio/speech requests to aiin.by,
  so explicit + stress marks are honoured while unmarked homographs stay
  automatic.
- prompt(voice): the voice prompt tells the agent to put + before the
  stressed vowel in ambiguous Russian homographs (зам+ок / з+амок,
  мук+а / м+ука) and unusual names such as Дж+онатан.
- fix(auth): the web host bridge now refreshes an expired host access
  token itself (`HostSessionRefresher`: read `flutter.ainRefresh` → POST
  `{authEndpoint}/api/auth/refresh` → rotated pair written back under the
  host's own keys, one re-read retry when another tab rotated first) — the
  AIN cabinet page is not loaded while the agent shell runs, so after
  gh-2719 nothing refreshed the 24h access token and the shell hit a 401
  dead end. No refresh-token copy is kept in the harness wallet.
- fix(auth): a host-only product's ADOPTED host session whose access token
  the host bridge cannot refresh now blocks the shell with the host
  sign-in gate (falling back to the product's `signInUrl`) instead of dead
  401s with no way back — `NetworkSessionManager.adoptedSessionExpired`
  stops treating that host-only dead end as a transient blip.
- fix(balance): the rail balance reads its token through the session
  manager (`ensureFreshJwt` → the host bridge) instead of raw host
  storage, skips the request when there is no usable token, and retries
  once after a 401 with a forced credential re-read
  (`refreshAccountJwt`) — no more 401 on every 30s auto-refresh tick.
- fix(web): the branded build drops Flutter's deprecated
  `serviceWorkerSettings` registration from `flutter_bootstrap.js`. The
  generated worker is a self-unregistering kill switch whose `activate`
  navigates every window, so registering it on each load boot-looped the
  page (13 navigations in 3.6 s in the AIN HAR 2026-12-28).
- fix(voice): the voice subagent could not use deferred JSR custom tools
  (`aiin_tools`): its copied `others` loader mounted the tool into the MAIN
  agent's registry only, so the voice model got "Loaded … (now in the
  schema)" three times and gave up. The voice child now resolves deferred
  tools through the host gate into its OWN registry + schema and wires
  `missingToolResolver`.
- fix(drive): a removed widget app no longer comes back. A local delete
  flush and a remote tombstone both keep a synced snapshot row with
  `contentLocal: true` and a cleared `remoteSha256`; `HydratingEnv.listDir`
  and `_hasCloudDescendant` still synthesised the deleted app directory from
  that row, so the launcher's auto-update healer saw an empty catalog-named
  dir ("failed install") and re-installed the widget. Tombstoned rows are
  now skipped when the cloud listing is built.
- fix(voice): a voice-only chat now materialises its main session before
  the voice-call card is appended (`recordVoiceCall`). Without the session
  file the next launch allocated a fresh session id, so every per-session
  voice setting (the voice picked in the Voice Chat panel) was orphaned and
  the panel fell back to the host profile's `auto` voice.
- feat(task): oversized subagent replies spill to a REAL session-scoped
  file — a `reply`/`agent_message` body over `maxReplyChars` (default
  8000) is written in full (redacted) to
  `.fah/deliverables/<sessionId>/<sanitized-outputId>.md`, and the
  parent envelope carries an explicit
  `[full report: <absolute path> (N chars, M bytes)]` line the parent
  `read`s instead of an unresolvable `agent://` pointer (gh-2855).
- fix(task): replies within the budget stay inline byte-identically with
  no file and no pointer; a failed or unwired file write degrades
  truthfully to the `agent://` artifact fallback (never a false path);
  the chunk fallback and the `subagents.replyAutoSpill` kill switch are
  unchanged.
- security(task): report text is redacted BEFORE the file write (no
  unredacted bytes on disk), hostile report ids sanitize to one safe
  filename segment under the deliverables dir, and forged
  `[full report: …]` lines inside child text are defused at the notice
  layer.
- chore(retention): session retention removes
  `<cwd>/.fah/deliverables/<sid>/` with the session unit (same guards
  and reporting as the spills dir).
- feat(network): gh-2861 Windows connector daemon autostart — `fa network login` /
  `enroll` on Windows now registers the per-user logon launch for `fa connector run`
  (gh-2592 parity): a Startup-folder launcher script
  (`%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup\dev.fa.connector.cmd`)
  written idempotently under the user profile (write-if-changed, byte-compare), no
  administrator rights, no stored credentials; the daemon is started detached
  immediately unless the state-file pid is already alive (`tasklist` probe with an
  image-name guard — cross-image pid reuse never matches). `fa network logout` stops the
  daemon (`taskkill /F` on the probed pid) and removes the launcher;
  `fa network status` renders `autostart: windows-startup dev.fa.connector.cmd`;
  the gh-2605 backfill covers pre-existing Windows enrollments through the same
  path. Failures are values (`AutoStartFailed`) — enrollment/logout always
  completes. macOS launchd / Linux systemd behavior untouched.
- feat(session): sessions can be ARCHIVED — a reversible, cross-host
  `session_archived` JSONL record (append-only, newest wins, absent =
  active) that hides the session from every normal list while it stays
  on disk, restorable later (gh-2864).
- feat(repo): `SessionRepo.list()` excludes archived sessions by default;
  the new `listArchived()` is its exact complement. Flags ride bounded
  head/tail probes with a 3-layer cache (in-process stat memo, listing
  index learned flags folded into the listing's own snapshot write,
  bounded 16-way probe fan-out) so warm listings stay content-read-free
  and the gh-2321 one-write settle contract holds.
- feat(cli): `/archive-session [name]` (active default; archive-active
  switches to the next active session or mints a fresh one),
  `/unarchive-session <name>`, `/archived-sessions`;
  `fa session archive|unarchive <name|id>` and `fa session list
  --archived`; `fa session list --json` rows gain an additive `archived`
  field; `/session <archived>` and `fa --session <archived>` refuse with
  a restore hint instead of silently minting a same-named duplicate.
- feat(app): the shared 3-dot session menu gains Archive (gated on
  hosted listings like delete; archive-active falls back exactly like
  delete-active), and Settings → Others → Archived sessions lists them
  (existing card/row grammar, empty state, Restore) via the new
  `FlutterSessionManager.archiveSession` / `restoreSession` /
  `listArchivedSessions`.
- chore(retention): archived sessions are deliberate state — never
  litter-deleted by the empty-session sweeps, still counted/removed by
  the retention policy; archive never moves, copies or deletes files.
- feat(task): every Voice Chat surface speaks Russian — the native Voice
  Chat panel, wide-shell Voice models menu, launcher app info, the fa_ui
  live overlay, voice settings popover, Voice Chat settings section,
  media-slot voice transport, voice-call detail page and chat composer
  resolve all user-facing copy through `context.l10n` (+22 `voiceChat*`
  en/ru ARB keys) and `FaUiStrings`/`FaChatStrings` (+~50 en/ru members);
  tool names, model IDs, transcript text and the persisted `'Voice call'`
  sentinel stay verbatim data.
- feat(l10n): a future-proof Russian translation gate ships in the default
  suite — the app ARB gate iterates every template key generically
  (missing/empty ru, placeholder drift, ru==en outside a commented 16-key
  identical allowlist, orphan ru keys, `flutter gen-l10n` drift), the
  fa_ui gate discovers voice string members from the abstract sources and
  asserts a real non-English Russian override per member, and a
  no-hardcoded-English leak audit covers the localized Voice Chat files;
  a new ru panel/empty-state/settings-popover golden set documents the
  Russian surfaces.
- fix(cli): the headless background-job drain honors the full
  `headless.shellJobDrainMs` wall-clock ceiling (default 30m) on real OS
  timers — an early `Future.delayed` wake 1–25 ms before a
  `headless.shellJobQuietMs` boundary no longer spins the loop through
  its round budget and detaches a healthy in-flight job at the 5m/10m
  mark (gh-2863 runs 52728062359 / 52739994085) while most of the
  ceiling remains (gh-2869).
- fix(cli): boundary arrival is monotonic-forward and coherent — a wake
  within `headlessDrainEarlyWakeToleranceMs` (25 ms) counts its boundary
  reached (the steering bucket consumes on cadence); a larger undershoot
  re-sleeps the remaining delta without burning reaction budget; a
  wake with zero clock progress (a broken synthetic clock) fails fast
  with a `StateError` diagnostic instead of hanging.
- fix(cli): the loop's only iteration bound is now a defensive
  reaction-turn safety cap (`headlessDrainReactionCap = 64`) counted in
  ACTUAL reaction runs (settle or steered-liveness turns) — raw timer
  wakes, early OS wakes, and probe-suppressed crossings cost zero; the
  wall-clock deadline stays the primary bound. The detach line names
  the real cause: `drain ceiling (<ms> ms)` vs
  `reaction cap (64 reactions)` (the old `round cap (10 rounds)`
  clause is retired; the drain-entry notice no longer promises a
  round-cap fallback).
- test(cli): jitter-injecting fake-clock reproducers (IT-1, IT-4),
  high-crossing (30m/1m, 21 notices + helper settles) and
  probe-suppressed (>10 windows) drains, pure boundary/tolerance/cap
  unit tests, and a real-timer `AgentCli.runHeadless` E2E (~900ms job at
  a 150ms cadence, zero detached lines).
- feat(ci): the release train now carries a `ci-red` circuit breaker —
  while an OPEN issue labelled `ci-red` reports a failing scope, a
  scope marker written by `ci-red-report` (hidden
  `fa-ci-red-scopes` JSON, normalized by one shared classifier table)
  makes the `ci-red-gate` preflight skip exactly that scope's legs: a
  macOS blocker stops the macOS binary rows, the macOS app pre-stage
  wait and the `build-macos` dispatch while the Linux/Windows/web legs
  keep building, and vice versa. Skips stay green (`skipped`, never
  `failure`) so a blocked train files no new issue and no comment.
- feat(release): publication is fail-closed while any required-asset
  scope is blocked — `release-provenance` signing/public flip and its
  gates (`macos-app-gate`, `release-asset-smoke`, `installer-smoke`,
  `install-pin-bump`, `publish`) skip with the explicit blocked reason,
  so no partial release is ever signed or published; the staged draft
  is reclaimed by the train-draft-guard. The legacy marker-less #2866
  issue already blocks `macos` via the body fallback; the breaker is
  fail-open on any API/parse outage (warn + run everything) and never
  touches PR validation.
- chore(deps): gh-2875 dependency refresh — cupertino_http 2.4.0 → 3.3.0
  (release-blocking TestFlight SIGABRT fix, dart-lang/http#1894) plus the
  Tier 1 compatible batch across every manifest (root, flutter_app,
  packages/fa_ui, browser_ext/dart, dap_hub, fa_llm; npm e2e
  @playwright/test 1.66.1).
- cupertino_http 3.x is a native-assets build-hook package: the iOS
  Podfile `_NativeCupertinoHttp_*` link-flag block and the build-mobile IPA
  export gate are removed with the migration; both Podfile.locks
  regenerated (cupertino_http pod gone). Migration + cutover notes:
  docs/dependency-refresh.md.
- js_widget_runtime exact pin 0.4.213 → 0.4.215 (guarded by
  test/jsr_host_call_pin_guard_test.dart); Tier 2 majors (Firebase,
  dartssh2, wasm_run, …) explicitly deferred with recorded decisions and
  constraint caps so they cannot resolve silently.
- feat(deps): fork sync phase 2 — every patched/pinned dependency now
  resolves from an IstiN-owned fork with an exact, recorded ref
  (gh-2878). `vendor/quickjs_runtime` syncs to
  `IstiN/quickjs_runtime@56187df` (0.4.10: Android bionic `-lpthread` link
  fix + bridge-level `QJS_ATOMIC_*` MSVC lowering; the three CodeQL
  widening casts are reapplied on top and the vendor pin guard moved to
  0.4.10). `vendor/dart_tui` carries the fork release metadata 2.0.1
  (`IstiN/dart_tui@c70dadf`, content already identical) with a new pin
  guard. `vendor/pty2` syncs to `IstiN/pty2@c90f42e` (0.5.8) and
  flutter_app consumes the same fork via a `../vendor/pty2` path override.
  `vendor/wasm_run*` and the inappwebview vendor/stub dirs are
  byte-identical to `IstiN/wasm_run@345b8db` /
  `IstiN/flutter_inappwebview@bfb19e45` and now carry VENDORED.md
  attribution. flutter_app git pins refresh: `fa_widgets_tool`
  `3aa82cfd`→`IstiN/fa_widgets@07c8e1e` (additive tool delta),
  `dart_git` `GitJournal@7e1b0547`→`IstiN/dart-git@e8ebb5b` (same tree +
  ownership marker), `flutter_js@74a11bf` confirmed as fork `master` HEAD.
  Tier 2 drop: `flutter_agent_memory` `^0.3.1`→`^0.4.0` root + app
  (additive embeddings/server/capability flags; capability-version guard
  moved to 0.4.). Dated deferrals recorded in `docs/vendor.md` +
  `docs/dependency-refresh.md`: dart_tui 3.7.1 / pty2 0.10.3 / wasm_run
  0.2.x rebase (fork-repo push), yoxterm 4.1.0 adoption (package rename +
  golden migration), publishing quickjs 0.4.10 / dart_tui 2.0.1 / pty2
  0.5.8 (manual first publish).
- fix(memory): the memory-provenance guard no longer red-flags unrelated
  PRs for simply writing memory — `test/memory/provenance_record_test.dart`
  now pins a FROZEN corpus-audit snapshot
  (`test/memory/provenance_corpus_audit.json`, generated by
  `scripts/gen_memory_provenance_snapshot.dart`) instead of the live
  `notes.length == 708` / `deleted.length == 267` literals, so a routine
  `memory_add` / offline auto-save note needs no PROVENANCE.md hand-edit
  (gh-2880; the #2877 `Expected: <708>, Actual: <709>` class is dead).
- fix(memory): real drift stays guarded and is now actionable — removed
  audited tombstones, audited-live notes vanishing or tombstoned without
  a reason entry, id collisions, empty/frontmatter-less note files, and
  missing/corrupted record sections or totals each fail with the exact
  id + fixing command; historical prose and headline totals are
  cross-checked against the frozen snapshot.
- docs(agents): `docs/agents/memory-usage.md` gains the "Corpus
  provenance audit" contract (historical vs live, what a `memory_delete`
  of a pre-audit note requires, when a snapshot regeneration is legal),
  mirrored in the `.fah/memory/PROVENANCE.md` header.

## Archive index

- [1.0.551.md](changelog/archive/1.0.551.md)
- [1.0.550.md](changelog/archive/1.0.550.md)
- [1.0.549.md](changelog/archive/1.0.549.md)
- [1.0.548.md](changelog/archive/1.0.548.md)
- [1.0.547.md](changelog/archive/1.0.547.md)
- [1.0.546.md](changelog/archive/1.0.546.md)
- [1.0.545.md](changelog/archive/1.0.545.md)
- [1.0.543.md](changelog/archive/1.0.543.md)
- [1.0.542.md](changelog/archive/1.0.542.md)
- [1.0.541.md](changelog/archive/1.0.541.md)
- [1.0.540.md](changelog/archive/1.0.540.md)
- [1.0.539.md](changelog/archive/1.0.539.md)
- [1.0.538.md](changelog/archive/1.0.538.md)
- [1.0.537.md](changelog/archive/1.0.537.md)
- [1.0.535.md](changelog/archive/1.0.535.md)
- [1.0.534.md](changelog/archive/1.0.534.md)
- [1.0.533.md](changelog/archive/1.0.533.md)
- [1.0.532.md](changelog/archive/1.0.532.md)
- [1.0.531.md](changelog/archive/1.0.531.md)
- [1.0.529.md](changelog/archive/1.0.529.md)
- [1.0.528.md](changelog/archive/1.0.528.md)
- [1.0.527.md](changelog/archive/1.0.527.md)
- [1.0.526.md](changelog/archive/1.0.526.md)
- [1.0.525.md](changelog/archive/1.0.525.md)
- [1.0.524.md](changelog/archive/1.0.524.md)
- [1.0.523.md](changelog/archive/1.0.523.md)
- [1.0.522.md](changelog/archive/1.0.522.md)
- [1.0.521.md](changelog/archive/1.0.521.md)
- [1.0.520.md](changelog/archive/1.0.520.md)
- [1.0.518.md](changelog/archive/1.0.518.md)
- [1.0.517.md](changelog/archive/1.0.517.md)
- [1.0.516.md](changelog/archive/1.0.516.md)
- [1.0.515.md](changelog/archive/1.0.515.md)
- [1.0.514.md](changelog/archive/1.0.514.md)
- [1.0.513.md](changelog/archive/1.0.513.md)
- [1.0.511.md](changelog/archive/1.0.511.md)
- [1.0.510.md](changelog/archive/1.0.510.md)
- [1.0.509.md](changelog/archive/1.0.509.md)
- [1.0.508.md](changelog/archive/1.0.508.md)
- [1.0.507.md](changelog/archive/1.0.507.md)
- [1.0.506.md](changelog/archive/1.0.506.md)
- [legacy-unreleased.md](changelog/archive/legacy-unreleased.md)
