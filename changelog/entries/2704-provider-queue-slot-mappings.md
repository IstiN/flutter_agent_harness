---
type: fix
scope: factory
issue: 2704
---

- fix(factory): `.github/workflows/ai-teammate.yml` maps the `ZAI_CODE_KEY_1..5`
  fallback slots into the factory call. The reusable factory workflow passes
  these declared secrets verbatim into the run step, and an unmapped declared
  secret resolves empty — so the gh-1381 fallback keys never reached fa-repo
  legs: the gh-2703 dev leg (2026-12-08) ran with a weekly-exhausted
  `ZAI_CODE_KEY` demoted to the tail, no slot appended, and a rate-limited
  kimi head. Absent secrets map to empty strings ("no fallback"), so
  provisioning slots beyond `_1` stays optional.
