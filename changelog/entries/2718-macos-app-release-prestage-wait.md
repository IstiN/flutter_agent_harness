---
type: ci
scope: infra
issue: 2718
---

- ci(release): every tag train now WAITS (bounded) for the macOS app set
  before it signs + publishes — the daily build-macos pre-stager stopped
  losing the publish race every day (gh-2718: releases shipped the Windows
  app daily but no macOS DMG, and latest-mac.yml — the macOS in-app
  auto-update feed — degraded with the download page). A new ci.yml
  `macos-app` leg probes the draft for the 13-asset set
  (`scripts/release_macos_app_assets.sh`), adopt-watches an in-flight
  build-macos run read-only (gh-1903) or dispatches one pinned to THIS tag
  (gh-2637 precedent), and release-provenance's pre-publish window covers
  the attach — the DMGs ride the signed SHA256SUMS like every other fa-*
  asset. A miss is a LOUD red (`macos-app-gate`), never the green
  RELEASE_GATE_PUBLISHED_SKIP that shipped nothing; DMGs deliberately stay
  out of release_required_assets.txt, so a dead fa-m5 still only delays
  the train, never holds the CLI/web/extension publish hostage.
