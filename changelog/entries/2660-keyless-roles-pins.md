---
type: fix
scope: providers
issue: 2660
---

- fix(providers): gh-2660 keyless custom providers survive roles-mode switches and the
  provider queue — a custom Local LLM saved with a deliberately empty token now pins
  `keyless` (empty credential, no secret-name probing) through `/provider`, `/model`,
  `models:` defs, Settings → Agent models, session restore and the queue, instead of a
  scoped key name no credential resolves (the old pin failed the switch, kept the
  previous provider serving — a fake token was the only workaround). The intent is
  explicit three-state (keyless / named / inheritMain): `CustomProviderEntry.keyless`,
  `TaskRoleConfig.keyless`, `MediaSlotOverride.keyless` and `ProviderQueueEntry.keyless`
  markers (optional, legacy configs keep the legacy interpretation; `keyless` +
  `keyName`/`apiKeyEnv` are hard errors), the wizard/pickers write the marker on
  empty-token saves, a failed pin rolls the previous chain back (visible error, no false
  success, no silent cross-provider request), an all-keyless queue serves instead of
  skipping, the legacy smol fallback never reuses the main connection's key for a
  keyless role, and keyless media slots serve without an Authorization header. Hosted
  presets, CodeMie cookie/SSO, host-session inherit and non-roles/headless boot keep
  their exact behavior.
