---
type: fix
scope: app
---

- fix(app): branded web builds now forward the product `rail` and
  `brand.logoClick` into the emitted runtime profile (`product_config.js` /
  `product_config.json`). The web app reads ONLY that profile, so a host
  defining `rail` (gh-2567) lost its product navigation on the web: no rail
  rendered and — once `headerLinks` were dropped in favour of the rail — no
  header links either. Stock defaults stay absent (`rail` only when declared,
  `brand` only when the logo click is not the stock `chat`), so existing
  profiles are byte-stable.
