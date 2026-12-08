---
type: fix
scope: factory
issue: 2704
---

- fix(factory): `.github/workflows/ai-teammate.yml` maps the `ZAI_CODE_KEY_1`
  fallback slot into the factory call. The reusable factory workflow passes
  the declared `ZAI_CODE_KEY_1..5` secrets verbatim into the run step, and an
  unmapped declared secret resolves empty — so the gh-1381 fallback key never
  reached fa-repo legs: the gh-2703 dev leg (2026-12-08) ran with a
  weekly-exhausted `ZAI_CODE_KEY` demoted to the tail, no slot appended, and
  a rate-limited kimi head. Only the provisioned `_1` slot is mapped; add
  `_2.._5` mappings if/when those secrets appear (empty = "no fallback").
