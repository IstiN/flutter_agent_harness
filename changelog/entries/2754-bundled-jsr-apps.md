---
type: feat
scope: app
---

- feat(app): a product rail `balance` entry shows the live host balance in
  the wide rail and in the narrow More sheet. `HostBalanceController` reads
  `{hostConnection.baseUrl}/balance` with the adopted host session (the JWT
  stays in Dart), and the row is the top-up action — it opens the host
  purchase page. Stock profiles render nothing and never fetch.
- fix(app): product rail Material icons (`sell`, `vpn_key`, …) now also
  reach the narrow bottom navigation, which renders `Icon(destination.icon)`
  and never consulted `iconWidget` (product apps showed a generic glyph).
- feat(app): product-bundled JSR apps (`bundledApps`) seed into the stock
  Apps store, and product rail `app` entries accept an optional `title`
  that is preserved in the emitted web runtime profile and used as the
  rail / narrow bottom-navigation label before the app manifest loads.
  `railDestinations(includeProductApps: true)` exposes product rail apps
  in the narrow bottom navigation, and `present: true` opens them in the
  standard Apps presentation.
