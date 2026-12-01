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
  expanded at its config position. `brand.logoClick` overrides the logo tap:
  `"chat"` (default, reveal-active-chat), `{"url": ...}` (external browser)
  or `"none"` (inert). A profile defining `rail` drops the header's brand
  tile and header links (title + actions only); `headerLinks` is deprecated
  with a warning in that case — one source of truth. Malformed entries drop
  with build warnings (`faProductRailIconNames` is the validated declarative
  icon set). Absent `rail` (stock Fa and every existing profile) keeps
  byte-identical behavior on every surface.
