# gh-2875 plan — dependency refresh (Tier 0 crash fix + Tier 1 batch + Tier 2 decisions)

Working copy; committed mirror: `.dmtools/plan-snapshot.md`.

## Tasks

- [ ] **T1 — Plan artifacts.** This file, scope_estimate.json, snapshot commit.
  - verify: `.dmtools/plan-snapshot.md` committed on `ai/gh-2875`.
- [ ] **T2 — Tier 0: cupertino_http 2.4.0 → ^3.3.0 (native-assets migration).**
  - T2.1 RED: `test/cupertino_http_version_guard_test.dart` asserts the flutter_app lock resolves cupertino_http ≥3.1.0 (crash fix dart-lang/http#1894). Predicted RED: lock pins 2.4.0 < 3.1.0.
  - T2.2 GREEN: bump `flutter_app/pubspec.yaml` to `^3.3.0`, `flutter pub get`, lock updated.
  - T2.3 iOS `Podfile`: remove the obsolete cupertino_http `_NativeCupertinoHttp_*` link-flag block — 3.x ships no podspec/plugin (`hook/build.dart` + native assets instead; the scanned `darwin/.../native_cupertino_bindings.m` path and `_NativeCupertinoHttp_*` symbols no longer exist → pod install would raise).
  - T2.4 `.github/workflows/build-mobile.yml`: drop the `_NativeCupertinoHttp_` IPA export gate (same obsolescence; native-assets link failures are loud build errors, not silent runtime dead-strip).
  - T2.5 Verify Dart side (`platform_http_client_io.dart` uses `CupertinoClient.defaultSessionConfiguration()` — API unchanged in 3.3.0); `flutter analyze`; targeted tests; `scripts/check_lockfiles.sh` (pod-sync after regen).
  - T2.6 Regenerate ios/macos Podfile.lock on Linux per the gh-1296 recipe (memory n_0987_a4f1); if blocked on this runner, document and leave CI lanes to regenerate.
  - verify: guard test GREEN; flutter_app analyze green; lock shows 3.3.0; no `_NativeCupertinoHttp_` refs left in build wiring.
- [ ] **T3 — Tier 1: root + sibling Dart packages.**
  - root `pubspec.yaml`: archive ^4.8.3, crypto ^3.0.8, flutter_agent_memory ^0.3.2 (caps <0.4.0 — Tier 2 deferral), http ^1.7.0, image ^4.15.1, sqlite3 ^3.9.5, unorm_dart ^0.3.4.
  - browser_ext/dart: crypto ^3.0.8, http ^1.7.0. dap_hub: crypto ^3.0.8. fa_llm: http ^1.7.0. fa_voice_app: lock refresh only (http already current).
  - verify: `dart pub get` + targeted `dart pub upgrade` per manifest; `dart analyze` each; targeted `dart test` per package.
- [ ] **T4 — Tier 1: packages/fa_ui.**
  - flutter_chat_core ^2.9.1, flutter_chat_ui ^2.12.0, flutter_svg ^2.6.0, http ^1.7.0, liquid_glass_widgets floor ^1.35.0 (lock), path_provider ^2.1.7, url_launcher ^6.3.3, video_player ^2.14.1, web lock →1.1.2.
  - verify: `flutter analyze` + `flutter test` in packages/fa_ui.
- [ ] **T5 — Tier 1: flutter_app.**
  - archive ^4.8.3, crypto ^3.0.8, flutter_dotenv ^6.0.2, flutter_map ^8.4.0, flutter_svg ^2.6.0 (unified with fa_ui — one shared resolution; supersedes the 2.5.1 interim), http ^1.7.0, image ^4.15.1, image_picker ^1.2.4, liquid_glass_widgets floor ^1.35.0 (lock; golden review if pixels shift), path_provider ^2.1.7, uuid ^4.7.0, web ^1.1.2, js_widget_runtime 0.4.213→0.4.215 (exact pin).
  - verify: `flutter pub get` (lock + .flutter-plugins-dependencies regenerated, committed), `flutter analyze`, targeted tests (jsr pin guards, platform_http, parity), golden impact assessed.
- [ ] **T6 — Tier 1: npm e2e locks.**
  - browser_ext/e2e + office_addin/e2e: `@playwright/test` 1.63.0→1.66.1; browser_ext/e2e `@types/node` ^22.20.1→^22.20.8; `typescript` stays 5.9 (major 7.1.2 deferred — E5, documented).
  - verify: `npm install` regenerates package-lock.json; `npm ci` reproducibility in both dirs.
- [ ] **T7 — Tier 2 decisions + Tier 3 policy doc (AC3/AC6).**
  - `docs/dependency-refresh.md`: audit commands, per-Tier-2 explicit deferral decisions (Firebase majors, dartssh2 4, diffutil_dart 5, wasm_run re-vendor, pointer_interceptor, web_socket_channel 3, pasteboard, cupertino_icons 2, flutter_agent_memory 0.4.0, dart_tui fork keep, cross_file/desktop_drop, inappwebview beta line), js 0.6.7 discontinued trace, Gemfile.lock decision.
  - docs/README.md index entry; `changelog/entries/2875-*.md` (AC7).
  - verify: docs listed in index; changelog entry file exists.
- [ ] **T8 — Full-suite verification on final revision.**
  - root `dart test`, flutter_app `flutter test`, fa_ui + siblings tests; background jobs, exit codes checked.
- [ ] **T9 — Commits per tier/package group + completion guard + outputs.**
  - verify: `git log origin/main..HEAD` non-empty; outputs/response.md (+ concerns.md if integration gaps remain).

## Decisions

- **Constraint policy**: raise each bumped direct dep's constraint floor to the target version (`^X.Y.Z`), so Tier 2 majors stay excluded (e.g. flutter_agent_memory ^0.3.2 caps <0.4.0) and the lock lands on the audited target via a targeted `pub upgrade <pkgs>` (never a blanket upgrade — vendor/git pins must not move).
- **flutter_svg unified at 2.6.0**: flutter_app and fa_ui share one resolution through the path dependency; the per-manifest table's 2.5.1 vs 2.6.0 split cannot exist in one lock. 2.6.0 is the ticket-eligible target (fa_ui listed it; app note says "eligible with a constraint bump — verify").
- **js_widget_runtime 0.4.215 lands in Tier 1** as the ticket's flutter_app list and its Tier 2 row both point at the same deliberate pin bump.
- **Podfile/workflow gates**: cupertino_http's dead-strip gate was designed for the 2.x pod trampoline layout; 3.x native-assets failures surface at build time (hook compile/link), so the gate is removed with rationale, not re-guessed against unverifiable binary shapes.
- **Podfile.lock**: regenerate on Linux (gh-1296 recipe) so the committed locks match the 3.x resolution; macOS CI legs remain the authoritative build check (concerns.md).

## Open questions

- Gemfile.lock: generate here if bundler available; else record deferral (Tier 3 default is "yes" — release automation uses the Gemfile).
- `js 0.6.7` discontinued: trace reverse dependency in flutter_app lock; document removal path if unavoidable (AC6).
