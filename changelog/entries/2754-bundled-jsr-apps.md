---
type: feat
scope: app
---

- feat(app): product-bundled JSR apps (`bundledApps`) seed into the stock
  Apps store, and product rail `app` entries accept an optional `title`
  that is preserved in the emitted web runtime profile and used as the
  rail / narrow bottom-navigation label before the app manifest loads.
  `railDestinations(includeProductApps: true)` exposes product rail apps
  in the narrow bottom navigation, and `present: true` opens them in the
  standard Apps presentation.
