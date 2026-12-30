# gh-2878 plan — fork sync phase 2 (consume IstiN forks)

Survey evidence (2026-12-30 fork SHAs verified via `git ls-remote`, forks cloned at pinned SHAs and diffed against `vendor/`):

| Fork @ ref | Local state today | Delta vs fork HEAD |
| --- | --- | --- |
| IstiN/quickjs_runtime@56187df (0.4.10) | `vendor/quickjs_runtime` 0.4.9 + Android pthread fix + CodeQL casts | Fork carries Android bionic fix + QJS_ATOMIC MSVC macros; fork LACKS our 3 CodeQL widening casts → sync = fork tree + casts reapplied + pin test 0.4.10 |
| IstiN/dart_tui@c70dadf (2.0.1) | `vendor/dart_tui` lib/test byte-identical | Only pubspec (2.0.0→2.0.1, IstiN homepage) + CHANGELOG |
| IstiN/pty2@c90f42e (0.5.8) | `vendor/pty2` byte-identical | Only pubspec (0.5.7→0.5.8, IstiN repo) |
| IstiN/wasm_run@345b8db | `vendor/wasm_run` + `vendor/wasm_run_flutter` byte-identical to fork `packages/*` | Attribution only |
| IstiN/flutter_inappwebview@bfb19e45 | macos pkg + linux/windows stubs byte-identical to fork `flutter_inappwebview_macos` / `isti_stubs/*` | Attribution + beta decision record |
| IstiN/yoxterm@67474ad (4.1.0) | `vendor/xterm` = package `xterm` 4.0.0 | Fork is a RENAME (`yoxterm`); 7 `package:xterm` imports + TerminalView scrollbar change → keep xterm 4.0.0, dated decision |
| IstiN/dart-git@e8ebb5b | app pin GitJournal@7e1b0547 | e8ebb5b = 7e1b0547 + ownership docs commit; switch URL/ref |
| IstiN/fa_widgets@07c8e1e | app `fa_widgets_tool` pin 3aa82cfd | fa_widgets_tool lib/bin additive only (+94 lines) → bump ref |
| IstiN/flutter_js@74a11bf | app pin already 74a11bf = master HEAD | None — verify comment stays accurate |
| IstiN/fa_hub_client@8206ae8 | hosted 0.2.11 already resolved (app lock) | None |
| IstiN/flutter_agent_memory@main | root/app `^0.3.1`, hosted 0.4.0 | 0.4.0 changelog = additive (embeddings/server/capability flags) → bump root+app to ^0.4.0, regen app lock, run memory tests |

## Tasks

- [ ] T1 Plan committed (this file + scope estimate).
- [x] T2 quickjs_runtime: sync `vendor/quickjs_runtime` to fork 56187df content (prune `.git/.github/pubspec.lock`), reapply 3 CodeQL widening casts, update `test/quickjs_runtime_vendor_pin_test.dart` (0.4.9→0.4.10, MSVC shim assertions → fork QJS_ATOMIC shape, keep pthread/cast checks), regen `flutter_app/pubspec.lock`.
  - verify: `dart test test/quickjs_runtime_vendor_pin_test.dart test/jsr_host_call_pin_guard_test.dart test/jsr_voxel_world_pin_guard_test.dart` green; `cd flutter_app && flutter pub get --enforce-lockfile` OK.
- [x] T3 dart_tui: vendor pubspec → 2.0.1 + IstiN homepage/repository/issue_tracker + CHANGELOG fork note; `docs/vendor.md` row update.
  - verify: `grep -rn "2\.0\.0" test/publish_staging_test.dart docs/vendor.md` shows no stale dart_tui pins; `dart test test/publish_staging_test.dart` green.
- [x] T4 pty2: vendor pubspec → 0.5.8 + IstiN repository; VENDORED.md fork ref; align flutter_app to same fork via `dependency_overrides: pty2: path: ../vendor/pty2`; regen app lock.
  - verify: pid escalation tests green; `cd flutter_app && flutter pub get --enforce-lockfile` OK.
- [x] T5 wasm_run/wasm_run_flutter: record fork ref 345b8db in `docs/vendor.md` (+ per-dir VENDORED.md attribution), confirm `scripts/check_lockfiles.sh` inventory unaffected.
  - verify: `bash scripts/check_lockfiles.sh` green; no content diff vs fork (re-run diff).
- [x] T6 flutter_inappwebview: record fork ref bfb19e45 + dated decision (keep vendored 1.2.0-beta.3 + stubs until upstream 6.2 stable fixes macOS floor/SwiftPM) in `docs/vendor.md` + VENDORED.md files.
  - verify: `dart test test/inappwebview_macos_pods_lane_test.dart test/nightly_desktop_leg_guard_test.dart` green.
- [x] T7 xterm/yoxterm: dated deferral decision recorded in `docs/vendor.md` (package rename + TerminalView scrollbar/golden cost).
  - verify: decision text present; no vendor/xterm content change.
- [x] T8 flutter_app git pins: `fa_widgets_tool` 3aa82cfd→07c8e1e; `dart_git` GitJournal@7e1b0547→IstiN/dart-git@e8ebb5b; flutter_js comment (74a11bf = master HEAD, no change); regen app lock.
  - verify: `cd flutter_app && flutter pub get --enforce-lockfile` OK; app `flutter analyze` clean.
- [x] T9 flutter_agent_memory: root `^0.3.1`→`^0.4.0`, app override → `^0.4.0`, regen app lock; fix any API drift in `lib/src/memory/`.
  - verify: `dart test test/memory` (root subset) green; `dart test test/flutter_app_memory_override_pin_guard_test.dart` green.
- [x] T10 Docs + changelog: rewrite `docs/vendor.md` fork table (source fork + exact ref + delta for every vendor dir), update `docs/dependency-refresh.md` refs, add `changelog/entries/gh-2878-fork-sync-phase-2.md`, record dated deferrals for scope B upgrades (dart_tui 3.7.1, pty2 0.10.3, wasm_run 0.2.x — need fork-repo push access) and scope C publishing (no pub credentials on CI runner; manual first-publish policy).
  - verify: docs render, refs match `git ls-remote` SHAs.
- [ ] T11 Full root suite `dart test --exclude-tags integration` on the final revision; fix regressions caused by the change.
  - verify: suite exit 0.
- [ ] T12 Close-out: remove `.dmtools/plan-snapshot.md`, write `outputs/gh-2878/response.md`.

## Decisions

- **Vendor snapshots stay as path deps; no git-ref switch for vendored forks.** `pubspec_overides.yaml` never ships (staging prunes `/vendor`), CI legs run `--enforce-lockfile` against committed locks, and offline legs must resolve without network. Fork consumption is via synced snapshots pinned to exact fork SHAs; refs recorded in `docs/vendor.md`. Git-ref switching (open-question default) is deferred with this dated decision — it would re-plumb every platform leg at once.
- **quickjs_runtime = fork tree + CodeQL casts reapplied** (fork lacks them; casts are value-identical and required by the CodeQL gate + pin test).
- **pty2 app alignment via path override** (same pattern as dart_tui/quickjs app overrides; hosted pty2 has no `pid`).
- **xterm 4.0.0 kept; yoxterm adoption deferred** — renamed package, 7 import sites, TerminalView rendering change → golden churn; dedicated follow-up.
- **js_widget_runtime stays 0.4.213** — vendored quickjs 0.4.10 satisfies its `^0.4.9` constraint; a runtime bump is not required by this issue's fork inventory.
- **Scope B (fork upgrades to upstream latest) and Scope C (publishing) deferred with dated decision** — require push access to IstiN fork repos / pub.dev publisher credentials absent on this runner; recorded in docs + changelog per AC4.

## Open questions

- Fork push credentials for scope B upgrades — workaround: dated deferral + exact upstream targets recorded.
- pub publishing (quickjs 0.4.10, dart_tui 2.0.1, pty2 0.5.8) — workaround: keep git/path pins (ticket's own fallback) until a maintainer publishes.
