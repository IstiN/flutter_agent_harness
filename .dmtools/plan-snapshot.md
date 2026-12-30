# gh-2865 plan — Russian localization for Voice Chat UI (ru + en parity)

Localize every Voice Chat UI surface: app layer via ARB (`context.l10n`),
`fa_ui` layer via `FaUiStrings`/`FaChatStrings` (En/Ru + scope override).
Data/sentinels stay verbatim. Glossary pinned in the ticket.

## Tasks

- [ ] **T1 — App ARB: add `voiceChat*` keys (en + ru), regenerate l10n.**
  what: append the pinned-glossary keys (agents heading, empty title/body,
  9 status keys incl. `voiceChatStatusRunningTool(tool)`, You, You→{agent},
  transcript empty, shared-transcript title/subtitle, recent-sessions
  heading, Tool/Running tool/Tool failed, Voice models menu label) to
  `flutter_app/lib/l10n/app_en.arb` AND `app_ru.arb`; run `flutter gen-l10n`.
  verify: `flutter test test/l10n_guard_test.dart` green (key parity +
  placeholder parity + keys-exist checks).
- [ ] **T2 — fa_ui strings: voice getters on `FaUiStrings` + `FaChatStrings`.**
  what: add abstract getters/methods to `FaUiStrings` (live-overlay labels,
  settings popover, section description/default, media voice transport,
  call-detail subtitle) and `FaChatStrings` (composer voice tooltips);
  implement in `FaUiStringsEn`/`FaUiStringsRu`/`FaChatStringsEn`/
  `FaChatStringsRu`; fix untranslated `mediaModelsVoiceHint` ru value.
  verify: `flutter analyze` in packages/fa_ui clean; extended
  `test/fa_ui_strings_test.dart` (ru/en values + scope override) green.
- [ ] **T3 — FaVoiceLiveOverlay localized.**
  what: replace hardcoded labels/semantics/tooltips/setup-card/footer copy
  with `FaUiStrings.of(context)`; state label via a strings method (keep
  `faVoiceLiveStateLabel` top-level fn).
  verify: `fa_voice_live_overlay_test.dart` additions (ru pump asserts
  Russian labels/semantics, en unchanged) green.
- [ ] **T4 — popover + settings section + media transport + detail page +
  composer.**
  what: `FaVoiceSettingsPopover` (Speed/Language/Voice models/Reset/
  Auto-detect/Preview tooltip), `VoiceChatSection` (description/Default/
  Speed/Language/Auto-detect), `media_slot_picker_page.dart` (Same as voice
  router model/Voice transport/chips/help), `voice_call_detail_page.dart`
  (Voice call · duration), `chat_composer.dart` tooltips via `FaChatStrings`.
  verify: new ru widget tests for each surface + existing en tests green.
- [ ] **T5 — voice_chat_panel.dart localized (core).**
  what: thread `BuildContext`/`AppLocalizations` into `_agentStatus`,
  `_VoiceSharedTranscript` helpers, `_VoiceToolActivityList`/`_activityLabel`;
  localize headings, empty state, You/You→agent, transcript empty copy,
  shared transcript header, recent strip, tool labels.
  verify: new `test/voice_chat_panel_ru_test.dart` (every AC1 label under
  Locale('ru')) + existing `voice_chat_panel_test.dart` green.
- [ ] **T6 — wide_layout_shell `panelSecondaryMenuLabel`.**
  what: `processL10n().voiceChatVoiceModelsMenu` instead of 'Voice models'.
  verify: flutter analyze clean; existing shell/launcher tests green.
- [ ] **T7 — sentinel + leak-audit regression tests.**
  what: test that the persisted `'Voice call'` sentinel (subagents/inbox
  data defaults) is untouched; a leak-audit test scanning the voice UI files
  for hardcoded user-visible English literals (documented exceptions).
  verify: both tests green.
- [ ] **T8 — goldens.**
  what: regenerate drifted en voice goldens (panel/chrome/wave/popover) —
  this env (SDK 3.50.4) already fails them at ~1.5–1.7% on BASELINE;
  add ru goldens (panel wide + phone empty state, popover). Eyes on pixels.
  verify: `TZ=UTC flutter test test/goldens/voice_chat_panel_golden_test.dart
  test/goldens/voice_live_overlay_golden_test.dart` green;
  `python3 scripts/check_goldens.py` green (no orphans).
- [ ] **T9 — full gates.**
  what: no code edits after this point.
  verify: `flutter analyze` (app + fa_ui) clean; `dart format` clean;
  targeted app voice/l10n tests green; full `packages/fa_ui` suite green.

## Decisions

- Address form **«Вы»** (ticket proposal); product name **«Голосовой чат»**;
  **LIVE** badge stays (semantics text localized as «Голосовая сессия»);
  voice preset **traits stay English** (second tier, owner decision pending —
  documented, allowed by the tiering table); media-slot voice transport
  localized in this issue; legacy `FaVoiceLiveOverlay` fully localized.
- ru glossary exactly as pinned in the ticket.
- English ARB values identical to today's literals → existing en widget
  tests asserting literals stay green; goldens re-captured only due to env
  SDK drift + this change.
- `faVoiceLiveStateLabel` top-level English fn stays (public API; callers
  migrate to `FaUiStrings` inside build).

## Open questions

- Traits localization — deferred (ticket tiering: second tier, owner decision).
- No other unresolved items; ticket proposals adopted as pinned decisions.
