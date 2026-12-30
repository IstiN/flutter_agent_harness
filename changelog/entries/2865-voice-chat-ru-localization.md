---
type: feat
scope: task
issue: 2865
---

- feat(task): every Voice Chat surface speaks Russian — the native Voice
  Chat panel, wide-shell Voice models menu, launcher app info, the fa_ui
  live overlay, voice settings popover, Voice Chat settings section,
  media-slot voice transport, voice-call detail page and chat composer
  resolve all user-facing copy through `context.l10n` (+22 `voiceChat*`
  en/ru ARB keys) and `FaUiStrings`/`FaChatStrings` (+~50 en/ru members);
  tool names, model IDs, transcript text and the persisted `'Voice call'`
  sentinel stay verbatim data.
- feat(l10n): a future-proof Russian translation gate ships in the default
  suite — the app ARB gate iterates every template key generically
  (missing/empty ru, placeholder drift, ru==en outside a commented 16-key
  identical allowlist, orphan ru keys, `flutter gen-l10n` drift), the
  fa_ui gate discovers voice string members from the abstract sources and
  asserts a real non-English Russian override per member, and a
  no-hardcoded-English leak audit covers the localized Voice Chat files;
  a new ru panel/empty-state/settings-popover golden set documents the
  Russian surfaces.
