---
type: chore
scope: deps
issue: 2875
---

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
