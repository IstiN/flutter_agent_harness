# Provenance — restored project memory (PR #2619) + gh-2626 revisit

The project-memory corpus under `.fah/memory/` holds **801 live notes and
172 tombstones**. The original corpus (955 live notes and 6 tombstones) was
restored by `MemoryHistoryRecovery` + `MemoryFileMirror.projectTo` from the
pre-gh-2185 project memory (gh-2607, "zero silent losses" auditable from
origin alone). The gh-2626 relevance pass then reviewed all 955 notes and
deleted the stale ones via the real `memory delete` tombstone flow
(`flutter_agent_memory` 0.2.5, `KBMemoryStore.deleteRecord` → tombstone file
+ `deleted/` record + DELETIONS.md ledger + revision bump; never `rm`).

gh-2626 tombstoned 166 ids, of which two were superseded by re-adds with
corrected wording: n_0004 → n_0451_138e (same leg; its `fa-local/bundle`
claim misread a gitignored path) and, in the gh-2626 rework lap,
n_0789 (+ the fa1.dev half of n_0787) → n_0452_49a4 — review correctly
flagged that the Pages deploy machinery still exists at HEAD
(`.github/workflows/pages.yml` deploys on every push to main); only the
extension-zip-via-Pages + Last-Modified-watcher part died with gh-1684
(`pages.yml:109-114`: "the Chrome extension no longer ships on the site").
The original corpus therefore contributes 790 kept notes; the 791st is a
post-revisit re-add. Split of the restored keepers: **766 ids traced to pushed
refs** and **24 ids from local-only** operator history. More notes were
added after the revisit — two with gh-2635 (n_1031_7fb8 — the
dart2js interop-error-mapping pitfall, n_1032_5279 — the drive web E2E
bundle/CI bootstrap requirements), two with the gh-2660 rework laps
(n_1031_c8e6 — the keyless contract, n_1032_3008 — the keyless
media/rework contract), one with the gh-2651 fix (n_1033_5bfd — the
fa_ui chat-history streaming verdict: the list layer is proven stable
in-repo; the drop lives in yoclip_player's out-of-tree fa_chat_adapter),
one with the gh-2715 CI-recovery rework lap (n_1034_350a — the
`vpinned` pointer-release ground truth + the `gh run rerun --failed`
tag-train recovery addendum), and one with the gh-2753 rework lap
(n_1035_ca4d — the factory
dev-review lane's PR↔ticket discovery gotcha: the matcher reads the PR
title/head branch only, never the body, so a PR linked to an epic only
through body text is invisible to the epic's lane and its
"no verdict found" gate fails — carry the ticket key in the PR title),
and one with the gh-2755 ci-red recovery (n_1036_5eff — the
dead-fa-m5 zombie recipe: a self-hosted runner killed mid-job hangs its
job `in_progress` forever (timeout-minutes is runner-enforced), the
gh-1903 read-only watcher burns its 200-min bound, `in_flight()` then
makes every next train adopt-watch the corpse — `gh run cancel` the
child + `gh run rerun --failed` the tag train), and one with the
gh-2786 ci-red recovery (n_1037_88f8 — the clobber-upload 408 strand:
a child producer re-uploading an asset name the parent train's
binaries job already attached deletes the draft asset first, then the
upload body dies with `HTTP 408`, leaving the draft WITHOUT that
publish-blocking asset — rerun the child `--failed` to re-attach,
verify the required set, then `gh run rerun --failed` the tag train),
and one with the gh-2807 ci-red reseed (n_1038_d1a8 — the stale app
size floors: a jsr upgrade reds the app budget gates unless EVERY floor
moves — the x64 floor is the gate's own `--reseed` output for the
failing run's printed table, arm64/iOS bump only the jsr-verified rows,
and the per-ticket pin test travels with the floor):
**801** live notes total. This record is
documentation pinned by `test/memory/provenance_record_test.dart` — update
both together.

## Counts (after the gh-2626 revisit)

- 801 live notes (`notes/`) + 172 tombstones (`deleted/`); no id collisions.
  - gh-2626 baseline: 791 live (790 restored keepers + 1 post-revisit
    re-add).
  - +2 post-restore additions (gh-2635, PR #2652 rework): n_1031_7fb8
    (dart2js `[object Object]` interop-error-mapping pitfall) and
    n_1032_5279 (the drive web E2E bundle/CI bootstrap requirements) —
    agent-authored notes landed with the gh-2635 chrome E2E.
  - +2 gh-2660 rework additions: n_1031_c8e6 (the keyless contract) and
    n_1032_3008 (the keyless media/rework contract).
  - +1 gh-2651 fix addition: n_1033_5bfd (the fa_ui chat-history
    streaming verdict) — landed with the gh-2651 dev commit.
  - +1 gh-2715 PR-rework addition: n_1034_350a (the CI triage addendum:
    the `vpinned` pointer-release ground truth + the
    `gh run rerun --failed` tag-train recovery playbook) — landed with
    PR #2716.
  - +1 gh-2753 PR-rework addition: n_1035_ca4d (the factory dev-review
    lane's PR↔ticket matcher reads the PR title/head branch only —
    epic-linked work must carry the ticket key in the PR title) —
    landed with PR #2753.
  - +1 gh-2755 ci-red recovery addition: n_1036_5eff (the dead-fa-m5
    zombie recipe: self-hosted `timeout-minutes` is runner-enforced, so a
    runner killed mid-job hangs its job `in_progress` forever; the
    gh-1903 read-only watcher burns its full bound and `in_flight()`
    makes every next train adopt-watch the corpse — cancel the child,
    `gh run rerun --failed` the tag train) — landed with PR #2756.
  - +1 gh-2786 ci-red recovery addition: n_1037_88f8 (the
    clobber-upload 408 strand: a child producer re-uploading an asset
    name the parent train's binaries job already attached deletes the
    draft asset first, then the upload body dies with `HTTP 408`,
    leaving the draft without the publish-blocking asset — rerun the
    child `--failed` to re-attach, verify
    `scripts/release_required_assets.txt`, then `gh run rerun --failed`
    the tag train) — landed with PR #2788.
  - +1 gh-2807 dev addition: n_1038_d1a8 (ci-red shape #3 — a
    js_widget_runtime upgrade shipping larger three.js bundles reds the
    app size-budget gates unless EVERY floor is reseeded; the reseed
    playbook: x64 floor = the gate's byte-exact `--reseed` output for
    the failing run's printed manifest table, arm64/iOS = bump-only the
    jsr-verified rows, and the floor pin test travels per-ticket) —
    landed with PR #2808.
- gh-2626 pass: 164 permanent deletions + 2 delete-then-re-add
  (n_0451_138e, n_0452_49a4); 3 notes kept with open questions for the
  owner (see the revisit report).
- gh-2626 rework lap: two disclosed flutter_agent_memory 0.2.5 defects
  (`memory delete` CLI option mismatch; `gc` double-fingerprint blind
  spot) filed upstream — IstiN/flutter_agent_memory#5.
- Secrets byte-scan over every deletion candidate's text before execution:
  no credential-shaped values (only token-type prose like `github_pat_`
  prefixes and the public VS Code client id).

## gh-2607 restore reconciliation (historical, unchanged)

`git log --all --reverse --date-order --name-status -- memory/note
memory/question memory/answer memory/deleted` over the pushed refs yields
941 unique `memory/` paths = 935 live paths (all `memory/note/`; no
`question`/`answer` records ever existed) + 6 `memory/deleted/` paths, i.e.
935 distinct live ids.

- 929 of them were in the restored corpus; the other 6 live ids are exactly
  the 6 restored tombstones (deletion wins).
- Every one of the 935 pushed live paths read clean at its last content
  commit; the recovery saw 962 live paths = 935 pushed + 26 local-only +
  1 unreadable operator-local path, bounded and never pushed.

### Local-only notes kept after the revisit (24)

n_0973_7ab8 n_0974_c55a n_0975_1da2 n_0975_4b78 n_0976_22dd n_0977_37aa n_0978_4942 n_0979_9363 n_0980_b7f7 n_0981_0d29 n_0982_eb81 n_0983_3553 n_0984_32a7 n_0985_626e n_0986_437f n_0987_db29 n_0988_b910 n_0989_dd8d n_0990_be13 n_0991_19c5 n_1003_b156 n_1003_d081 n_1009_aa11 n_1010_a55a

### Tombstones (6 restored ids)

n_0493_2cd3, n_0662_767e, n_0746_332c, n_0753_a4dc, n_0760_b3e5,
n_0768_89ea.

### gh-2626 revisit — deleted ids with reasons (165)

- n_0015_02bdbbd8 — claims history hard limit removed; 2000-line cap still in fa_tui.dart
- n_0020_4cb613c6 — media gen tools now IN CLI (generate_image.dart/generate_video.dart exist)
- n_0043_5a11ffb0 — finished worktree perf-round status snapshot
- n_0052_2c0be56f — fa_widgets M0 push status snapshot (ece0009)
- n_0053_49c8ae2f — publish-catalog workflow green run status snapshot
- n_0054_0a978ced — perf round 2 complete status snapshot
- n_0055_7c4106ae — perf push commit-range status snapshot
- n_0057_94eb3c23 — phantom #3 hypothesis superseded by the real root-cause note
- n_0059_649fe9ad — perf round status confirmation snapshot
- n_0060_d4dd13a6 — final handoff state snapshot (restart era)
- n_0061_1883841c — user feedback on landed flush optimization (round closed)
- n_0062_7f92db83 — ctx-overflow round handoff snapshot
- n_0075_e672a41b — busy-phase labels shipped-status snapshot (feature is on main)
- n_0081_262f5fb3 — bare-fa always-fresh claim superseded by --resume/folder sessions
- n_0084_9261bd53 — rogue-process warning tied to finished perf worktree
- n_0099_0a099155 — autonomous-rounds directive scoped to finished perf initiative
- n_0116_105c09f3 — bundled demo-widget asset layout superseded (assets/apps gone; catalog-only)
- n_0138_d4f7673e — widgets-agent session status snapshot (RU)
- n_0144_7bfa5032 — fa v0.1.219 shipping status snapshot
- n_0153_5ceab404 — typing-lag root cause CLOSED v0.1.220 (solved, version status)
- n_0154_0a1e1919 — typing-lag root cause fixed v0.1.221 (solved, version status)
- n_0155_38f6dcf2 — fa v0.1.219 shipped status snapshot
- n_0156_2fef7459 — lag traced to stale instance (solved incident narrative)
- n_0165_14de178f — v0.1.223 input-frame priority shipping status
- n_0166_34c6bfe6 — v0.1.224 per-cwd-slug messaging root SUPERSEDED by ~/.fah/messages root
- n_0167_dadb504c — v0.1.225 caret visibility shipping status
- n_0176_dea2f636 — agreed perf backlog superseded by shipped 0.1.23x work
- n_0178_723a9e79 — pre-0.1.219 job-log collision narrative (superseded by job-id note)
- n_0181_6023bdf9 — v0.1.227 tuiTextWidth fast path shipping status
- n_0182_b7a54611 — v0.1.229 memory_delete shipping status
- n_0183_49a98986 — v0.1.230 sticky-echo cache shipping status
- n_0184_e090b92a — v0.1.231/232 flush interval shipping status
- n_0200_e2215e90 — v0.1.233 schedule_message shipping status
- n_0201_1dd3d445 — v0.1.234 memory_delete routing shipping status
- n_0202_52f35b5d — copilot provider plan superseded (shipped: copilot in catalog/fa_llm)
- n_0203_2e9342cf — copilot multi-account plan superseded (shipped)
- n_0204_c1a74e7b — copilot plan correction superseded (shipped)
- n_0205_d0fd4d0f — copilot plan checklist status superseded (shipped)
- n_0207_caf510cd — codex provider plan superseded (chatgpt-codex entries shipped)
- n_0217_05526422 — flutter_agent_memory ^0.1.1 pin fact stale (now ^0.2.4/0.2.5)
- n_0221_4a145740 — streaming perf milestone chain status (0.1.222-0.1.234)
- n_0222_ce8609e5 — v0.1.237 provider-kind status (superseded by clean n_0228 fact)
- n_0224_0d925e35 — v0.1.239 macOS build fix status
- n_0225_ea7f7567 — /tmp-clone missed-gates incident (lesson lives in no-clones directive)
- n_0229_c065893d — stale pubspec lock incident narrative (macOS app, solved)
- n_0206_81f9219b — v0.1.236 thinking-freeze root-cause status (solved; invariant kept in n_0523/n_0534)
- n_0230_6a745672 — release-chain status snapshot (latest 0.1.239)
- n_0232_eb74c6db — app-suite repair round status (14 red tests fixed)
- n_0233_b1d96cf1 — 0.1.240 compaction-hang fix status (solved)
- n_0234_58badb9e — v0.1.240 deploy status snapshot
- n_0237_e847fd5f — clone-missed-gates gotcha (lesson lives in no-/tmp-clones directive)
- n_0250_f68f550a — v0.1.241 shipping status (facts covered by remote-catalog notes)
- n_0259_f9c86aa3 — test-count snapshot (moving number; CRAP fact covered elsewhere)
- n_0261_f2c5eb75 — session-era heredoc bug narrative (transient tooling)
- n_0291_44876b0b — test baseline after v0.1.242 status snapshot
- n_0292_b4f30e0d — media picker keyName propagation shipping status
- n_0304_5b4c79e5 — PR #1 follow-up request (shipped since)
- n_0312_610e0d60 — version-span release status (CI auto-release covered by n_0048)
- n_0342_74bfb7ee — apps panel overhaul commit status snapshot
- n_0343_5c98e411 — preview shim->runner transition progress note (self-timed)
- n_0349_ec5f8861 — second-instance presence suggestion superseded by shipped presence/lease machinery
- n_0350_d71c61e4 — manifest platforms + m3-showcase port status snapshot
- n_0351_4fa36d9d — inbox mailbox routing to ephemeral instance id
- n_0352_0ae1df68 — round-2 launcher fixes status snapshot
- n_0357_c1b241b2 — inbox mailbox routing to ephemeral instance id (jsr)
- n_0402_938dbade — presence-lock gap closed by shipped FileSessionLeaseStore machinery
- n_0414_2e514714 — widgets-agent direct-contact note (ephemeral instance era)
- n_0423_24ccf732 — manual CHANGELOG merge guidance superseded by generated changelog (gh-2463)
- n_0425_996b5461 — PR#7 merged/released status snapshot
- n_0426_27c9d779 — PR#7 copilot model listing fix status (machinery facts live in 0428/0429)
- n_0427_caf0229d — PR#7 token cleanup status snapshot
- n_0444_c1b0a4b7 — widget count inventory snapshot (moving number; catalog.json is truth)
- n_0453_ced0_cb77cb6f — 0.2.1 release announcement (superseded by 0.2.5)
- n_0454_c82b_caa4a08b — self-timed: appendFile now implemented in ExecutionEnvKbStorage
- n_0456_8e7b_1d458fa4 — projectPath ./memory pointer superseded (gh-2185 consolidated; config header says so)
- n_0459_c013_134f38ff — v0.1.268 busy-loop fix status (solved)
- n_0460_e3ae_d12950c9 — busy-loop fix TDD narrative (solved)
- n_0463_43b5_195d8b03 — roadmap restatement (dup of n_0450; memory role shipped)
- n_0464_9d76_c0eaa742 — machine-state flutter-test-broken note superseded by n_0467 resolution
- n_0465_7543_5a60c0c3 — flame_3d handoff to mailbox (resolved by n_0467)
- n_0467_a7eb_4dc86bb3 — flame_3d breakage RESOLVED status (solved)
- n_0468_11f4_82a34b96 — PR #3-specific inline-comment request (PR era closed)
- n_0474_2c73_83b12627 — old release convention superseded (bot bumps + changelog entry files)
- n_0475_2ee6_3aac9d4c — flame_3d incompatibility breakage note (resolved)
- n_0482_c746_c6975fbf — per-folder model memory shipping status (facts in n_0487/n_0517)
- n_0483_10f9_7ad2de1b — main-carries-all-work status snapshot
- n_0486_2af6_db42d418 — fa version/main state snapshot
- n_0490_8753_538d6cd1 — bash /dev/tty hang bug superseded by GIT_TERMINAL_PROMPT=0 default (verified)
- n_0491_bf2b_41f4fbdd — permission-prompt selector request SHIPPED (n_0501 selector exists)
- n_0492_ed2d_1698adfc — 87-failing-tests era snapshot (resolved)
- n_0499_b6f3_627ad92e — origin file:// + deleted github_real incident (repaired era; GitHub remote real now)
- n_0525_59b7_ce225c0e — audit commit-list status snapshot
- n_0528_f299_90434fc7 — origin file:// no-op-by-design note (repaired era)
- n_0532_27b5_e9db55f8 — CPU burn investigation status (root-caused in n_0542)
- n_0535_d1e2_1e61e949 — cube feature complete+pushed status
- n_0538_a0b7_6ce08c2c — YoloIT.app launch diagnostic (resolved incident)
- n_0543_b9e1_1efee8d7 — RU duplicate of CPU storm note (n_0542 kept)
- n_0464_5b25_099ec3b3 — memory-agent roadmap restatement (dup family of n_0450/n_0463)
- n_0509_cea0_1d0fd00d — origin file:// mirror note (repaired era; real GitHub remote now)
- n_0547_aab2_dbd1c736 — steering fixes commit status snapshot
- n_0551_32a9_0b95fcc9 — PR #4 backoff upstream status (resolved)
- n_0558_e4ab_df3b9e41 — origin file:// self-mirror superseded by n_0579 (real GitHub pushes now)
- n_0563_f8ba_2df59df1 — url.insteadOf redirect incident (resolved; rule removed per n_0579)
- n_0564_61e5_74b47286 — history grafting procedure narrative (done once)
- n_0568_e233_835c368c — upstream golden staleness note (one-time sync)
- n_0582_1df0_9ac0f66f — pending inbox promise to ephemeral instance
- n_0583_7c0c_d24514ca — issue #24 assignment status (closed, shipped v0.1.294)
- n_0587_3d79_5849d023 — shipped UI work commit status snapshot
- n_0588_c8c9_b3798a96 — pub.dev publish-dead incident (fixed 2026-09-05)
- n_0591_437a_99adde01 — pub publish silent-failure incident narrative (resolved)
- n_0596_9da1_ce868999 — README Phase-0 status note (README updated; claim stale now)
- n_0606_974c_a76e1d3c — PR #26 requirements list (PR closed)
- n_0607_07d3_ec973c95 — PR #26 review findings (resolved)
- n_0609_9f8c_5292e25a — TUI quadratic-regex freeze (fixed)
- n_0613_d87c_309f34a7 — peer agent fabric address (ephemeral instance)
- n_0615_9f38_d56d9c2a — discovery fix pushed commit status
- n_0623_6629_0b5781fc — binary/app version state snapshot
- n_0625_137d_dc122fdd — issue #24 closure status snapshot
- n_0628_2006_b6a8113a — golden-guard duplicate-key fix commit status
- n_0650_9a1b_3f53c436 — truncated-id mail fix status (solved f76f88ff)
- n_0651_a369_ecbe4534 — v0.1.311 session hang cause (fixed)
- n_0652_d0a9_7716740a — widgets-agent sync request (ephemeral instance era)
- n_0653_9cd3_d7443511 — 37 pre-existing flutter_app failures snapshot
- n_0654_258d_7aec1dd5 — dead-mailbox fix status (solved; dup of n_0650)
- n_0656_5bd5_6927677d — release v0.1.313 status snapshot
- n_0671_6165_a17550be — 24 pre-existing red tests snapshot (stale state)
- n_0720_f7e7_863b930a — approval-flow fix commit status (contract kept in n_0722)
- n_0733_afcf_1bb30208 — CodeMie cookie sign-in shipped commit status
- n_0749_8686_f05aa618 — PR #66 merged status
- n_0780_77c8_6a5c6909 — 37 pre-existing failures snapshot (stale state)
- n_0788_1571_a6fcb584 — PR #73 merged status
- n_0789_ccad_de65fffa — fa1.dev 5-min deploy watcher mechanics
- n_0787_a1f6_f45699de — fa1.dev 5-min deploy watcher mechanics
- n_0797_6201_12ebf5c0 — planned /dap UX superseded by shipped menu (n_0804/n_0838)
- n_0800_74a3_337c4d9d — dap_hub pub-ready PR #78 status
- n_0801_32da_d0b0bb30 — RawWsConnection hang fix status (lesson kept in n_0798)
- n_0806_d01b_b5c81b91 — 4 pre-existing flutter_app gate failures snapshot
- n_0828_ddbe_69c6ef41 — clean-tree gate failures from others' WIP (era state)
- n_0833_d1b3_2c80d3d4 — REDACTED-filename gate failures snapshot (era state)
- n_0842_c1dc_51aa5fc5 — fixed bug _applyDapConfig status
- n_0843_96b1_19ca5721 — fixed bug status envelope read status
- n_0846_cccd_0f835ac8 — --no-verify golden-red era note (stale state; escape in n_0584)
- n_0848_dbd1_89ca3a2b — version state snapshot 0.1.328 / PR #87
- n_0873_7b97_ab08da1d — hub.bind secret + enrolled race fix status (solved)
- n_0877_6ee3_1b986d91 — prompt budget <=500 superseded by <=700 (n_0850)
- n_0878_1041_7434dd03 — issue #81/PR #82 completed status
- n_0879_2034_dfaace0c — issue #85 pair-integrity filed status (shipped: tool pairing in agent loop)
- n_0880_6bce_74a98b72 — issue #89 Outlook add-in filed status (shipped: office_addin/ exists)
- n_0883_2e7c_b4991362 — shared-checkout WIP files era note
- n_0893_0073_4ae39f2e — dap-slash-flow branch state snapshot
- n_0896_88aa_b72c0f82 — DAP password flow fix commit status
- n_0897_5aae_572e6b5a — session switching fix commit status
- n_0898_9f2a_c33f113f — build/deploy version state snapshot
- n_0901_a47e_342073e0 — 4 PTY failures machine-state snapshot
- n_0903_a2e7_6e930db1 — open bug session-switching snapshot (era)
- n_0919_9cd8_3d562e7b — open bug first-session-select snapshot (era)
- n_0951_d001_58c1b898 — dap-slash-flow branch + PR #145 state snapshot
- n_0960_6551_84a56b08 — dap-slash-flow work state snapshot
- n_0971_a3f2_8b29f16e — issue #355 fix status
- n_0972_4a03_8e5926ca — issue #496 fix status
- n_0974_87c4_b7b3610d — issue #503 fix status
- n_0974_e9c3_d64daac4 — gh-957 gated on #948 (superseded)
- n_0974_eb3b_5f3e3071 — gh-957 executed status
- n_0975_ebf8_d624b4f9 — CI-retrigger gotcha (third copy of bot-token-no-CI fact)
- n_0976_f1a2_8bd55fd6 — gh-968 fix status

## Method (gh-2626 pass)

Per-note judgment against the CURRENT checkout (paths verified with
`ls`/`grep`, version claims against pubspec/CHANGELOG/CLI surface), then
`KBMemoryStore.deleteRecord` per id (0.2.5; the CLI wrapper
`agent_memory memory delete` is broken in 0.2.5 — registry parser does not
declare `--text`/`--no-graph` that the handler reads — so the same deletion
service was driven directly). Tombstone-content leftover files (the
double-fingerprint names the 0.2.5 `gc` cannot see) were swept by a
`MemoryFileMirror.projectTo` convergence pass with a wide id-listing
adapter; live files were verified byte-identical before/after.

## Forward note

Kept-with-questions (3, awaiting owner): n_0064_7e121a8a (open
resume-stall bug — cannot verify fixed-on-main from this checkout),
n_0085_f87eecad and n_0102_8b23f8e8 (post-mortems whose fix state could not
be verified here).
