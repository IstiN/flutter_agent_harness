---
type: fix
scope: providers
issue: 2156
---

- fix(providers): keep AIIN connected across web restarts. The connect flow
  now resolves the scoped saved-keys store, registry boot hydration restores
  entry-scoped credentials through the same key-slot candidates as the CLI
  (including the no-Keychain web backend), and saved AIIN entries retain the
  `aiin` provider kind instead of degrading to `openai-completions`.
