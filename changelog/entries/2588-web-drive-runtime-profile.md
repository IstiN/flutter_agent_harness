---
type: fix
scope: app
---

- fix(app): branded web builds now forward the product `drive` block into
  the emitted runtime profile (`product_config.js` /
  `product_config.json`), exactly like the gh-2567 rail. The web app reads
  ONLY that profile, so no web product could ever enable the drive seam
  shipped by gh-2573/gh-2574: `driveConfig` stayed null and the slot stayed
  hidden regardless of `product.json`. The validated block rides as its
  public three-field shape (`{provider: "jsr", extensionId,
  cacheBudgetBytes}`) and the runtime re-parses it with the same
  `FaDriveConfig.fromJson`; the key is absent when undeclared, so stock and
  drive-less profiles stay byte-stable. A declared-but-invalid block now
  fails the branded build (and `--validate-only`) BEFORE Flutter runs —
  build-time strictness only: the runtime keeps parse-or-drop and desktop
  reads `product.json` directly, unchanged.
