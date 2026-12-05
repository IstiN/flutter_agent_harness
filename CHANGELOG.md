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
