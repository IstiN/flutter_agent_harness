---
type: docs
scope: network
---

- docs(network): document that the device-WS lifetime is capped by Cloud
  Run's request timeout (platform behavior, not idleness — activity does
  not extend the link, close arrives as 1006 without a close frame), why
  periodic 1006 reconnects are expected, and that only 4001/429 are
  actionable close signals. Measured 2026-12-06/07: exactly ~300 s link
  lifetime with the default `timeoutSeconds: 300`; the service now runs
  with `--timeout=3600`.
