# Dependency refresh — exact fork refs (gh-2878)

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
| `IstiN/quickjs_runtime` | 0.4.10 (git/path pin) | publish/tag **0.4.10** | verify `js_widget_runtime 0.4.213` (`^0.4.9`) stays satisfied |
| `IstiN/flutter_inappwebview` | 6.2.0-beta.3 vendor | **6.2 stable** | wait for the macOS floor/SwiftPM fix, then drop vendor/stubs |
| `IstiN/yoxterm` | not consumed (`xterm` 4.0.0) | adopt **4.1.0** | package rename + TerminalView scrollbar migration (goldens) |
| `IstiN/flutter_js` | `74a11bf6` on master | keep synced with upstream **0.8.7+** | retest JSC multi-instance disposal |

Publishing (Scope C): `quickjs_runtime 0.4.10`, `dart_tui 2.0.1`,
`pty2 0.5.8` stay git/path pins until a maintainer publishes under the
IstiN namespace — never against upstream-owned pub.dev names.
