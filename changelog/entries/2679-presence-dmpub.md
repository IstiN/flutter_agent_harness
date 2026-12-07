---
type: fix
scope: network
---

- fix(network): presence frames now carry each agent's `dmPub` (additive
  wire field) via `PresenceEngine.dmPubFor` ← `DeviceRegistry.dmPubOf`,
  wired in the CLI connector and the app. Before, presence agents carried
  only `{address, name, state}`, and the server's wholesale
  `ApplyPresence` write replaced the agent row with a keyless one on
  EVERY presence frame — wiping the dmPub delivered by roster PATCHes and
  failing every phone DM with `no roster dmPub` (2026-12-07, all devices,
  all clients). The server now also merge-preserves the key, so this is
  defense-in-depth: even replace-semantics peers cannot strip it anymore.

- fix(network): presence decoding now preserves `agentDmPubs` on received
  frames (matching the send side), and snapshot evaluates the key delegate
  once per agent instead of repeating it for present keys.

