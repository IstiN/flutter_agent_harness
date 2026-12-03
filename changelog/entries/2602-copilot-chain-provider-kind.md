---
type: fix
scope: cli
issue: 2602
---

- fix(cli): gh-2602 role chains carry the credential's real provider kind — a chain entry pairing a Copilot credential (`*.githubcopilot.com` baseUrl or a `FA_KEY_COPILOT_*` key slot) with a non-copilot `provider:` serves as copilot (self-heal) and boots with one aggregated warning naming the affected roles and the `/model` re-pin fix; the chain writers (settings-hub agent models, `/model` re-pin, `models:` definitions, boot restore re-pin, provider switch) write the Copilot kind for such credentials and keep every non-Copilot write byte-identical; the boot restore heals the folder model state the same way (the incident's `model-state.json` with a generic kind on a Copilot host restores through the token exchange and the healed kind is persisted back — a trimmed resume whose model pin sat outside the resident window says so instead of falling through silently); the Copilot host detection carries a dot boundary (`githubcopilot.com` or `*.githubcopilot.com` — a host merely ending in the suffix is not a Copilot credential); the 401 enrichment names «entry kind must be copilot (token exchange required)» instead of blaming the valid `ghu_` key, while a correct copilot chain with a dead GitHub token keeps the re-issue hint. The stored config is never rewritten silently.
