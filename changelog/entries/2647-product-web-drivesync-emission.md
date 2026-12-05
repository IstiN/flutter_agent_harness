---
type: fix
scope: scripts
issue: 2647
---

- fix(scripts): `build_product_web.dart` now EMITS the product profile's
  `driveSync` block into the generated `product_config.{json,js}` (gh-2647).
  The generator parsed the gh-2618 block (`FaProductConfig.fromJson` →
  `FaDriveSyncConfig.fromJson`, HTTPS-gated) but never wrote it back, so a
  branded web build silently shipped `driveSync: null` and the Files =
  Drive lazy sync never wired — with zero build-time signal. The validated
  config is serialized back to its public four-field shape (`endpoint`,
  `mode`, `cacheBudgetBytes`, `maxFileBytes`) — the same one-parser,
  two-readers contract as the `drive` block above it; absent when
  undeclared, so stock profiles stay byte-stable. Validation parity: a
  DECLARED-but-invalid block (non-map, non-HTTPS endpoint, unknown mode,
  non-positive budget) now FAILS the branded build (and `--validate-only`)
  before Flutter runs — `_validateDriveSyncBlock` mirrors
  `_validateDriveBlock` — instead of the runtime's warn-and-drop. Pinned by
  the `gh-2647` group in `test/scripts/build_product_web_test.dart`
  (round-trip + desktop-parity corpus, byte-stability, invalid-variant
  matrix, failure-message shape, validate-only, runtime tamper still
  drops with a warning).
