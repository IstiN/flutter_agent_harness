---
type: ci
scope: infra
issue: 2736
---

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
