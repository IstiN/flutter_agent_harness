---
type: fix
scope: infra
issue: 2740
---

- test(devices): pin the clock on the seven Devices-page widget tests the
  v1.0.871 ci-red run (gh-2740) caught: their fixtures are stamped
  2026-11-12 and the Devices page drops sessions inactive for more than
  the 30-day `deviceOfflineSessionRetention` — on the CI date 2026-12-12
  the fixtures crossed the retention boundary, the idle/offline rows
  were classified as expired and dropped from the tree, and the
  `sessionRow:*` finders failed in both `flutter test` shards (Quality
  gate + Advance vpinned marker red as downstream stamps). The retention
  itself is intended, tested product behavior; the tests now pass
  `now:` to `DevicesPage` (the same seam the dedicated TTL tests
  already pin), so the suites stay deterministic on any run date.
