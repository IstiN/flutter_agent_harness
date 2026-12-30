# vendor/ — patched dependency forks (KEEP)

`vendor/` holds **deliberate patched forks** of upstream packages. This note
is the written rationale the gh-2185 root-hygiene pass requires, so future
hygiene sweeps keep the directory instead of "cleaning" it away.

Since **gh-2878 (fork sync phase 2, 2026-12-30)** every fork carries an
explicit IstiN-owned downstream reference: the snapshot is synced to the
fork commit listed below, so "stale vendor delta" means "differs from that
commit". Exact refs and decisions also live in
`docs/dependency-refresh.md`.

| Vendor dir | Source fork @ ref | Version | Delta vs fork HEAD |
| --- | --- | --- | --- |
| `vendor/quickjs_runtime` | `IstiN/quickjs_runtime@56187df` | 0.4.10 (unpublished) | 3 CodeQL widening casts (`libbf.c`, `quickjs.c`); repo-hygiene pruning (no `.github/`, `.gitignore`, `pubspec.lock`) |
| `vendor/dart_tui` | `IstiN/dart_tui@c70dadf` | 2.0.1 | repo-hygiene pruning (no `.github/`, `docs/`, `website/`, tapes) |
| `vendor/pty2` | `IstiN/pty2@c90f42e` | 0.5.8 | `VENDORED.md` only |
| `vendor/wasm_run` | `IstiN/wasm_run@345b8db` (`packages/wasm_run`) | 0.1.0+2 | `VENDORED.md` only |
| `vendor/wasm_run_flutter` | `IstiN/wasm_run@345b8db` (`packages/wasm_run_flutter`) | 0.1.0 | `VENDORED.md` only |
| `vendor/flutter_inappwebview_macos` | `IstiN/flutter_inappwebview@bfb19e45` | 1.2.0-beta.3 | `VENDORED.md` only |
| `vendor/flutter_inappwebview_linux_stub` | `IstiN/flutter_inappwebview@bfb19e45` (`isti_stubs/…`) | 0.1.0-beta.1 | `VENDORED.md` only |
| `vendor/flutter_inappwebview_windows_stub` | `IstiN/flutter_inappwebview@bfb19e45` (`isti_stubs/…`) | 0.7.0-beta.3 | `VENDORED.md` only |
| `vendor/xterm` | none (upstream `TerminalStudio/xterm.dart` via yoloit) | 4.0.0 | dated yoxterm deferral — see `vendor/xterm/VENDORED.md` |

Non-vendor fork pins (flutter_app `pubspec.yaml`):

| Dependency | Reference |
| --- | --- |
| `flutter_js` | `IstiN/flutter_js@74a11bf6` (= `master` HEAD, `fix-jscore-multi-instance`) |
| `fa_widgets_tool` | `IstiN/fa_widgets@07c8e1e8` (refreshed from `3aa82cfd`) |
| `dart_git` | `IstiN/dart-git@e8ebb5bd` (was `GitJournal/dart-git@7e1b0547`; same tree + ownership marker) |
| `flutter_agent_memory` | hosted `^0.4.0` (IstiN-owned package; Tier 2 drop) — imported ONLY via the conditional barrel `lib/src/memory/fam_api.dart`: VM gets the full main barrel (`fam_io.dart`), web gets the ffi-free re-export (`fam_web.dart`) because 0.4.0's main barrel drags `sqlite3 → dart:ffi` into every dart2js compile; guard `test/memory/fam_web_safety_guard_test.dart` |
| `fa_hub_client` | hosted `^0.2.11` (IstiN-owned; already resolving 0.2.11) |

## Dated decisions (gh-2878, 2026-12-30)

- **Path vendor stays; git-ref overrides deferred.** Consuming the forks
  via synced snapshots (not `git:` overrides) keeps CI's
  `--enforce-lockfile` legs, offline builds and the publish-staging prune
  (`stage_publish_package.sh` drops `/vendor`) intact. Switching to git
  refs would re-plumb every platform leg at once — revisit per fork only
  when a fork starts publishing hosted releases (e.g. `quickjs_runtime
  0.4.10`).
- **xterm 4.0.0 kept; `IstiN/yoxterm@67474ad` (4.1.0) adoption deferred.**
  The fork renames the package (`xterm` → `yoxterm`) and 4.1.0 changes
  `TerminalView` rendering (host-provided scrollbar) — a UI + golden
  migration issue of its own.
- **flutter_inappwebview stays vendored 6.2.0-beta.3.** Upstream 6.2
  stable has not fixed the macOS floor/SwiftPM story; the fork `bfb19e45`
  mirrors the vendored payload exactly, so there is no content gap.
- **Scope-B fork upgrades (upstream rebase) deferred to the fork repos** —
  `dart_tui` 2.0.1 → 3.7.1, `pty2` 0.5.8 → 0.10.3, `wasm_run` 0.1.x →
  0.2.x need push access to the IstiN forks and per-fork migration
  evidence (platform build smokes); no silent pin drift — the targets are
  recorded in `docs/dependency-refresh.md`.
- **Publishing (Scope C) deferred** — `quickjs_runtime 0.4.10`,
  `dart_tui 2.0.1`, `pty2 0.5.8` stay git/path pins until a maintainer
  publishes (never to an upstream-owned package name; first publish of a
  new package name is manual per `docs/agents/commits-releases.md`).

## The switch: `pubspec_overrides.yaml`

The tracked `pubspec_overrides.yaml` points `dart_tui` at
`vendor/dart_tui`. Local + CI builds use the fork; the published
`flutter_agent_harness` package keeps the hosted dependency — **this file
never ships to pub.dev** (it is excluded from the publish payload). Do not
delete it as "leftover config": local and CI builds resolve `dart_tui`
through it.

## Publishing

`pub.dev` ships the hosted packages; the forks ride the repo checkout only
(`stage_publish_package.sh` prunes `/vendor` from the staged payload).
