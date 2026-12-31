# Dependency refresh — fork refs, audit commands, bump policy (gh-2875 + gh-2878)

## Fork refs — exact source of truth (gh-2878)

Single source of truth for **which exact IstiN fork ref every patched or
pinned dependency resolves to** downstream. Keep in sync with
`docs/vendor.md` (rationale + deltas) and the committed lockfiles
(`scripts/check_lockfiles.sh` enforces them).

| Dependency | Source | Exact ref | Consumed as |
| --- | --- | --- | --- |
| `quickjs_runtime` | `IstiN/quickjs_runtime` | `main` @ `56187df` (0.4.10, unpublished) | `vendor/quickjs_runtime` path (root `pubspec_overrides.yaml` + app override) |
| `dart_tui` | `IstiN/dart_tui` | `main` @ `c70dadf` (2.0.1) | `vendor/dart_tui` path (root + app overrides) |
| `pty2` | `IstiN/pty2` | `main` @ `c90f42e` (0.5.8) | `vendor/pty2` path (root dev dep + app override) |
| `wasm_run` | `IstiN/wasm_run` | `main` @ `345b8db` (`packages/wasm_run`, 0.1.0+2) | `vendor/wasm_run` path |
| `wasm_run_flutter` | `IstiN/wasm_run` | `main` @ `345b8db` (`packages/wasm_run_flutter`, 0.1.0) | `vendor/wasm_run_flutter` path |
| `flutter_inappwebview_macos` + linux/windows stubs | `IstiN/flutter_inappwebview` | `master` @ `bfb19e45` | vendor dirs + app path overrides |
| `flutter_js` | `IstiN/flutter_js` | `master` @ `74a11bf6` | app git pin (exact SHA) |
| `fa_widgets_tool` | `IstiN/fa_widgets` | `main` @ `07c8e1e8` | app git pin (exact SHA) |
| `dart_git` | `IstiN/dart-git` | `master` @ `e8ebb5bd` (= GitJournal `7e1b0547` + ownership docs) | app git pin (exact SHA) |
| `flutter_agent_memory` | IstiN-owned, hosted | `^0.4.0` (pub.dev) | root dep + app override via the conditional barrel `lib/src/memory/fam_api.dart` (VM: main barrel; web: `fam_web.dart` ffi-free re-export — 0.4.0's main barrel exports `memory_embedding_index.dart` → `sqlite3` → `dart:ffi`, fatal for dart2js; `dart:io` imports are tolerated by the web compiler, so only the ffi taint is routed around). Upstream fix to file: export the index/hybrid surface from a VM-only barrel. Guard: `test/memory/fam_web_safety_guard_test.dart`. |
| `fa_hub_client` | IstiN-owned, hosted | `^0.2.11` / `^0.2.10` (resolves 0.2.11) | root/app deps |

## Pending upstream rebase (dated 2026-12-30 — deferred to the fork repos)

| Fork | Now | Upstream target | Notes |
| --- | --- | --- | --- |
| `IstiN/dart_tui` | 2.0.1 | upstream **3.7.1** | rebase keyboard-protocol/paste/editor/renderer patches, keep 800+ tests |
| `IstiN/pty2` | 0.5.8 | upstream **0.10.3** | port `pid` onto the native-assets hook architecture; drop vendor once upstream ships `pid` |
| `IstiN/wasm_run` | 0.1.0+2 / 0.1.0 | upstream **0.2.0+2 / 0.2.0+1** | flutter_rust_bridge 1.x→2.x port, keep committed jniLibs strategy |
| `IstiN/quickjs_runtime` | 0.4.10 (git/path pin) | publish/tag **0.4.10** | verify `js_widget_runtime 0.4.215` (`^0.4.9`) stays satisfied |
| `IstiN/flutter_inappwebview` | 6.2.0-beta.3 vendor | **6.2 stable** | wait for the macOS floor/SwiftPM fix, then drop vendor/stubs |
| `IstiN/yoxterm` | not consumed (`xterm` 4.0.0) | adopt **4.1.0** | package rename + TerminalView scrollbar migration (goldens) |
| `IstiN/flutter_js` | `74a11bf6` on master | keep synced with upstream **0.8.7+** | retest JSC multi-instance disposal |

Publishing (Scope C): `quickjs_runtime 0.4.10`, `dart_tui 2.0.1`,
`pty2 0.5.8` stay git/path pins until a maintainer publishes under the
IstiN namespace — never against upstream-owned pub.dev names.
Publishing (Scope C): `quickjs_runtime 0.4.10`, `dart_tui 2.0.1`,
`pty2 0.5.8` stay git/path pins until a maintainer publishes under the
IstiN namespace — never against upstream-owned pub.dev names.

The `js_widget_runtime` exact pin rides `main`'s gh-2875 bump (**0.4.215**,
guarded by `test/jsr_host_call_pin_guard_test.dart`); the vendored
quickjs_runtime 0.4.10 fork satisfies its `^0.4.9` constraint.

---

## gh-2875 audit record (2026-12-30) — audit commands, bump policy, cutover decisions

Reproducibility + decision record for the gh-2875 dependency refresh: how
the audit was produced, which bumps landed, and every Tier 2
(major/breaking) decision with its rationale. It complements
[docs/vendor.md](vendor.md) (why vendored forks exist). Rows below record
the state gh-2875 landed; where gh-2878 consumed the deferred follow-up
(e.g. `flutter_agent_memory` 0.4.0, the #2878 fork table above), the
fork-refs table above is the current state.

## How to reproduce the audit

```bash
# Dart/Flutter — per manifest (root, flutter_app, packages/*, browser_ext/dart,
# office_addin/dart): outdated + resolvable-target check
(cd <manifest-dir> && dart pub outdated --json)      # or: flutter pub outdated --json

# npm e2e locks
(cd browser_ext/e2e && npm outdated)
(cd office_addin/e2e && npm outdated)

# Lockfile enforcement (inventory + path-pin + darwin pod-sync)
bash scripts/check_lockfiles.sh

# Discontinued / retracted / advisory direct deps: read `pub outdated --json`
# `.disabled` / `discontinued` fields per entry (AC6), plus
# https://pub.dev/packages/<pkg>/versions for retraction flags.
```

Rules that held this refresh together:

- **No blanket `pub upgrade`** — vendored/path/git pins (`dart_tui`,
  `quickjs_runtime`, `wasm_run*`, `flutter_inappwebview_macos`, `flutter_js`
  fork, `fa_widgets_tool`, `dart_git`, exact Firebase pins) must never move as
  a side effect. Bumps are constraint-floor edits plus targeted
  `dart pub upgrade <pkgs>` per manifest.
- **Constraint floors record intent**: each bumped direct dep gets its floor
  moved to the audited target (`http: ^1.7.0`), and held-back majors get a
  floor that CAPS below the major (`flutter_agent_memory: ^0.3.2` stays
  `<0.4.0`). This keeps a future `pub upgrade` from silently taking a
  deferred Tier 2 major (E6).
- **Shared resolutions beat per-manifest tables**: fa_ui rides inside
  flutter_app's graph, so versions agree across both manifests (flutter_svg).

## Landed (Tier 0 + Tier 1)

- **Tier 0** — `cupertino_http` 2.4.0 → **3.3.0** in `flutter_app`
  (TestFlight SIGABRT fix, dart-lang/http#1894). 3.x is a native-assets
  build-hook package (no podspec, no pod): `hook/build.dart` compiles
  `src/native_cupertino_bindings.m` and the Flutter build links the asset,
  so the iOS Podfile's `_NativeCupertinoHttp_*` `-u`/`-exported_symbol`
  dead-strip dance and the build-mobile IPA export gate were removed with
  the migration. Podfile.locks regenerated (`cupertino_http` pod gone from
  both). Version floor pinned by `test/cupertino_http_version_guard_test.dart`
  (≥3.1.0) and `test/jsr_host_call_pin_guard_test.dart` travels with the
  js_widget_runtime pin.
- **Root** (`pubspec.yaml`): archive ^4.8.3, crypto ^3.0.8,
  flutter_agent_memory ^0.3.2, http ^1.7.0, image ^4.15.1, sqlite3 ^3.9.5,
  unorm_dart ^0.3.4.
- **flutter_app**: archive ^4.8.3, crypto ^3.0.8, flutter_dotenv ^6.0.2,
  flutter_map ^8.4.0, flutter_svg ^2.5.1 (see decision below), http ^1.7.0,
  image ^4.15.1, image_picker ^1.2.4, liquid_glass_widgets ^1.35.0,
  path_provider ^2.1.7, uuid ^4.7.0, web ^1.1.2,
  js_widget_runtime 0.4.213 → **0.4.215** (deliberate exact-pin bump).
- **packages/fa_ui**: flutter_chat_core ^2.9.1, flutter_chat_ui ^2.12.0,
  flutter_svg ^2.5.1, http ^1.7.0, liquid_glass_widgets ^1.35.0,
  path_provider ^2.1.7, url_launcher ^6.3.3, video_player ^2.14.1, web ^1.1.2.
- **Siblings**: browser_ext/dart (crypto ^3.0.8, http ^1.7.0),
  packages/dap_hub (crypto ^3.0.8), packages/fa_llm (http ^1.7.0);
  fa_voice_app + office_addin/dart re-resolved onto http 1.7.0 / crypto 3.0.8
  transitively (no manifest edits needed).
- **npm e2e**: `@playwright/test` 1.63.0 → **1.66.1** in both
  `browser_ext/e2e` and `office_addin/e2e` (package-lock.json regenerated,
  `npm ci`-reproducible); `@types/node` ^22.20.1 → ^22.20.8.

## Tier 2 decisions (explicit, none silent)

| Package | Latest | Decision | Why |
|---|---|---|---|
| firebase_core/analytics/crashlytics | 5.3.0 / 13.2.0 / 6.2.0 | **Defer** | Coordinated native Firebase SDK bump (pods currently 12.15.0; CocoaPods trunk stops publishing new Firebase pods after Oct 2026 — the eventual move is SwiftPM or a final pod train). Lands after the next TestFlight train, with iOS/Android/macOS/web build + Crashlytics smoke. Default per ticket open questions. |
| dartssh2 | 4.6.0 | **Defer** | Major SSH API/behavior change; needs the sandbox SSH test pass. |
| diffutil_dart | 5.0.0 | **Defer** | Diff/patch sandbox builtins must be re-verified. |
| wasm_run / wasm_run_flutter | 0.2.0+2 / 0.2.0+1 | **Defer** | Requires re-vendoring from upstream (vendor carries patched behavior; native-assets + FRB 2.x). This is ALSO the removal path for the discontinued transitive `js 0.6.7` (pinned by flutter_rust_bridge 1.82.6 in the wasm_run graph; FRB 2.x drops package:js) — see AC6 trace below. |
| pointer_interceptor | 0.10.1+3 | **Defer** | Web iframe/click handling; golden/widget pass required. |
| web_socket_channel | 3.0.3 | **Defer** | Network/voice WS behavior; integration tests. |
| pasteboard | 0.6.2 | **Defer** | Clipboard format behavior; newsroom paste tests. |
| cupertino_icons | 2.0.0 | **Defer** | Icon font swap; goldens. |
| flutter_agent_memory | 0.4.0 | **Defer** | Memory storage API change. Root + app floors capped at ^0.3.2 so the major cannot resolve silently. |
| dart_tui | 3.7.1 | **Keep vendored 2.0 fork** | Upstream 3.7.1 does not include the repo's keyboard-protocol fixes (`vendor/dart_tui`, pubspec_overrides.yaml). Default per ticket open questions; revisit by diffing upstream against the fork. |
| cross_file / desktop_drop (fa_ui) | 0.4.1 / 0.9.2 | **Defer** | Desktop/web file-drop tests. |
| js_widget_runtime | 0.4.215 | **Landed (Tier 1)** | The exact-pin bump the ticket lists in BOTH its Tier 1 app batch and its Tier 2 table — one deliberate bump, guarded by `test/jsr_host_call_pin_guard_test.dart`. |
| flutter_inappwebview | ^6.2.0-beta.3 | **Stay on beta line** | AGP 9-compatible coherent beta set; vendored macOS floor patch. Do not jump mid-beta. |

## Tier 2.5 — fork / pin decisions (2026-12-30)

Every patched dependency now has an `IstiN` fork carrying the local patches on
its main/default branch; **consuming the forks in `flutter_agent` and upgrading
each fork to latest upstream is the dedicated follow-up #2878** (kept out of
this PR so the Tier 0/Tier 1 refresh does not mix with fork rebases).

| Pin / fork | Current here | Fork head (2026-12-30) | Decision |
|---|---|---|---|
| `quickjs_runtime` (vendor) | 0.4.9 path override | `IstiN/quickjs_runtime` `56187df` (0.4.10 + Android bionic link) | keep path until #2878 syncs vendor to the fork (0.4.10 unpublished) |
| `dart_tui` (vendor/override) | 2.0.0 path override | `IstiN/dart_tui` `c70dadf` (2.0.1 local patches + 807 tests) | fork keeps keyboard/editor/renderer fixes; upstream 3.7.1 rebase + vendor sync in #2878 |
| `pty2` (vendor/dev) | vendor 0.5.7 + app hosted 0.5.6 | `IstiN/pty2` `c90f42e` (0.5.8 = upstream 0.5.7 + `pid`) | consume fork/0.10.3 port in #2878 |
| `wasm_run` / `wasm_run_flutter` | vendor 0.1.0+2 / 0.1.0 | `IstiN/wasm_run` `345b8db` (payload in `packages/`) | fork owns the FRB 1.x payload; 0.2.x native-assets/FRB 2 migration deferred to #2878 |
| `xterm` / `yoxterm` | vendor 4.0.0 | `IstiN/yoxterm` `67474ad` (4.1.0, already ahead) | evaluate 4.1.0 adoption in #2878; do not mix into UI bump PR |
| `flutter_js` override | `IstiN/flutter_js` ref `74a11bf6…` | `IstiN/flutter_js` master `74a11bf` (JSC multi-instance fix fast-forwarded) | keep SHA pin; switch ref/comment to master in #2878 |
| `js_widget_runtime` | 0.4.213 → **0.4.215** | `IstiN/flutter_js_widget_runtime` 0.4.215 | landed in this PR (guard travels) |
| `fa_widgets_tool` | git `3aa82cfd…` | `IstiN/fa_widgets` `07c8e1e` (2026-12-30, HomeKit v1.2.0) | pin update + validator tests in #2878 |
| `dart_git` | GitJournal `7e1b0547…` | `IstiN/dart-git` `e8ebb5b` (same upstream commit) | ownership-only fork; repoint in #2878 |
| `flutter_inappwebview` + `_macos` | beta 6.2.0-beta.3 + vendor patch/stubs | `IstiN/flutter_inappwebview` `bfb19e45` (macOS 14.0, SwiftPM removed, stubs) | keep beta + vendor patch; consume fork/drop stubs when 6.2 stable in #2878 |
| `flutter_agent_memory` | 0.3.2 (floor caps <0.4.0) | `IstiN/flutter_agent_memory` `61cdc06` (0.4.1 local main) | 0.4.0 API migration + floors in #2878 |
| `fa_hub_client` | 0.2.11 | `IstiN/fa_hub_client` `8206ae8` (0.2.11) | current; track on release |

## flutter_svg 2.6.0 — verified NOT eligible in the app graph

The ticket's per-manifest table lists 2.5.1 (flutter_app) and 2.6.0 (fa_ui).
In one shared resolution fa_ui's constraint applies to flutter_app's graph:
flutter_svg 2.6.0 requires `vector_graphics_compiler ^1.3.6` → `cli_util
^0.6.x`, while `flutter_launcher_icons` (latest 0.14.4, verified 2026-12-30)
still pins `cli_util ^0.4.1` → unsolvable. Both manifests therefore take
**^2.5.1** (lock 2.5.1 in the app graph; fa_ui's standalone resolution may
float higher — the app lock is the shipped one). Revisit when
flutter_launcher_icons drops its cli_util pin.

## AC6 — discontinued/advisory trace

- `js 0.6.7` (discontinued) in flutter_app's graph: transitive of
  `flutter_rust_bridge 1.82.6` (`js: ^0.6.4`), which rides the vendored
  wasm_run 0.1.x line. Not removable without the wasm_run 0.2.x re-vendor
  (FRB 2.x) — **unavoidable for now**, documented above; the wasm_run Tier 2
  decision owns the removal.
- No direct dependency in any manifest is discontinued/retracted/advisory
  after this refresh (audit commands above).

## Tier 3 — tooling/native

- `flutter_app/Gemfile` has no committed `Gemfile.lock`. Generating one needs
  a bundler run against the release toolchain; the CI fastlane lanes run
  `bundle install` implicitly today. Decision: deferred — adding a lock
  without being able to verify fastlane/cocoapods resolution on this runner
  would freeze untested pins. Tracked as follow-up hygiene.
- GitHub Actions stay SHA-pinned; action version audit is a separate,
  unpinning-free track (gh-995 guard covers drift).
- CocoaPods note: Firebase Apple SDK stops publishing new CocoaPods pods
  after October 2026 — the Tier 2 Firebase bump should be planned together
  with the SwiftPM migration decision.

## Cutover notes (what macOS CI must re-verify)

1. iOS/macOS release builds with native-assets cupertino_http (the hook
   compiles ObjC; the Podfile no longer injects cupertino link flags).
2. The macOS size-floor manifests (`test/ci_2817_macos_size_floor_test.dart`,
   `test/ci_2815_ios_size_floor_test.dart`) pin committed baselines that
   include the `cupertino_http.framework` row — the first native-assets
   build changes that bundle shape and will need the documented
   `--reseed` flow from the run's artifact manifest.
3. js_widget_runtime 0.4.215 bundle sizes feed the same floors (gh-2815/2817
   precedent: reseed from the gate-printed manifest, never hand-massaged).
