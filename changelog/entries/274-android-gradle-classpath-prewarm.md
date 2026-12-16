---
type: ci
scope: infra
issue: 274
---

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
