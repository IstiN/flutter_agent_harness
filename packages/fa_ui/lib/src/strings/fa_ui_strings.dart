// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/widgets.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;

/// The UI strings of every fa_ui widget.
///
/// The package ships English ([FaUiStringsEn]) and Russian ([FaUiStringsRu])
/// defaults, resolved from the ambient locale by [FaUiStrings.of]; a host
/// app overrides them (full rebrand, more locales) by wrapping its tree in a
/// [FaUiStringsScope] with its own [FaUiStrings] implementation.
abstract class FaUiStrings {
  /// Creates strings.
  const FaUiStrings();

  /// Resolves the strings for [context]: the nearest [FaUiStringsScope]
  /// when one is installed, otherwise the built-in defaults for the ambient
  /// locale (English outside a `Localizations` subtree).
  static FaUiStrings of(BuildContext context) {
    final scoped = context
        .dependOnInheritedWidgetOfExactType<FaUiStringsScope>()
        ?.strings;
    if (scoped != null) return scoped;
    final locale = Localizations.maybeLocaleOf(context);
    return forLocale(locale ?? const Locale('en'));
  }

  /// The built-in defaults for [locale] (Russian or English).
  static FaUiStrings forLocale(Locale locale) => locale.languageCode == 'ru'
      ? const FaUiStringsRu()
      : const FaUiStringsEn();

  /// Title of the "Voice chat" settings section.
  String get voiceChatSectionTitle;

  /// Description under the "Voice chat" settings section title.
  String get voiceChatSectionDescription;

  /// Slider label for the speaking speed (popover + settings section).
  String get voiceSettingsSpeed;

  /// Label for the voice language selector (popover + settings section).
  String get voiceSettingsLanguage;

  /// The language selector's "auto" entry (locale hint resolved server-side).
  String get voiceSettingsAutoDetect;

  /// Link/button opening the voice ASR/TTS model settings.
  String get voiceSettingsModels;

  /// Button clearing this session's voice overrides.
  String get voiceSettingsReset;

  /// Tooltip on a voice preset's sample-play button.
  String get voiceSettingsPreviewTooltip;

  /// Fallback card label when no voice preset is known.
  String get voiceSettingsDefaultVoice;

  /// Endonym or localized label for a voice language [code]; unknown codes
  /// pass through unchanged.
  String voiceLanguageName(String code);

  /// The live overlay's per-turn state label.
  String voiceLiveStateLabel(VoiceTurnState state);

  /// Semantics label wrapping the whole live overlay.
  String get voiceLiveSemanticsTitle;

  /// Semantics label of the overlay's push-to-talk button.
  String get voiceLiveVoiceInputSemantics;

  /// Overlay headline when ASR/TTS models are missing.
  String get voiceLiveChooseModels;

  /// Tooltip on the overlay's settings (tune) button.
  String get voiceLiveSettingsTooltip;

  /// Tooltip on the overlay's mute button.
  String get voiceLiveMuteTooltip;

  /// Tooltip on the overlay's unmute button.
  String get voiceLiveUnmuteTooltip;

  /// Tooltip on the overlay's end-call button.
  String get voiceLiveEndTooltip;

  /// The live badge text.
  String get voiceLiveBadge;

  /// Setup-card title when ASR/TTS models are missing.
  String get voiceLiveSetupTitle;

  /// Setup-card body copy.
  String get voiceLiveSetupBody;

  /// Setup-card label for the ASR row.
  String get voiceLiveAsrLabel;

  /// Setup-card button opening the ASR picker.
  String get voiceLiveAsrAction;

  /// Setup-card label for the TTS row.
  String get voiceLiveTtsLabel;

  /// Setup-card button opening the TTS picker.
  String get voiceLiveTtsAction;

  /// Overlay footer while models are missing.
  String get voiceLiveFooterSetup;

  /// Overlay footer while the call is live.
  String get voiceLiveFooterListening;

  /// Heading of the voice-transport block in the media-slot editor.
  String get voiceTransportTitle;

  /// The transport chip picking automatic streaming.
  String get voiceTransportAuto;

  /// The transport chip forcing streaming.
  String get voiceTransportStreaming;

  /// The transport chip forcing HTTP (non-streaming).
  String get voiceTransportNonStreaming;

  /// Help copy under the transport chips.
  String get voiceTransportHelp;

  /// Picker tile reusing the voice router role's model for a media slot.
  String get voiceTransportSameAsRouter;

  /// AppBar subtitle of a recorded voice call's detail page.
  String voiceCallDetailSubtitle(String duration);

  /// Settings section title above the provider list.
  String get settingsProvidersSectionTitle;

  /// Settings section title above the on-device/local provider list.
  String get settingsLocalProvidersSectionTitle;

  /// The "Add provider" row/button label.
  String get settingsAddProvider;

  /// Tooltip on an SSO/OAuth add-provider tile whose sign-in flow is not
  /// wired in this host app (shown disabled instead of hidden, issue
  /// #1321 option C).
  String get ssoFlowUnavailableTooltip;

  /// App bar title of the provider editor in edit mode.
  String get settingsEditProviderTitle;

  /// Settings section title of the default-chat-model row.
  String get settingsDefaultChatModelTitle;

  /// App bar title of the provider picker step.
  String get settingsPickProviderTitle;

  /// App bar title of the model picker step.
  String get settingsPickModelTitle;

  /// The Apply button (default-chat-model flow).
  String get settingsApplyButton;

  /// The Save button.
  String get settingsSaveButton;

  /// The Cancel button.
  String get settingsCancelButton;

  /// The Delete button.
  String get settingsDeleteButton;

  /// The re-authentication button (SSO providers, e.g. CodeMie) in the
  /// provider editor: re-runs the sign-in flow to refresh the stored key.
  String get settingsReauthenticateButton;

  /// Validation error: the name field is empty.
  String get settingsNameRequired;

  /// Validation error: the base URL field is empty.
  String get settingsBaseUrlRequired;

  /// Validation error: the model id field is empty.
  String get settingsModelIdRequired;

  /// Validation error: the API key field is empty.
  String get settingsApiKeyRequired;

  /// Validation error: the name is already used by an entry serving
  /// [baseUrl] — a different endpoint (issue #977).
  String settingsProviderNameClash(String baseUrl);

  /// Label of the provider name field.
  String get settingsProviderNameLabel;

  /// Hint of the provider name field.
  String get settingsProviderNameHint;

  /// Label of the base URL field.
  String get settingsBaseUrlLabel;

  /// Helper under the base URL field.
  String get settingsBaseUrlHelper;

  /// Label of the model id field.
  String get settingsModelIdLabel;

  /// Label of the optional model id field (provider editor).
  String get settingsModelIdOptionalLabel;

  /// Subtitle of the provider editor's model row when no model is chosen
  /// yet (the row opens the model selector).
  String get settingsDefaultModelHint;

  /// Label of the optional API key field.
  String get settingsApiKeyOptionalLabel;

  /// Helper noting an empty key field keeps the saved key.
  String get settingsEditorKeepKeyNote;

  /// Helper noting the key is optional for local servers.
  String get settingsApiKeyLocalHelper;

  /// Key-storage note for hosted providers (in-memory wording).
  String get settingsKeyNoteHosted;

  /// Key-storage note for hosted providers (secure-storage wording).
  String get settingsKeyNoteHostedSecure;

  /// Key-storage note of the provider editor (in-memory wording).
  String get settingsEditorKeyNote;

  /// Key-storage note of the provider editor (secure-storage wording).
  String get settingsEditorKeyNoteSecure;

  /// The keyless-request guard (issue #329): an entry that persisted a
  /// key resolves none on this device — the request fails with this
  /// named message instead of a raw provider 401.
  String missingKeyOnDevice(String name);

  /// CORS note of the Ollama Cloud preset.
  String get settingsCorsNoteOllama;

  /// CORS note of a custom endpoint.
  String get settingsCorsNoteCustom;

  /// Label of the AIIN (aiin.by) preset.
  String get settingsPresetAiin;

  /// Label of the OpenRouter preset.
  String get settingsPresetOpenrouter;

  /// Label of the "Authorize with OpenRouter" OAuth button.
  String get settingsOpenRouterOAuthButton;

  /// Title of the OpenRouter OAuth code-paste bottom sheet.
  String get settingsOpenRouterOAuthSheetTitle;

  /// Body text of the OpenRouter OAuth code-paste bottom sheet.
  String get settingsOpenRouterOAuthSheetBody;

  /// Label of the authorization-code field.
  String get settingsOpenRouterOAuthCodeLabel;

  /// Label of the confirm button on the OAuth code-paste sheet.
  String get settingsOpenRouterOAuthConfirmButton;

  /// Error message when OAuth code exchange fails; [message] is the backend
  /// or network error text.
  String settingsOpenRouterOAuthError(String message);

  /// Label of the Ollama Cloud preset.
  String get settingsPresetOllama;

  /// Label of the Google Gemini preset.
  String get settingsPresetGemini;
  String get settingsPresetDial;
  String get settingsPresetMinimax;

  /// Label of the ad-hoc custom preset.
  String get settingsPresetCustom;

  /// Label of the on-device WebLLM preset.
  String get settingsPresetWebllm;

  /// Label of the on-device transformers.js preset.
  String get settingsPresetTransformersJs;

  /// Helper shown while the `/models` fetch is in flight.
  String get settingsModelsFetching;

  /// Visible hint that the model-id field also filters the fetched list.
  String get modelPickerSearchHelper;

  /// The model picker's manual-entry escape row (the typed id stays valid
  /// even when the endpoint's list lacks it).
  String modelPickerUseManual(String query);

  /// The model picker's note when the endpoint listed no models.
  String get modelPickerNoEndpointModels;

  /// The model picker's note when the list answers from the bundled
  /// offline catalog because the live fetch failed (the Codex catalog).
  String get modelPickerBundledCatalogNote;

  /// Price subtitle for a free model.
  String get modelPickerPriceFree;

  /// Price subtitle for a paid model whose unit price is not estimated.
  String get modelPickerPriceUsageBased;

  /// Prefixes a unit-price subtitle for the cheapest variant/tier.
  String modelPickerPriceFrom(String label);

  /// The "Same as main connection" media slot row.
  String get mediaModelsMainConnection;

  /// The "Unsupported" media slot row (issue #2085) and the slot-row
  /// summary of a slot marked unsupported.
  String get mediaModelsUnsupported;

  /// Hint under the "Unsupported" row (what marking a slot unsupported
  /// does).
  String get mediaModelsUnsupportedHint;

  /// Note above the capability hint chips.
  String get mediaModelsCapabilitiesNote;

  /// Label of the TTS voice field (audioTts slot editor).
  String get mediaModelsVoiceLabel;

  /// Hint of the TTS voice field (audioTts slot editor).
  String get mediaModelsVoiceHint;

  /// Label of the image-generation media slot.
  String get mediaModelsSlotImageGeneration;

  /// Label of the text-to-speech media slot.
  String get mediaModelsSlotAudioTts;

  /// Label of the music-generation media slot.
  String get mediaModelsSlotMusicGeneration;

  /// Label of the video-generation media slot.
  String get mediaModelsSlotVideoGeneration;

  /// Label of the vision media slot.
  String get mediaModelsSlotVision;

  /// Label of the transcription media slot.
  String get mediaModelsSlotTranscription;

  /// Settings section title above the media slot list.
  String get mediaModelsSectionTitle;

  /// Note under the media models section title.
  String get mediaModelsSectionNote;

  /// The row summary of a slot without an override.
  String get mediaModelsFallbackSummary;

  /// The media-slot row summary when no override exists — the slot is
  /// UNCONFIGURED (gh-1844; the main connection is never implicit).
  String get mediaModelsUnconfiguredSummary;

  /// Title of the provider-delete confirmation dialog (`Delete {name}?`).
  String settingsDeleteProviderTitle(String name);

  /// Body of the provider-delete confirmation dialog.
  String get settingsDeleteProviderBody;

  /// The active-connection summary (`{model} · {provider}`).
  String settingsProviderModelSummary(String model, String provider);

  /// The endpoint summary of a provider/media-slot row
  /// (`{modelId} · {host}`).
  String mediaModelsOverrideSummary(String host, String modelId);

  /// The host-session row's caption (issue #2391): the connection is
  /// provided by the host product — read-only, no key of its own.
  String providersHostProvidedBy(String name);

  /// App bar title of the media slot editor (`Edit {slot}`).
  String mediaModelsEditTitle(String slot);

  /// Title of the GitHub Copilot connect sheet.
  String get copilotSheetTitle;

  /// The device-flow sign-in button.
  String get copilotSignInButton;

  /// Toggle to skip the device flow and paste an existing GitHub token.
  String get copilotPasteTokenToggle;

  /// Label of the pasted-token field.
  String get copilotPasteTokenLabel;

  /// Continue button of the paste-token path.
  String get copilotPasteTokenContinue;

  /// Hint above the device code (`Enter this code at {uri}`).
  String copilotUserCodeHint(String uri);

  /// The open-verification-page button.
  String get copilotOpenVerification;

  /// Shown when the verification page could not be opened automatically.
  String get copilotOpenManually;

  /// Waiting-for-authorization caption under the spinner.
  String get copilotWaiting;

  /// Cancel button of the waiting step.
  String get copilotCancel;

  /// Header above the plan radio list.
  String get copilotPlanLabel;

  /// The individual-plan radio tile.
  String get copilotPlanIndividual;

  /// The business-plan radio tile.
  String get copilotPlanBusiness;

  /// The enterprise-plan radio tile.
  String get copilotPlanEnterprise;

  /// The custom-endpoint radio tile.
  String get copilotPlanCustom;

  /// Label of the custom-endpoint base URL field.
  String get copilotCustomBaseUrlLabel;

  /// Label of the registry entry-name field.
  String get copilotEntryNameLabel;

  /// The finish button.
  String get copilotConnectButton;

  /// Model step: label above the fetched model list / manual id field.
  String get copilotModelLabel;

  /// Model step: note shown when the live fetch returned nothing and a
  /// manual model id is required.
  String get copilotModelsFetchFailed;

  /// Error shown when the Copilot endpoint rejects the exchange (plan
  /// disabled by the org, no subscription) — points at the paste-token path.
  String get copilotEndpointDisabled;
}

/// The English [FaUiStrings] defaults.
class FaUiStringsEn extends FaUiStrings {
  /// Creates the English strings.
  const FaUiStringsEn();

  @override
  String get voiceChatSectionTitle => 'Voice chat';
  @override
  String get voiceChatSectionDescription =>
      'The live voice-chat subagent uses these models. The routing model '
      'only speaks and forwards heavy tasks to the main agent; '
      'transcription = Same as main sends audio directly.';

  @override
  String get voiceSettingsSpeed => 'Speed';

  @override
  String get voiceSettingsLanguage => 'Language';

  @override
  String get voiceSettingsAutoDetect => 'Auto-detect';

  @override
  String get voiceSettingsModels => 'Voice models';

  @override
  String get voiceSettingsReset => 'Reset';

  @override
  String get voiceSettingsPreviewTooltip => 'Preview voice';

  @override
  String get voiceSettingsDefaultVoice => 'Default';

  @override
  String voiceLanguageName(String code) => switch (code) {
    'auto' => 'Auto-detect',
    'en' => 'English',
    'ru' => 'Русский',
    'es' => 'Español',
    'fr' => 'Français',
    'de' => 'Deutsch',
    'pt' => 'Português',
    'it' => 'Italiano',
    'zh' => '中文',
    'ja' => '日本語',
    _ => code,
  };

  @override
  String voiceLiveStateLabel(VoiceTurnState state) => switch (state) {
    VoiceTurnState.idle => 'Idle',
    VoiceTurnState.listening => 'Listening…',
    VoiceTurnState.thinking => 'Thinking…',
    VoiceTurnState.speaking => 'Speaking',
  };

  @override
  String get voiceLiveSemanticsTitle => 'Voice live session';

  @override
  String get voiceLiveVoiceInputSemantics => 'Voice input';

  @override
  String get voiceLiveChooseModels => 'Choose voice models';

  @override
  String get voiceLiveSettingsTooltip => 'Voice chat settings';

  @override
  String get voiceLiveMuteTooltip => 'Mute';

  @override
  String get voiceLiveUnmuteTooltip => 'Unmute';

  @override
  String get voiceLiveEndTooltip => 'End voice chat';

  @override
  String get voiceLiveBadge => 'LIVE';

  @override
  String get voiceLiveSetupTitle => 'Voice needs models';

  @override
  String get voiceLiveSetupBody =>
      'Pick a speech-to-text model for your voice and a text-to-speech '
      'model for spoken replies. Voice is steered into the active chat '
      'session.';

  @override
  String get voiceLiveAsrLabel => 'Speech-to-text (ASR)';

  @override
  String get voiceLiveAsrAction => 'Choose ASR model';

  @override
  String get voiceLiveTtsLabel => 'Text-to-speech (TTS)';

  @override
  String get voiceLiveTtsAction => 'Choose TTS model';

  @override
  String get voiceLiveFooterSetup =>
      'Choose ASR and TTS models to go live — voice is steered into the '
      'active chat session';

  @override
  String get voiceLiveFooterListening =>
      'Voice chat subagent is listening — heavy tasks go to the main agent';

  @override
  String get voiceTransportTitle => 'Voice transport';

  @override
  String get voiceTransportAuto => 'Auto';

  @override
  String get voiceTransportStreaming => 'Streaming';

  @override
  String get voiceTransportNonStreaming => 'Non-streaming';

  @override
  String get voiceTransportHelp =>
      'Auto picks the AIIN WebSocket for AIIN speech/transcribe models; '
      'Streaming forces it; Non-streaming uses HTTP.';

  @override
  String get voiceTransportSameAsRouter => 'Same as voice router model';

  @override
  String voiceCallDetailSubtitle(String duration) =>
      'Voice call · $duration';

  String get settingsProvidersSectionTitle => 'Providers';
  @override
  String get settingsLocalProvidersSectionTitle => 'Local models';
  @override
  String get settingsAddProvider => 'Add provider';

  @override
  String get ssoFlowUnavailableTooltip =>
      'Sign-in flow not available in this app';

  @override
  String get settingsEditProviderTitle => 'Edit provider';
  @override
  String get settingsDefaultChatModelTitle => 'Default chat model';
  @override
  String get settingsPickProviderTitle => 'Choose provider';
  @override
  String get settingsPickModelTitle => 'Choose model';
  @override
  String get settingsApplyButton => 'Apply';
  @override
  String get settingsSaveButton => 'Save';
  @override
  String get settingsCancelButton => 'Cancel';
  @override
  String get settingsDeleteButton => 'Delete';
  @override
  String get settingsReauthenticateButton => 'Re-authenticate';
  @override
  String get settingsNameRequired => 'Name is required';
  @override
  String get settingsBaseUrlRequired => 'Base URL is required';
  @override
  String get settingsModelIdRequired => 'Model id is required';
  @override
  String get settingsApiKeyRequired => 'API key is required';
  @override
  String get settingsProviderNameLabel => 'Name';
  @override
  String get settingsProviderNameHint => 'My provider';
  @override
  String settingsProviderNameClash(String baseUrl) =>
      'This name is already used by a provider on $baseUrl — pick another name';
  @override
  String get settingsBaseUrlLabel => 'Base URL';
  @override
  String get settingsBaseUrlHelper => 'OpenAI-compatible endpoint';
  @override
  String get settingsModelIdLabel => 'Model id';
  @override
  String get settingsModelIdOptionalLabel => 'Model id (optional)';
  @override
  String get settingsDefaultModelHint => 'Tap to choose';
  @override
  String get settingsApiKeyOptionalLabel => 'API key (optional)';
  @override
  String get settingsEditorKeepKeyNote =>
      'A key is saved for this provider — leave the field empty to keep it.';
  @override
  String get settingsApiKeyLocalHelper =>
      'Leave empty for local servers (llama.cpp, Ollama, LM Studio)';
  @override
  String get settingsKeyNoteHosted =>
      'In-memory only: your key is never persisted and is gone on reload. '
      'Calls go straight from your browser to the provider — nothing is '
      'proxied or stored.';
  @override
  String get settingsKeyNoteHostedSecure =>
      "Saved keys are stored in the device's secure key store "
      '(Keychain/Keystore) while it\'s available; a key only typed into '
      'the form stays in memory for this session. Calls go straight from '
      'the app to the provider — nothing is proxied.';
  @override
  String get settingsEditorKeyNote =>
      'Name, URL and model are saved; the key is kept in memory for this '
      'session only — never persisted.';
  @override
  String get settingsEditorKeyNoteSecure =>
      "Name, URL and model are saved; the key is stored in the device's "
      "secure key store (Keychain/Keystore) while it's available.";

  @override
  String missingKeyOnDevice(String name) =>
      '$name: no API key on this device — re-enter it.';
  @override
  String get settingsCorsNoteOllama =>
      'Calls go straight from your browser to ollama.com, which currently '
      'does not send CORS headers — browser calls fail. Use OpenRouter here, '
      'or pick Ollama from the mobile/desktop app instead.';
  @override
  String get settingsCorsNoteCustom =>
      'Any OpenAI-compatible endpoint. The provider must allow browser '
      '(CORS) requests — api.anthropic.com does not, so reach Anthropic '
      'models via OpenRouter instead.';
  @override
  String get settingsPresetAiin => 'AIIN (aiin.by)';
  @override
  String get settingsPresetOpenrouter => 'OpenRouter';
  @override
  String get settingsOpenRouterOAuthButton => 'Authorize with OpenRouter';
  @override
  String get settingsOpenRouterOAuthSheetTitle => 'OpenRouter authorization';
  @override
  String get settingsOpenRouterOAuthSheetBody =>
      'After authorizing on the OpenRouter page, paste the code shown on '
      'screen below.';
  @override
  String get settingsOpenRouterOAuthCodeLabel => 'Authorization code';
  @override
  String get settingsOpenRouterOAuthConfirmButton => 'Connect';
  @override
  String settingsOpenRouterOAuthError(String message) =>
      'OpenRouter authorization failed: $message';
  @override
  String get settingsPresetOllama => 'Ollama';
  @override
  String get settingsPresetGemini => 'Google Gemini';
  @override
  String get settingsPresetDial => 'DIAL';
  @override
  String get settingsPresetMinimax => 'MiniMax';
  @override
  String get settingsPresetCustom => 'Custom';
  @override
  String get settingsPresetWebllm => 'On-device (WebLLM)';
  @override
  String get settingsPresetTransformersJs => 'On-device (transformers.js)';
  @override
  String get settingsModelsFetching => 'Fetching models from the endpoint…';
  @override
  String get modelPickerSearchHelper =>
      'Type to filter models by name, or enter any model id';
  @override
  String modelPickerUseManual(String query) => 'Use "$query"';
  @override
  String get modelPickerNoEndpointModels =>
      'The endpoint listed no models — type the id manually';
  @override
  String get modelPickerBundledCatalogNote =>
      'Live list unavailable — showing the bundled catalog';
  @override
  String get modelPickerPriceFree => 'Free';
  @override
  String get modelPickerPriceUsageBased => 'Usage-based';
  @override
  String modelPickerPriceFrom(String label) => 'from $label';
  @override
  String get mediaModelsMainConnection => 'Main connection';
  @override
  String get mediaModelsUnsupported => 'Unsupported';
  @override
  String get mediaModelsUnsupportedHint =>
      'Remove the capability — media tools refuse this slot';
  @override
  String get mediaModelsCapabilitiesNote =>
      "This endpoint's models suggest support for:";
  @override
  String get mediaModelsVoiceLabel => 'Voice (optional)';
  @override
  String get mediaModelsVoiceHint => 'provider voice name';
  @override
  String get mediaModelsSlotImageGeneration => 'Image generation';
  @override
  String get mediaModelsSlotAudioTts => 'Text-to-speech';
  @override
  String get mediaModelsSlotMusicGeneration => 'Music generation';
  @override
  String get mediaModelsSlotVideoGeneration => 'Video generation';
  @override
  String get mediaModelsSlotVision => 'Vision (image reading)';
  @override
  String get mediaModelsSlotTranscription => 'Transcription';
  @override
  String get mediaModelsSectionTitle => 'Media models';
  @override
  String get mediaModelsSectionNote =>
      'Media calls fail until a slot is configured — pick "Same as main '
      'connection" to serve a slot from the main connection explicitly.';
  @override
  String get mediaModelsFallbackSummary => 'Same as main connection';

  @override
  String get mediaModelsUnconfiguredSummary => 'Not configured';

  @override
  String settingsDeleteProviderTitle(String name) => 'Delete $name?';
  @override
  String get settingsDeleteProviderBody =>
      'The provider is removed from the picker. The current connection is '
      'not affected.';
  @override
  String settingsProviderModelSummary(String model, String provider) =>
      '$model · $provider';
  @override
  String mediaModelsOverrideSummary(String host, String modelId) =>
      '$modelId · $host';

  @override
  String providersHostProvidedBy(String name) => 'provided by $name';
  @override
  String mediaModelsEditTitle(String slot) => 'Edit $slot';

  @override
  String get copilotSheetTitle => 'Connect GitHub Copilot';
  @override
  String get copilotSignInButton => 'Sign in with GitHub';
  @override
  String get copilotPasteTokenToggle => 'Paste a GitHub token instead';
  @override
  String get copilotPasteTokenLabel => 'GitHub token';
  @override
  String get copilotPasteTokenContinue => 'Continue';
  @override
  String copilotUserCodeHint(String uri) => 'Enter this code at $uri';
  @override
  String get copilotOpenVerification => 'Open github.com/login/device';
  @override
  String get copilotOpenManually =>
      'Could not open the browser — visit the page manually.';
  @override
  String get copilotWaiting => 'Waiting for authorization…';
  @override
  String get copilotCancel => 'Cancel';
  @override
  String get copilotPlanLabel => 'Copilot plan';
  @override
  String get copilotPlanIndividual => 'Individual';
  @override
  String get copilotPlanBusiness => 'Business';
  @override
  String get copilotPlanEnterprise => 'Enterprise';
  @override
  String get copilotPlanCustom => 'Custom endpoint';
  @override
  String get copilotCustomBaseUrlLabel => 'Custom Copilot API base URL';
  @override
  String get copilotEntryNameLabel => 'Entry name';
  @override
  String get copilotConnectButton => 'Connect Copilot';
  @override
  String get copilotModelLabel => 'Model';
  @override
  String get copilotModelsFetchFailed =>
      'Could not fetch the model list — enter a model id manually.';
  @override
  String get copilotEndpointDisabled =>
      'Copilot rejected the sign-in — the plan may be disabled for this '
      'account or organization. You can paste an existing GitHub token '
      'instead.';
}

/// The Russian [FaUiStrings] defaults.
class FaUiStringsRu extends FaUiStrings {
  /// Creates the Russian strings.
  const FaUiStringsRu();

  @override
  String get voiceChatSectionTitle => 'Голосовой чат';
  @override
  String get voiceChatSectionDescription =>
      'Живой сабагент голосового чата использует эти модели. Модель '
      'маршрутизации только говорит и передаёт сложные задачи основному '
      'агенту; транскрипция = «Как основное подключение» отправляет звук '
      'напрямую.';

  @override
  String get voiceSettingsSpeed => 'Скорость';

  @override
  String get voiceSettingsLanguage => 'Язык';

  @override
  String get voiceSettingsAutoDetect => 'Автоопределение';

  @override
  String get voiceSettingsModels => 'Модели голоса';

  @override
  String get voiceSettingsReset => 'Сбросить';

  @override
  String get voiceSettingsPreviewTooltip => 'Прослушать голос';

  @override
  String get voiceSettingsDefaultVoice => 'По умолчанию';

  @override
  String voiceLanguageName(String code) => switch (code) {
    'auto' => 'Автоопределение',
    'en' => 'English',
    'ru' => 'Русский',
    'es' => 'Español',
    'fr' => 'Français',
    'de' => 'Deutsch',
    'pt' => 'Português',
    'it' => 'Italiano',
    'zh' => '中文',
    'ja' => '日本語',
    _ => code,
  };

  @override
  String voiceLiveStateLabel(VoiceTurnState state) => switch (state) {
    VoiceTurnState.idle => 'Ожидание',
    VoiceTurnState.listening => 'Слушаю…',
    VoiceTurnState.thinking => 'Думаю…',
    VoiceTurnState.speaking => 'Говорю',
  };

  @override
  String get voiceLiveSemanticsTitle => 'Голосовая сессия';

  @override
  String get voiceLiveVoiceInputSemantics => 'Голосовой ввод';

  @override
  String get voiceLiveChooseModels => 'Выберите модели голоса';

  @override
  String get voiceLiveSettingsTooltip => 'Настройки голосового чата';

  @override
  String get voiceLiveMuteTooltip => 'Выключить микрофон';

  @override
  String get voiceLiveUnmuteTooltip => 'Включить микрофон';

  @override
  String get voiceLiveEndTooltip => 'Завершить голосовой чат';

  @override
  String get voiceLiveBadge => 'LIVE';

  @override
  String get voiceLiveSetupTitle => 'Голосу нужны модели';

  @override
  String get voiceLiveSetupBody =>
      'Выберите модель распознавания речи для вашего голоса и модель '
      'синтеза речи для ответов. Голос направляется в активный чат.';

  @override
  String get voiceLiveAsrLabel => 'Распознавание речи (ASR)';

  @override
  String get voiceLiveAsrAction => 'Выбрать модель ASR';

  @override
  String get voiceLiveTtsLabel => 'Синтез речи (TTS)';

  @override
  String get voiceLiveTtsAction => 'Выбрать модель TTS';

  @override
  String get voiceLiveFooterSetup =>
      'Выберите модели ASR и TTS, чтобы выйти в эфир, — голос направляется '
      'в активную сессию чата';

  @override
  String get voiceLiveFooterListening =>
      'Сабагент голосового чата слушает — сложные задачи уходят основному '
      'агенту';

  @override
  String get voiceTransportTitle => 'Голосовой транспорт';

  @override
  String get voiceTransportAuto => 'Авто';

  @override
  String get voiceTransportStreaming => 'Потоковый';

  @override
  String get voiceTransportNonStreaming => 'Без потока';

  @override
  String get voiceTransportHelp =>
      '«Авто» выбирает WebSocket AIIN для моделей речи/транскрипции AIIN; '
      '«Потоковый» включает его принудительно; «Без потока» использует '
      'HTTP.';

  @override
  String get voiceTransportSameAsRouter =>
      'Как у голосовой модели маршрутизации';

  @override
  String voiceCallDetailSubtitle(String duration) =>
      'Голосовой звонок · $duration';

  String get settingsProvidersSectionTitle => 'Провайдеры';
  @override
  String get settingsLocalProvidersSectionTitle => 'Локальные модели';
  @override
  String get settingsAddProvider => 'Добавить провайдера';

  @override
  String get ssoFlowUnavailableTooltip =>
      'Вход через провайдера недоступен в этом приложении';

  @override
  String get settingsEditProviderTitle => 'Изменить провайдера';
  @override
  String get settingsDefaultChatModelTitle => 'Модель чата по умолчанию';
  @override
  String get settingsPickProviderTitle => 'Выбор провайдера';
  @override
  String get settingsPickModelTitle => 'Выбор модели';
  @override
  String get settingsApplyButton => 'Применить';
  @override
  String get settingsSaveButton => 'Сохранить';
  @override
  String get settingsCancelButton => 'Отмена';
  @override
  String get settingsDeleteButton => 'Удалить';
  @override
  String get settingsReauthenticateButton => 'Войти заново';
  @override
  String get settingsNameRequired => 'Требуется имя';
  @override
  String get settingsBaseUrlRequired => 'Требуется базовый URL';
  @override
  String get settingsModelIdRequired => 'Требуется ID модели';
  @override
  String get settingsApiKeyRequired => 'Требуется ключ API';
  @override
  String get settingsProviderNameLabel => 'Имя';
  @override
  String get settingsProviderNameHint => 'Мой провайдер';
  @override
  String settingsProviderNameClash(String baseUrl) =>
      'Это имя уже используется провайдером на $baseUrl — выберите другое';
  @override
  String get settingsBaseUrlLabel => 'Базовый URL';
  @override
  String get settingsBaseUrlHelper => 'OpenAI-совместимая конечная точка';
  @override
  String get settingsModelIdLabel => 'ID модели';
  @override
  String get settingsModelIdOptionalLabel => 'ID модели (необязательно)';
  @override
  String get settingsDefaultModelHint => 'Нажмите, чтобы выбрать';
  @override
  String get settingsApiKeyOptionalLabel => 'Ключ API (необязательно)';
  @override
  String get settingsEditorKeepKeyNote =>
      'Для этого провайдера сохранён ключ — оставьте поле пустым, чтобы не '
      'менять его.';
  @override
  String get settingsApiKeyLocalHelper =>
      'Оставьте пустым для локальных серверов (llama.cpp, Ollama, LM Studio)';
  @override
  String get settingsKeyNoteHosted =>
      'Только в памяти: ваш ключ нигде не сохраняется и исчезает после '
      'перезагрузки. Запросы идут напрямую из браузера к провайдеру — ничего '
      'не проксируется и не хранится.';
  @override
  String get settingsKeyNoteHostedSecure =>
      'Сохранённые ключи хранятся в защищённом хранилище ключей устройства '
      '(Keychain/Keystore), пока оно доступно; ключ, только введённый в '
      'форму, остаётся в памяти на этот сеанс. Запросы идут напрямую из '
      'приложения к провайдеру — ничего не проксируется.';
  @override
  String get settingsEditorKeyNote =>
      'Имя, URL и модель сохраняются; ключ хранится в памяти только для '
      'этого сеанса — он не записывается на диск.';
  @override
  String get settingsEditorKeyNoteSecure =>
      'Имя, URL и модель сохраняются; ключ хранится в защищённом хранилище '
      'ключей устройства (Keychain/Keystore), пока оно доступно.';

  @override
  String missingKeyOnDevice(String name) =>
      '$name: на этом устройстве нет API-ключа — введите его заново.';
  @override
  String get settingsCorsNoteOllama =>
      'Запросы идут напрямую из браузера на ollama.com, который сейчас не '
      'отправляет заголовки CORS, — вызовы из браузера завершаются ошибкой. '
      'Используйте здесь OpenRouter или выберите Ollama в мобильном/'
      'десктопном приложении.';
  @override
  String get settingsCorsNoteCustom =>
      'Любая OpenAI-совместимая конечная точка. Провайдер должен разрешать '
      'браузерные (CORS) запросы — api.anthropic.com их не разрешает, '
      'поэтому к моделям Anthropic обращайтесь через OpenRouter.';
  @override
  String get settingsPresetAiin => 'AIIN (aiin.by)';
  @override
  String get settingsPresetOpenrouter => 'OpenRouter';
  @override
  String get settingsOpenRouterOAuthButton => 'Авторизоваться через OpenRouter';
  @override
  String get settingsOpenRouterOAuthSheetTitle => 'Авторизация OpenRouter';
  @override
  String get settingsOpenRouterOAuthSheetBody =>
      'После авторизации на странице OpenRouter вставьте показанный код ниже.';
  @override
  String get settingsOpenRouterOAuthCodeLabel => 'Код авторизации';
  @override
  String get settingsOpenRouterOAuthConfirmButton => 'Подключить';
  @override
  String settingsOpenRouterOAuthError(String message) =>
      'Ошибка авторизации OpenRouter: $message';
  @override
  String get settingsPresetOllama => 'Ollama';
  @override
  String get settingsPresetGemini => 'Google Gemini';
  @override
  String get settingsPresetDial => 'DIAL';
  @override
  String get settingsPresetMinimax => 'MiniMax';
  @override
  String get settingsPresetCustom => 'Пользовательский';
  @override
  String get settingsPresetWebllm => 'На устройстве (WebLLM)';
  @override
  String get settingsPresetTransformersJs => 'На устройстве (transformers.js)';
  @override
  String get settingsModelsFetching => 'Загрузка списка моделей с эндпоинта…';
  @override
  String get modelPickerSearchHelper =>
      'Введите текст для фильтрации моделей или любой ID модели';
  @override
  String modelPickerUseManual(String query) => 'Использовать «$query»';
  @override
  String get modelPickerNoEndpointModels =>
      'Эндпоинт не вернул модели — введите ID вручную';
  @override
  String get modelPickerBundledCatalogNote =>
      'Живой список недоступен — показан встроенный каталог';
  @override
  String get modelPickerPriceFree => 'Бесплатно';
  @override
  String get modelPickerPriceUsageBased => 'Оплата по использованию';
  @override
  String modelPickerPriceFrom(String label) => 'от $label';
  @override
  String get mediaModelsMainConnection => 'Основное подключение';
  @override
  String get mediaModelsUnsupported => 'Не поддерживается';
  @override
  String get mediaModelsUnsupportedHint =>
      'Убрать возможность — медиа-инструменты отклоняют этот слот';
  @override
  String get mediaModelsCapabilitiesNote =>
      'Модели этого эндпоинта поддерживают:';
  @override
  String get mediaModelsVoiceLabel => 'Голос (необязательно)';
  @override
  String get mediaModelsVoiceHint => 'имя голоса провайдера';
  @override
  String get mediaModelsSlotImageGeneration => 'Генерация изображений';
  @override
  String get mediaModelsSlotAudioTts => 'Синтез речи';
  @override
  String get mediaModelsSlotMusicGeneration => 'Генерация музыки';
  @override
  String get mediaModelsSlotVideoGeneration => 'Генерация видео';
  @override
  String get mediaModelsSlotVision => 'Зрение (чтение изображений)';
  @override
  String get mediaModelsSlotTranscription => 'Транскрипция';
  @override
  String get mediaModelsSectionTitle => 'Медиамодели';
  @override
  String get mediaModelsSectionNote =>
      'Медиа-запросы не выполняются, пока слот не настроен — пункт «Как '
      'основное подключение» явно включает слот через основное подключение.';
  @override
  String get mediaModelsFallbackSummary => 'Как основное подключение';

  @override
  String get mediaModelsUnconfiguredSummary => 'Не настроено';

  @override
  String settingsDeleteProviderTitle(String name) => 'Удалить $name?';
  @override
  String get settingsDeleteProviderBody =>
      'Провайдер удаляется из списка выбора. Текущее подключение не '
      'затрагивается.';
  @override
  String settingsProviderModelSummary(String model, String provider) =>
      '$model · $provider';
  @override
  String mediaModelsOverrideSummary(String host, String modelId) =>
      '$modelId · $host';

  @override
  String providersHostProvidedBy(String name) => 'предоставлено: $name';
  @override
  String mediaModelsEditTitle(String slot) => 'Изменить: $slot';

  @override
  String get copilotSheetTitle => 'Подключить GitHub Copilot';
  @override
  String get copilotSignInButton => 'Войти через GitHub';
  @override
  String get copilotPasteTokenToggle => 'Вставить токен GitHub';
  @override
  String get copilotPasteTokenLabel => 'Токен GitHub';
  @override
  String get copilotPasteTokenContinue => 'Продолжить';
  @override
  String copilotUserCodeHint(String uri) => 'Введите код на $uri';
  @override
  String get copilotOpenVerification => 'Открыть github.com/login/device';
  @override
  String get copilotOpenManually =>
      'Не удалось открыть браузер — откройте страницу вручную.';
  @override
  String get copilotWaiting => 'Ожидаем подтверждение…';
  @override
  String get copilotCancel => 'Отмена';
  @override
  String get copilotPlanLabel => 'Тариф Copilot';
  @override
  String get copilotPlanIndividual => 'Индивидуальный';
  @override
  String get copilotPlanBusiness => 'Бизнес';
  @override
  String get copilotPlanEnterprise => 'Корпоративный';
  @override
  String get copilotPlanCustom => 'Свой эндпоинт';
  @override
  String get copilotCustomBaseUrlLabel => 'Свой базовый URL Copilot API';
  @override
  String get copilotEntryNameLabel => 'Имя записи';
  @override
  String get copilotConnectButton => 'Подключить Copilot';
  @override
  String get copilotModelLabel => 'Модель';
  @override
  String get copilotModelsFetchFailed =>
      'Не удалось получить список моделей — введите id модели вручную.';
  @override
  String get copilotEndpointDisabled =>
      'Copilot отклонил вход — возможно, тариф отключён для этого аккаунта '
      'или организации. Можно вставить существующий токен GitHub.';
}

/// Exposes a host-provided [FaUiStrings] implementation to the widget tree;
/// [FaUiStrings.of] prefers it over the built-in locale defaults.
class FaUiStringsScope extends InheritedWidget {
  /// Creates a scope exposing [strings].
  const FaUiStringsScope({
    super.key,
    required this.strings,
    required super.child,
  });

  /// The strings every fa_ui widget below resolves.
  final FaUiStrings strings;

  @override
  bool updateShouldNotify(FaUiStringsScope oldWidget) =>
      strings != oldWidget.strings;
}
