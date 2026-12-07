---
type: fix
scope: app
---

- fix(app): device enrollment no longer crashes on the web shell with
  `Unsupported operation: Platform._operatingSystem` — the enroll call and
  the fallback device-name computation now use `'web'` and skip
  `Platform.environment` under `kIsWeb`. Previously My devices on the
  browser build showed the raw unsupported-operation error instead of
  enrolling (2026-12-07).
