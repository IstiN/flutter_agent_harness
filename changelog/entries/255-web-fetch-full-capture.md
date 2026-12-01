---
type: feat
scope: web
issue: 255
---

- feat(web): `web_fetch` accepts an opt-in `full` argument — `true` stores
  the COMPLETE page HTML into the session sandbox (`generated/web_fetch/`)
  and returns only the file reference (path, byte size, media type, never
  the body); `"zip"` stores `page.html` + an `index.json` manifest (url,
  final_url, fetched_at, sizes) plus bounded host-provided assets.
  Oversized assets drop with a manifest note, never the HTML. The byte cap
  (default 8 MiB, mirrored harness-side of the relay contract) counts raw
  bytes and fails honestly naming cap + actual size — no partial or empty
  artifact is ever stored; exhausted sandbox storage errors with cleanup
  guidance. The default cleaned-extraction path is unchanged.
