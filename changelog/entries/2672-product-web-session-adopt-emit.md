---
type: fix
scope: app
issue: 2672
---

- fix(app): the product_web generator now EMITS `hostConnection.sessionAdopt`
  into `product_config.{json,js}` — gh-2659 taught the parser and the boot
  adoption, but `scripts/build_product_web.dart`'s `_publicHostConnection`
  serialized only `sessionBridge`, so the web runtime (which reads ONLY the
  emitted profile) saw `sessionAdopt: null` and the adoption never fired on
  web. The declared block now rides the emitted profile verbatim (storage +
  accessKey + refreshKey, the three public fields of
  `HostSessionAdoptConfig`); an absent block stays absent — stock profiles
  are byte-identical. Same emitter gap and fix shape as gh-2647 (driveSync,
  gh-2648). Pinned by the `gh-2672` group in
  `test/scripts/build_product_web_test.dart` (declared-block round trip,
  adopt-less absence, invalid-block rejection before Flutter).
