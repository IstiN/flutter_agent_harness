---
type: fix
scope: providers
issue: 2653
---

- fix(providers): dotted Outlook tool ids no longer reject OpenAI-compatible
  requests (gh-2653). The OpenAI Completions adapter serialized canonical
  registry ids verbatim across the wire — definitions, assistant-history
  `tool_calls`, optional tool-result names, and streamed inbound names — so
  strict endpoints answered `Function at index 18 has an invalid name:
  "outlook.read_current_item". Only a-z, A-Z, 0-9, underscores, and dashes
  are allowed.` before the model could read mail. One deterministic
  bidirectional name plan per request now covers all four crossings:
  grammar-safe names pass unchanged, dotted ids serialize to `fah1_` UTF-8
  aliases (`outlook.read_current_item` → `fah1_outlook_dread_ucurrent_uitem`),
  inbound names decode exactly once at ingestion through a reverse map
  allowlisted to ACTIVE tools (unknown/history-only names never execute),
  and a canonical↔wire collision fails locally before HTTP naming both
  canonical tools. Canonical registry keys, approvals, Settings/load modes,
  semantic messages and persisted JSONL stay dotted — pre-fix histories
  replay as aliases with no migration.
- fix(office): the outlook.* family registers only after a REAL
  `Office.onReady` (gh-2653). The builder wired the mail surface whenever
  the bridge existed, advertising callable tools before the host could
  serve them (a direct call answered `host not ready — Office.onReady has
  not fired yet`), and the js adapter memoized the failed handshake
  forever. A readiness coordinator shared by the parent and every clone
  keeps pending/unavailable sessions clean (no registry entry, no
  provider-schema entry), installs the three canonical tools exactly once
  on ready, publishes content-free status (Settings reason + agent prompt
  note), and bounds recovery to single-flight explicit Retry attempts at
  the 60-second ceiling with zero automatic retries. The early
  fire-and-forget boot handshake (issue #202) is unchanged, and a
  user-disabled outlook toggle still wins after a late install.
