---
type: feat
scope: app
issue: 2567
---

- feat(app): product-branded left rail (gh-2567) — a product profile can now
  define `rail`: the brand logo tile (`{"type": "brand"}`) moved OUT of the
  chat header into the narrow left rail, custom icon+label link entries
  (`{"type": "link", "label", "url", "icon"}`) opening external HTTP(S)
  URLs, and the stock session-filter group (`{"type": "sessionFilters"}`)
  expanded at its config position. `brand.logoClick` overrides the logo tap
  (rail tile AND header brand, no `rail` required):
  `"chat"` (default, reveal-active-chat), `{"url": ...}` (external browser)
  or `"none"` (inert). The rail is a wide-only surface: a profile defining
  `rail` drops the WIDE header's brand tile and header links (title +
  actions only), while narrow/phone windows keep today's header brand +
  `headerLinks` (ticket E3 — the bottom dock has no product slots);
  `headerLinks` is deprecated with a warning in that case — one source of
  truth per form factor. Malformed entries drop with build warnings
  (`faProductRailIconNames` is the validated declarative icon set). Absent
  `rail` (stock Fa and every existing profile) keeps byte-identical behavior
  on every surface.
