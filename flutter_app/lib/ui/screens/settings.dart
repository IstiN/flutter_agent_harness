import 'dart:async';

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/settings_env.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/aiin_connect_flow.dart';
import 'package:fa/services/chatgpt_oauth_flow.dart';
import 'package:fa/services/copilot_connect_flow.dart';
import 'package:fa/services/codemie_sso_flow.dart';
import 'package:fa/ui/widgets/github_account_section.dart';
import 'package:fa/ui/widgets/fah_wallpaper.dart';
import 'package:fa/ui/widgets/messenger_section_header.dart';
import 'package:fa/ui/widgets/store_get_banner.dart';
import 'package:fa/ui/widgets/approval_ui.dart';
import 'package:fa/services/keychain_store.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/ondevice_config_store.dart';
import 'package:fa/services/quota_store.dart';
import 'package:fa/services/launcher_layout_store.dart';
import 'package:fa/services/openrouter_oauth_coordinator.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/session_keys_store.dart';
import 'package:fa/services/skills_access_store.dart';
import 'package:fa/ui/screens/context_window_settings.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:fa/ui/screens/skills_toggles_section.dart';
import 'package:fa/ui/screens/tools_availability_section.dart';
import 'package:fa/ui/screens/redaction_section.dart';
import 'package:fa/services/task_models_store.dart';
import 'package:fa/transformers_js/transformers_js_cache_section.dart';
import 'package:fa/transformers_js/transformers_js_service.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/ui/screens/dap_settings_page.dart';
import 'package:fa/services/mobile/mobile_services.dart';
import 'package:fa/ui/screens/models_settings_page.dart';
import 'package:fa/services/project_mount_env.dart' show SessionCwd;
import 'package:fa/ui/screens/provider_editor_page.dart';
import 'package:fa/ui/screens/providers_section.dart';
import 'package:fa/webllm/webllm_cache_section.dart';
import 'package:fa/webllm/webllm_service.dart';
import 'package:fa/webllm/webllm_types.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';

import 'endpoint_models_controller.dart';

import 'settings_archived_sessions.dart';
import 'settings_sections.dart';
import 'settings_flows.dart';
import 'settings_keys_section.dart';
import 'settings_home_sections.dart';

export 'package:fa_ui/fa_ui.dart'
    show ProviderPreset, ModelIdAutocompleteField, OpenRouterOAuthButton;
export 'settings_sections.dart'
    show
        ThemeModeSection,
        ImagePreviewsSection,
        TrajectorySettingsSection,
        VisualDirectionSection,
        ThemePacksSection,
        ChatTextSection,
        CompactionSection,
        CliOnlySettingsSection,
        ProviderQueueSection;
export 'settings_keys_section.dart' show KeysSection, MediaModelsSection;
export 'settings_home_sections.dart'
    show
        HomeGridSection,
        ResetAppsSection,
        SkillsAccessSection,
        OnboardingReplaySection,
        MobileAutomationSection,
        DebugLogsSection;

/// Internal: shared across the settings facade files.
/// Shared Fa dialog chrome for the few confirmations that remain Material
/// dialogs. The layout, actions, focus and route results stay unchanged.
RoundedSuperellipseBorder settingsDialogShape(BuildContext context) {
  final tokens = faui.FaDesignTokens.of(context);
  return RoundedSuperellipseBorder(
    borderRadius: BorderRadius.circular(tokens.radiusLg),
    side: BorderSide(color: tokens.hairline),
  );
}

/// The key-storage notes match the platform: on secure-store surfaces
/// (iOS/macOS Keychain, Android Keystore — see [KeychainStore]) saved keys
/// persist on device; elsewhere the session/app-sandbox wording applies.
String settingsKeyNoteHostedFor(AppLocalizations l10n) =>
    KeychainStore.isSupported
    ? l10n.settingsKeyNoteHostedSecure
    : l10n.settingsKeyNoteHosted;

/// Custom-provider variant of [settingsKeyNoteHostedFor].
String settingsKeyNoteCustomFor(AppLocalizations l10n) =>
    KeychainStore.isSupported
    ? l10n.settingsKeyNoteCustomSecure
    : l10n.settingsKeyNoteCustom;

/// Provider-editor variant of [settingsKeyNoteHostedFor].
String settingsEditorKeyNoteFor(AppLocalizations l10n) =>
    KeychainStore.isSupported
    ? l10n.settingsEditorKeyNoteSecure
    : l10n.settingsEditorKeyNote;

/// The BYOK connection form shared by the first-run [SetupScreen] and the
/// in-chat [SettingsScreen].
///
/// The provider picker mixes the built-in [ProviderPreset]s with user-added
/// [CustomProvider]s from [registry]; "Add provider" saves a named
/// OpenAI-compatible endpoint (name, base URL, model id) that persists
/// across reloads (see [ProviderRegistry]). Keys typed into this form are
/// remembered in memory for the session only (see
/// [ProviderRegistry.rememberKey]); persisting a key is an explicit action
/// in the settings Keys section (see [SessionKeysStore]), and saved keys
/// prefill this form (see [AgentSettingsForm.keysStore]). The key is
/// optional for custom providers (built-in [ProviderPreset.custom] and
/// saved [CustomProvider]s) — local llama.cpp/Ollama/LM Studio servers need
/// none;
/// the hosted presets (OpenRouter, Ollama Cloud) still require one.
class AgentSettingsForm extends StatefulWidget {
  const AgentSettingsForm({
    super.key,
    required this.onConnect,
    this.connectLabel,
    this.registry,
    this.initialConnection,
    this.initialProvider,
    this.keysStore,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.isWeb,
    this.modelsFetcher,
  });

  /// Called with the assembled [AgentConfig]. Throw to surface an error in
  /// the form; return normally when the connection succeeded.
  final Future<void> Function(AgentConfig config) onConnect;

  /// Label of the primary button (`Start chat` on first run, `Apply` from
  /// the settings dialog). `null` falls back to the localized `Start chat`.
  final String? connectLabel;

  /// The user-added providers shown in the picker. `null` falls back to a
  /// non-persisting in-memory registry (tests, previews).
  final ProviderRegistry? registry;

  /// The last successful connection (see [LastConnectionStore]), pre-selected
  /// when the form opens. For on-device kinds the stored model is verified
  /// against the engine's cache/installed state: still present → pre-selected;
  /// removed meanwhile → the provider stays pre-selected but the model falls
  /// back to the default preset with a small note. `null` keeps the
  /// env-based defaults.
  final LastConnection? initialConnection;

  /// A provider preset to pre-select (the settings default-chat-model
  /// flow's on-device route), overriding the env-based defaults.
  /// [initialConnection], when also given, still wins.
  final ProviderPreset? initialProvider;

  /// The saved-keys store (see [SessionKeysStore]): key fields prefill from
  /// it when neither `--dart-define` nor `.env` provides a value. `null`
  /// keeps the env-only behavior (tests).
  final SessionKeysStore? keysStore;

  /// Engine override for the on-device WebLLM provider (tests); defaults to
  /// the platform singleton.
  final WebLlmEngineApi? webLlmEngine;

  /// Engine override for the on-device transformers.js provider (tests);
  /// defaults to the platform singleton.
  final TransformersJsEngineApi? transformersJsEngine;

  /// Platform override for tests (host tests run with `kIsWeb == false`, so
  /// the web-only provider visibility — [transformersJsProviderVisible] — is
  /// exercised through this seam).
  final bool? isWeb;

  /// `/models` fetch override (tests); defaults to the production HTTP
  /// fetch + shared parser. Feeds the model quick select AND the
  /// connect-time limits.
  final ModelsEndpointFetcher? modelsFetcher;

  @override
  State<AgentSettingsForm> createState() => AgentSettingsFormState();
}

/// Internal: shared across the settings facade files.
class AgentSettingsFormState extends State<AgentSettingsForm> {
  /// Internal: shared across the settings facade files.
  /// The picker selection: a built-in [ProviderPreset] or a user-added
  /// [CustomProvider].
  late Object selection;

  /// Internal: shared across the settings facade files.
  late String lastDefaultModel;

  /// Internal: shared across the settings facade files.
  /// Provider-first flow: the user picks a provider from the list, then the
  /// configuration fields appear. Starts as `true` (list only) when no
  /// provider is pre-selected; `false` when restoring a connection or a
  /// preset is forced.
  var showProviderListOnly = true;

  /// Internal: shared across the settings facade files.
  late final ProviderRegistry registry;

  /// Internal: shared across the settings facade files.
  late final TextEditingController keyController;

  /// Internal: shared across the settings facade files.
  late final TextEditingController modelController;

  /// Internal: shared across the settings facade files.
  late final TextEditingController urlController;

  /// Internal: shared across the settings facade files.
  /// Selected on-device model (only meaningful for [ProviderPreset.webllm]).
  WebLlmModelPreset webllmModel = webLlmModelPresets.first;

  /// Internal: shared across the settings facade files.
  /// Selected on-device model (only meaningful for
  /// [ProviderPreset.transformersJs]).
  TransformersJsModelPreset transformersJsModel =
      transformersJsModelPresets.first;

  /// Internal: shared across the settings facade files.
  /// Web-ness of the platform (overridable for tests — see
  /// [AgentSettingsForm.isWeb]).
  late final bool isWeb = widget.isWeb ?? kIsWeb;

  /// Engine-init progress while the on-device model downloads/compiles.
  double? _loadFraction;
  String? _loadStatus;

  /// Internal: shared across the settings facade files.
  /// Note shown when the last connection's on-device model is no longer
  /// cached/installed (the provider stays pre-selected; the model falls back
  /// to the default preset). Cleared when the user changes the selection.
  String? staleModelNote;

  /// Internal: shared across the settings facade files.
  /// Platform-appropriate OpenRouter OAuth callback URL. `null` on desktop
  /// (a localhost server is started lazily by the coordinator).
  String? oauthCallbackUrl;

  /// Internal: shared across the settings facade files.
  /// The endpoint model quick-select (fetched list, limits, provenance,
  /// debounce + stale guard) — extracted into its own controller.
  late EndpointModelsController models;

  /// Whether [models] exists yet: initState registers [_onModelIdChanged]
  /// on the model field BEFORE the controller is constructed (the
  /// last-connection prefill at the top of initState edits the field and
  /// fires the listener synchronously), so the listener must not touch the
  /// late field until construction — a raw read crashes with a
  /// LateInitializationError mid-prefill (CI: setup_prefill/setup_golden).
  bool _modelsReady = false;

  /// Internal: shared across the settings facade files.
  /// The model field's focus node (drives the quick-select overlay).
  final FocusNode modelFocusNode = FocusNode();

  /// Internal: shared across the settings facade files.
  bool loading = false;

  /// Internal: shared across the settings facade files.
  String? error;

  /// Internal: shared across the settings facade files.
  /// Whether the hosted model accepts image input (the "vision" checkbox).
  /// Initialized from the [modelIdSuggestsVision] heuristic and re-derived
  /// on every model-id edit until the user toggles it manually.
  bool vision = false;

  /// Internal: shared across the settings facade files.
  bool visionOverridden = false;

  @override
  void initState() {
    super.initState();
    registry = widget.registry ?? ProviderRegistry.inMemory();
    registry.addListener(_onRegistryChanged);
    final initialUrl = settingsEnv(
      'BASE_URL',
      ProviderPreset.openrouter.baseUrl!,
    );
    final preset = ProviderPreset.fromBaseUrl(initialUrl);
    selection = preset;
    // The key starts empty: the value depends on the selected provider
    // (env/saved-keys for hosted presets, the registry/keychain for saved
    // custom providers) and is filled after the initial selection lands.
    keyController = TextEditingController(text: '');
    lastDefaultModel = presetDefaultModel(preset);
    modelController = TextEditingController(
      text: settingsEnv('MODEL_ID', presetDefaultModel(preset)),
    );
    vision = modelIdSuggestsVision(modelController.text);
    modelController.addListener(_onModelIdChanged);
    urlController = TextEditingController(text: initialUrl);
    // The last connection wins over the env-based defaults.
    final forcedProvider = widget.initialProvider;
    if (forcedProvider != null) _applyPreset(forcedProvider);
    final connection = widget.initialConnection;
    if (connection != null) _applyLastConnection(connection);
    // When restoring a connection, skip the provider-only step — the
    // provider is already known, show the config fields directly.
    if (connection != null || forcedProvider != null) {
      showProviderListOnly = false;
    }
    // Fill the key field according to the final selection (hosted preset →
    // env/saved-keys; custom provider → registry).
    if (selection is ProviderPreset) {
      keyController.text = prefillKeyForPreset(selection as ProviderPreset);
    } else if (selection is CustomProvider) {
      keyController.text =
          registry.keyFor((selection as CustomProvider).id) ?? '';
    }
    // The endpoint's model list feeds the model field's quick select;
    // endpoint/key edits refetch (debounced).
    models = EndpointModelsController(
      mutate: (fn) {
        if (mounted) setState(fn);
      },
      baseUrl: () => urlController.text,
      apiKey: () => keyController.text,
      identityKind: () => _selectionKind,
      fetchEnabled: () => !isOnDevice && !isTransformersJs,
      overrideFetcher: () => widget.modelsFetcher,
      // gh-2597: an empty field on a saved entry resolves the entry's
      // STORED credential into the fetch (the restarted-app scenario) —
      // the resolved value rides only the fetch call, never the field.
      storedCredential: () async {
        final current = selection;
        if (current is! CustomProvider) return null;
        return registry.storedKeyFor(current.id);
      },
      entryRequiresKey: () {
        final current = selection;
        return current is CustomProvider && current.requiresKey;
      },
    );
    urlController.addListener(models.schedule);
    keyController.addListener(models.schedule);
    models.schedule();
    _modelsReady = true;
    oauthCallbackUrl = OpenRouterOAuthCoordinator.instance.platformCallbackUrl;
  }

  /// The selected registry entry's persisted identity ([CustomProvider.kind],
  /// saved by the connect flow) — the dispatch hint prefers it over URL
  /// matching. Null for hosted presets and free-typed endpoints.
  String? get _selectionKind =>
      selection is CustomProvider ? (selection as CustomProvider).kind : null;

  void _onModelIdChanged() {
    if (visionOverridden) return;
    // The endpoint's reported modalities win over every heuristic (gh-2466):
    // the AIN gateway lists ids the name matcher cannot see
    // (`mistralai/mistral-large-4-0` is text+image), and custom providers
    // (the AIIN connect flow saves one) previously got NO auto-derive at
    // all. A reported image modality checks the box; a reported text-only
    // list unchecks it; an unreported id keeps the hosted-preset heuristic.
    final reported = _modelsReady
        ? models.inputModalities[modelController.text]
        : null;
    if (reported != null) {
      final endpointSays = reported.contains('image');
      if (endpointSays != vision) setState(() => vision = endpointSays);
      return;
    }
    // Only auto-check vision for hosted presets (OpenRouter, Ollama, Gemini)
    // — custom providers like CodeMie have their own models that may not
    // support vision, and the heuristic would falsely enable it.
    if (selection is! ProviderPreset) return;
    final suggested = modelIdSuggestsVision(modelController.text);
    if (suggested != vision) setState(() => vision = suggested);
  }

  @override
  void dispose() {
    models.dispose();
    modelFocusNode.dispose();
    registry.removeListener(_onRegistryChanged);
    keyController.dispose();
    modelController.dispose();
    urlController.dispose();
    super.dispose();
  }

  /// Internal: shared across the settings facade files.
  bool get isOnDevice => selection == ProviderPreset.webllm;

  /// Internal: shared across the settings facade files.
  bool get isTransformersJs => selection == ProviderPreset.transformersJs;

  /// Internal: shared across the settings facade files.
  bool get hasEditableBaseUrl =>
      selection is CustomProvider || selection == ProviderPreset.custom;

  /// Keeps the picker consistent when providers are edited or deleted: a
  /// deleted selection falls back to OpenRouter; an edited one tracks the
  /// registry's instance.
  void _onRegistryChanged() {
    if (!mounted) return;
    final selection = this.selection;
    if (selection is! CustomProvider) {
      setState(() {});
      return;
    }
    CustomProvider? match;
    for (final provider in registry.providers) {
      if (provider.id == selection.id) {
        match = provider;
        break;
      }
    }
    setState(() {
      if (match != null) {
        this.selection = match;
      } else {
        _applyPreset(ProviderPreset.openrouter);
        // The deleted provider's key must not linger next to a different
        // endpoint.
        keyController.clear();
      }
    });
  }

  /// Internal: shared across the settings facade files.
  /// The default model of [preset]: the registry's saved preset-model
  /// override when there is one, the preset's built-in default otherwise.
  String presetDefaultModel(ProviderPreset preset) =>
      registry.presetModelOverride(preset.name) ?? preset.defaultModel;

  /// The env-var name whose value (env → saved-keys → .env) prefills the key
  /// field for a hosted preset. Returns empty string for the blank-slate
  /// [ProviderPreset.custom] and on-device presets (keyless).
  static String _envVarNameForPreset(ProviderPreset preset) => switch (preset) {
    ProviderPreset.openrouter => 'OPENROUTER_API_KEY',
    ProviderPreset.ollamaCloud => 'OPENAI_API_KEY',
    _ => '',
  };

  /// Internal: shared across the settings facade files.
  /// Resolves the key value to prefill for a hosted [preset]: env-var →
  /// saved-keys store → .env → empty. For [ProviderPreset.custom] and
  /// on-device presets returns empty string (no key or keyless).
  String prefillKeyForPreset(ProviderPreset preset) {
    final envName = _envVarNameForPreset(preset);
    if (envName.isEmpty) return '';
    return settingsKeyEnv(envName, widget.keysStore);
  }

  void _applyPreset(ProviderPreset preset) {
    selection = preset;
    visionOverridden = false;
    final baseUrl = preset.baseUrl;
    if (baseUrl != null) {
      urlController.text = baseUrl;
    }
    // Follow the preset's default model only while the user has not typed
    // a custom one (still empty or equal to the previous default).
    final defaultModel = presetDefaultModel(preset);
    final current = modelController.text.trim();
    if (current.isEmpty || current == lastDefaultModel) {
      modelController.text = defaultModel;
    }

    lastDefaultModel = defaultModel;
    staleModelNote = null;
    error = null;
    keyController.text = prefillKeyForPreset(preset);
  }

  /// Internal: shared across the settings facade files.
  void applyCustomProvider(CustomProvider provider) {
    selection = provider;
    visionOverridden = false;
    urlController.text = provider.baseUrl;
    modelController.text = provider.modelId;
    keyController.text = registry.keyFor(provider.id) ?? '';
    lastDefaultModel = provider.modelId;
    staleModelNote = null;
    error = null;
    // Selecting a provider reveals its config fields (provider-first flow).
    showProviderListOnly = false;
  }

  /// Pre-selects the provider/model of the last successful connection (see
  /// [AgentSettingsForm.initialConnection]). Hosted providers prefill
  /// model/URL (a saved [CustomProvider] with the same endpoint+model is
  /// re-selected so its edit/delete affordances appear); on-device kinds
  /// pre-select the provider and model preset, then verify asynchronously
  /// that the weights are still cached/installed — a model removed meanwhile
  /// falls back to the default preset with a note ([staleModelNote]).
  void _applyLastConnection(LastConnection connection) {
    switch (connection.providerKind) {
      case webLlmProviderKind:
        applyWebLlmLastConnection(connection);
      case transformersJsProviderKind:
        applyTransformersJsLastConnection(connection);
      default:
        applyHostedLastConnection(connection);
    }
  }

  /// Internal: shared across the settings facade files.
  void selectProvider(Object value) {
    setState(() {
      switch (value) {
        case ProviderPreset preset:
          _applyPreset(preset);
        case CustomProvider provider:
          applyCustomProvider(provider);
      }
      // Provider-first flow: selecting a provider reveals the config fields.
      showProviderListOnly = false;
    });
  }

  /// Internal: shared across the settings facade files.
  /// Captures the OpenRouter OAuth authorization code automatically.
  ///
  /// On desktop this starts a localhost callback server, rewrites the
  /// `callback_url`, and waits for the redirect. On mobile it waits for a
  /// `fah://oauth/openrouter` deep link; on web it waits for a `postMessage`
  /// from `https://fa1.dev/oauth/openrouter.html`.
  Future<String?> captureOAuthCallback(Uri authUrl) async {
    return OpenRouterOAuthCoordinator.instance.capture(authUrl);
  }

  /// Internal: shared across the settings facade files.
  Future<void> addProvider() async {
    AppAnalytics.instance.screenOpened('provider_editor');
    final result = await Navigator.of(context).push<ProviderEditorResult>(
      MaterialPageRoute(
        builder: (_) => ProviderEditorPage(
          title: context.l10n.settingsAddProvider,
          modelsFetcher: widget.modelsFetcher,
        ),
      ),
    );
    if (result == null || result.deleted) return;
    final provider = await registry.add(
      name: result.name,
      baseUrl: result.baseUrl,
      modelId: result.modelId,
    );
    if (result.apiKey.isNotEmpty) {
      registry.rememberKey(provider.id, result.apiKey);
    }
    setState(() => applyCustomProvider(provider));
    AppAnalytics.instance.providerSaved('add');
  }

  /// Internal: shared across the settings facade files.
  Future<void> editProvider([CustomProvider? provider]) async {
    final target = provider ?? selection;
    if (target is! CustomProvider) return;
    AppAnalytics.instance.screenOpened('provider_editor');
    final result = await Navigator.of(context).push<ProviderEditorResult>(
      MaterialPageRoute(
        builder: (_) => ProviderEditorPage(
          title: context.l10n.settingsEditProviderTitle,
          initial: target,
          hasSavedKey: (registry.keyFor(target.id) ?? '').isNotEmpty,
          registry: registry,
          modelsFetcher: widget.modelsFetcher,
        ),
      ),
    );
    if (result == null) return;
    if (result.deleted) {
      // _onRegistryChanged resets the selection to OpenRouter.
      await registry.remove(target.id);
      AppAnalytics.instance.providerSaved('delete');
      return;
    }
    final updated = CustomProvider(
      id: target.id,
      name: result.name,
      baseUrl: result.baseUrl,
      modelId: result.modelId,
      // Identity rides the rebuild: editing a codex entry's URL must not
      // silently drop it back to URL-shape dispatch guessing.
      provenance: target.provenance,
      requiresKey: target.requiresKey,
      kind: target.kind,
    );
    await registry.update(updated);
    if (result.apiKey.isNotEmpty) {
      registry.rememberKey(updated.id, result.apiKey);
    }
    setState(() => applyCustomProvider(updated));
    AppAnalytics.instance.providerSaved('edit');
  }

  /// Internal: shared across the settings facade files.
  Future<void> connect() async {
    if (isOnDevice) {
      return _connectWebLlm();
    }
    if (isTransformersJs) {
      return _connectTransformersJs();
    }
    return connectHosted();
  }

  /// Internal: shared across the settings facade files.
  /// The part-file helpers' setState bridge (gh-1848 tier-4): setState is
  /// protected — calling it from the settings_flows extension members
  /// would flag invalid_use_of_protected_member, so they route through
  /// this in-class forwarder.
  void formSetState(VoidCallback fn) => setState(fn);

  /// On-device connect: downloads/compiles the selected model (showing
  /// engine-init progress in the form) before handing over to [onConnect].
  /// The engine is a singleton, so the stream function reuses this warm
  /// instance — the first chat turn does not pay the load again.
  Future<void> _connectWebLlm() async {
    final preset = webllmModel;
    final service = widget.webLlmEngine ?? createWebLlmService();
    _beginModelLoad();
    StreamSubscription<WebLlmProgress>? progressSub;
    try {
      progressSub = service.progressEvents.listen(_onModelProgress);
      await _loadAndConnectWebLlm(service, preset);
    } catch (e) {
      _showLoadError(e);
    } finally {
      _endModelLoad(progressSub);
    }
  }

  /// Switches the form into the on-device load state (progress bar, no
  /// stale error).
  void _beginModelLoad() {
    setState(() {
      loading = true;
      error = null;
      _loadFraction = null;
      _loadStatus = null;
    });
  }

  void _onModelProgress(WebLlmProgress report) {
    if (!mounted) return;
    setState(() {
      _loadFraction = report.fraction;
      _loadStatus = report.text;
    });
  }

  Future<void> _loadAndConnectWebLlm(
    WebLlmEngineApi service,
    WebLlmModelPreset preset,
  ) async {
    await service.loadModel(preset);
    if (!mounted) return;
    await widget.onConnect(_webLlmConfig(preset));
  }

  AgentConfig _webLlmConfig(WebLlmModelPreset preset) {
    return AgentConfig(
      providerKind: webLlmProviderKind,
      modelId: preset.id,
      baseUrl: '',
      apiKey: '',
      // No WebLLM-specific system prompt: the default sandbox prompt
      // (identity + capabilities) applies, and the prompt-tools wrapper
      // appends the tool instructions upstream.
      contextWindow: preset.contextWindow,
      maxTokens: 1024,
    );
  }

  void _showLoadError(Object e) {
    if (mounted) {
      setState(() => error = e is StateError ? e.message : e.toString());
    }
  }

  /// Not awaited: the subscription detaches synchronously on cancel(),
  /// and awaiting the completion future can stall this finally inside
  /// widget-test zones (the returned future is zone-scheduled).
  void _endModelLoad(StreamSubscription<WebLlmProgress>? progressSub) {
    unawaited(progressSub?.cancel());
    if (mounted) {
      setState(() {
        loading = false;
        _loadFraction = null;
        _loadStatus = null;
      });
    }
  }

  /// On-device transformers.js connect: downloads/compiles the selected
  /// model (showing download progress in the form) before handing over to
  /// [onConnect]. The engine is a singleton, so the stream function reuses
  /// this warm instance — the first chat turn does not pay the load again.
  /// No HuggingFace token: the ONNX repos are public.
  Future<void> _connectTransformersJs() async {
    final preset = transformersJsModel;
    final service =
        widget.transformersJsEngine ?? createTransformersJsService();
    setState(() {
      loading = true;
      error = null;
      _loadFraction = null;
      _loadStatus = null;
    });
    StreamSubscription<TransformersJsProgress>? progressSub;
    try {
      progressSub = service.progressEvents.listen((report) {
        if (!mounted) return;
        setState(() {
          _loadFraction = report.fraction;
          _loadStatus = report.text;
        });
      });
      await service.loadModel(preset);
      if (!mounted) return;
      await widget.onConnect(
        AgentConfig(
          providerKind: transformersJsProviderKind,
          modelId: preset.id,
          baseUrl: '',
          apiKey: '',
          // No provider-specific system prompt: the default sandbox prompt
          // (identity + capabilities) applies, and the prompt-tools wrapper
          // appends the tool instructions upstream.
          contextWindow: preset.contextWindow,
          maxTokens: 1024,
          supportsImages: preset.supportsVision,
        ),
      );
    } catch (e) {
      if (mounted) {
        setState(() => error = e is StateError ? e.message : e.toString());
      }
    } finally {
      // See _connectWebLlm: not awaited on purpose.
      unawaited(progressSub?.cancel());
      if (mounted) {
        setState(() {
          loading = false;
          _loadFraction = null;
          _loadStatus = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selection = this.selection;
    final corsNote = corsNoteFor(selection);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ...buildProviderHeader(),
        if (!showProviderListOnly) ...[
          buildProviderConfigFields(theme, selection, corsNote),
          ...buildConfigNotes(theme, corsNote),
        ],
        const SizedBox(height: 16),
        if (error != null) buildErrorText(theme),
        buildConnectButton(theme),
      ],
    );
  }

  /// Internal: shared across the settings facade files.
  /// The on-device (WebLLM) replacement for the key/model/URL fields: a
  /// model picker over [webLlmModelPresets], the offline/WebGPU note, and —
  /// while a load is in flight — the engine-init progress bar.
  Widget buildWebLlmFields(ThemeData theme) {
    final tokens = faui.FaDesignTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsDropdown<WebLlmModelPreset>(
          itemKey: ValueKey<WebLlmModelPreset>(webllmModel),
          value: webllmModel,
          labelText: context.l10n.settingsOnDeviceModelLabel,
          items: [
            for (final preset in webLlmModelPresets)
              DropdownMenuItem(
                value: preset,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${preset.displayName} · ${preset.sizeLabel}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (preset.isCoder) ...[
                      const CoderBadge(),
                      const SizedBox(width: 4),
                    ],
                    const ToolsBadge(),
                  ],
                ),
              ),
          ],
          onChanged: loading
              ? null
              : (preset) {
                  if (preset == null) return;
                  setState(() {
                    webllmModel = preset;
                    staleModelNote = null;
                  });
                },
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.memory, size: 16, color: tokens.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.l10n.settingsWebllmNote,
                style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
              ),
            ),
          ],
        ),
        if (loading) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(value: _loadFraction),
          const SizedBox(height: 4),
          Text(
            _loadStatus != null && _loadStatus!.isNotEmpty
                ? _loadStatus!
                : context.l10n.settingsDownloadingWeights,
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }

  /// Internal: shared across the settings facade files.
  /// The on-device (transformers.js) replacement for the key/model/URL
  /// fields: a model picker over [transformersJsModelPresets], the
  /// offline/WebGPU note, and — while a load is in flight — the download
  /// progress bar. No token field: the ONNX repos are public.
  Widget buildTransformersJsFields(ThemeData theme) {
    final tokens = faui.FaDesignTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsDropdown<TransformersJsModelPreset>(
          itemKey: ValueKey<TransformersJsModelPreset>(transformersJsModel),
          value: transformersJsModel,
          labelText: context.l10n.settingsOnDeviceModelLabel,
          items: [
            for (final preset in transformersJsModelPresets)
              DropdownMenuItem(
                value: preset,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${preset.displayName} · ${preset.sizeLabel}',
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (preset.supportsVision) ...[
                      const VisionBadge(),
                      const SizedBox(width: 4),
                    ],
                    const ToolsBadge(),
                  ],
                ),
              ),
          ],
          onChanged: loading
              ? null
              : (preset) {
                  if (preset == null) return;
                  setState(() {
                    transformersJsModel = preset;
                    staleModelNote = null;
                  });
                },
        ),
        const SizedBox(height: 16),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.memory, size: 16, color: tokens.accent),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                context.l10n.settingsTransformersJsNote,
                style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
              ),
            ),
          ],
        ),
        if (loading) ...[
          const SizedBox(height: 12),
          LinearProgressIndicator(value: _loadFraction),
          const SizedBox(height: 4),
          Text(
            _loadStatus != null && _loadStatus!.isNotEmpty
                ? _loadStatus!
                : context.l10n.settingsDownloadingWeights,
            style: theme.textTheme.bodySmall?.copyWith(color: tokens.ink2),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ],
    );
  }
}

/// The gear-icon screen from the chat screen (also opened from the session
/// sidebar's model tile): providers-first — the Providers section (hosted
/// presets + saved custom providers, the current one marked), the Default
/// chat model flow (pick a provider, pick its model → the main connection
/// is reconfigured), per-slot media model overrides, theme, keys, approval
/// mode, and the on-device model caches.
/// Applying a chat model swaps the backend of [service] via
/// [AgentService.reconfigure] — the visible transcript, the sandbox
/// filesystem, and the current session all survive.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    this.service,
    this.env,
    this.registry,
    this.lastConnectionStore,
    this.layoutStore,
    this.webLlmEngine,
    this.transformersJsEngine,
    this.modelsFetcher,
    this.sessionManager,
    this.taskModelsStore,
    this.category,
    this.embedded = false,
    this.categorized = false,
    this.isWeb,
    this.onBack,
  });

  /// The service whose backend the default-chat-model flow reconfigures.
  /// Optional — the post-onboarding empty-manager home shows Settings
  /// with `service == null` and renders a "Connect a provider" CTA at
  /// the top instead of the service-dependent sections.
  final AgentService? service;

  /// The sandbox the "GitHub account" section wires into "My
  /// publications" (shared ledger + publish service) — the app manager
  /// env, the same instance the launcher/apps-panel publish menus use.
  /// Null keeps the publications sheet read-only.
  final ExecutionEnv? env;

  /// The user-added providers shown in the Providers section and the
  /// pickers.
  final ProviderRegistry? registry;

  /// The last-connection store: updated on every successful apply (see
  /// [LastConnectionStore]).
  final LastConnectionStore? lastConnectionStore;

  /// The launcher home-grid layout: when present, the Home grid section
  /// (icons per row) edits it live — the launcher listens to the same
  /// store instance.
  final LauncherLayoutStore? layoutStore;

  /// Engine override for the downloaded-models section (tests); defaults to
  /// the platform singleton.
  final WebLlmEngineApi? webLlmEngine;

  /// Engine override for the on-device transformers.js provider and its
  /// cache section (tests); defaults to the platform singleton.
  final TransformersJsEngineApi? transformersJsEngine;

  /// `/models` fetch override (tests), forwarded to the default-chat-model
  /// flow and the media slot editor.
  final ModelsEndpointFetcher? modelsFetcher;

  /// The app session manager backing the Archived sessions section
  /// (gh-2864). Null hides the section (hosts without a local session
  /// store — the launcher, bare test forms); hosted listings render the
  /// section's own empty state.
  final FlutterSessionManager? sessionManager;

  /// Per-task-role model overrides (`task_models.json`); `null` hides the
  /// Task models section (tests pumping the bare form).
  final TaskModelsStore? taskModelsStore;

  /// The category whose concrete controls replace the transcript in the
  /// wide shell. Null in categorized narrow mode shows the category list.
  final SettingsCategory? category;

  /// Removes route-level chrome: the wide shell owns navigation and the
  /// surrounding center panel.
  final bool embedded;

  /// Enables the six-category drill-down on narrow layouts. The default
  /// keeps the legacy all-sections page for embedders that already provide
  /// their own settings navigation.
  final bool categorized;

  /// Platform override for host-only web visibility tests; production uses
  /// [kIsWeb], matching [AgentSettingsForm.isWeb].
  final bool? isWeb;

  /// Shell-owned back navigation. Category drill-down still returns to the
  /// category root first; at the root this callback returns to Chats.
  final VoidCallback? onBack;

  @override
  State<SettingsScreen> createState() => SettingsScreenState();
}

/// Internal: shared across the settings facade files.
class SettingsScreenState extends State<SettingsScreen> {
  final ScrollController _scrollController = ScrollController();
  SettingsCategory? _selectedCategory;

  bool get _isCategorized =>
      widget.categorized || widget.embedded || widget.category != null;

  SettingsCategory? get _effectiveCategory =>
      widget.category ?? _selectedCategory;

  bool _hideHostOnlyWebSections(BuildContext context) =>
      (widget.isWeb ?? kIsWeb) &&
      ProductConfigScope.of(context).hostOnlyChannels;

  @override
  void initState() {
    super.initState();
    AppAnalytics.instance.screenOpened('settings');
  }

  @override
  void didUpdateWidget(SettingsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.category != widget.category && _scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final taskModels =
        widget.taskModelsStore ?? TaskModelsScope.maybeOf(context);
    final onDeviceConfig = OnDeviceConfigScope.maybeOf(context);
    // The post-onboarding empty-manager home opens Settings with no
    // active service. Every section below depends on it (reconfigure,
    // activeBaseUrl/agentModelId, ApprovalModeSelector wraps it in a
    // controller, …) — render the provider-first CTA as the entire
    // page in that case.
    final service = widget.service;
    // The full settings surface is always rendered — the post-onboarding
    // empty-manager home opens Settings with no active service, but
    // theme / keys / layout / debug logs / onboarding replay are
    // service-independent. Service-dependent sections (default chat
    // model, media slots, approval mode, subagent manager) are
    // gated below; a small Add-provider CTA surfaces at the top so
    // the no-service case still has a clear next action.
    final tokens = faui.FaDesignTokens.of(context);
    final glass = tokens.direction == faui.FaVisualDirection.glass;
    // Wide glass dialogs present this page over the live app (see
    // faui.pushFaPage): the platter samples the app behind the dialog.
    // Standalone glass routes get a local token gradient underlay
    // instead, so the glass has something to sample there too.
    final inGlassDialog = faui.FaGlassDialogScope.of(context);
    final inDialog = faui.FaDialogScope.of(context);
    if (_isCategorized) {
      return _buildCategorized(context, service, taskModels, onDeviceConfig);
    }
    final header = faAppBar(
      context: context,
      title: Text(context.l10n.settingsTitle),
      toolbarHeight: 48,
      centerTitle: false,
      trafficLightClearance: !inDialog,
      leading: Padding(
        padding: const EdgeInsets.only(left: 12),
        child: Center(
          child: faui.FaIconActionButton(
            buttonKey: const ValueKey('settingsBackButton'),
            diameter: 36,
            glyphSize: 20,
            tooltip: MaterialLocalizations.of(context).backButtonTooltip,
            onPressed: () => Navigator.of(context).maybePop(),
            child: const faui.FaIcon(faui.FaSemanticIcon.back),
          ),
        ),
      ),
    );
    final theme = Theme.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 840;
    final floatingPlatter = wide || inDialog;
    final page = Theme(
      // Header and body share ONE platter. A separately painted AppBar was
      // the visible gray band/seam in both opaque and glass directions.
      data: theme.copyWith(
        appBarTheme: theme.appBarTheme.copyWith(
          backgroundColor: Colors.transparent,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          shape: const Border(),
        ),
      ),
      child: Scaffold(
        backgroundColor: glass ? Colors.transparent : tokens.background,
        body: SafeArea(
          child: Padding(
            // A dialog is a floating platter; a phone is a full-bleed page,
            // not a shrunken desktop card with bright strips at its edges.
            padding: _settingsPadding(
              inDialog: inDialog,
              floatingPlatter: floatingPlatter,
            ),
            // The page platter: real liquid glass in the glass direction,
            // the direction's opaque background elsewhere. Sections group
            // into SOLID SettingsGroup cards on top — never glass-in-glass.
            child: faui.FaSurface(
              // The dialog route already owns the glass platter. Painting a
              // second glass surface here produced the double frame and
              // translucent text slivers visible in the Settings screenshot.
              glass: glass && !inDialog,
              useBackdropGroup: glass && !inDialog,
              color: glass && !inDialog
                  ? tokens.surface1.withValues(
                      alpha: theme.brightness == Brightness.light ? .92 : .78,
                    )
                  : tokens.background,
              borderRadius: BorderRadius.circular(
                _settingsPlatterRadius(
                  floatingPlatter: floatingPlatter,
                  inDialog: inDialog,
                ),
              ),
              borderSide: inDialog
                  ? BorderSide.none
                  : BorderSide(color: tokens.hairline),
              child: Column(
                children: [
                  SizedBox(
                    key: const ValueKey('settingsHeader'),
                    height: header.preferredSize.height,
                    child: header,
                  ),
                  const faui.FaHairline(),
                  Expanded(
                    child: Scrollbar(
                      key: const ValueKey('settingsScrollbar'),
                      controller: _scrollController,
                      thumbVisibility: true,
                      thickness: 5,
                      radius: const Radius.circular(8),
                      child: SingleChildScrollView(
                        controller: _scrollController,
                        padding: const EdgeInsets.fromLTRB(16, 12, 20, 32),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            // The App Store Get banner (issue #691 AC4): web + macOS
                            // only, dismissible (persisted), non-blocking — a card at
                            // the top of the scroll, never an overlay. URLs resolve
                            // from the `links:` config section; `links.banner: false`
                            // mounts nothing (the AC7 regression switch).
                            if (widget.env != null)
                              StoreGetBanner(
                                env: widget.env!,
                                showOnPlatform:
                                    kIsWeb ||
                                    defaultTargetPlatform ==
                                        TargetPlatform.macOS,
                              ),
                            ...noServiceHint(context, service),
                            SettingsGroup(
                              label: context.l10n.settingsProvidersSectionTitle,
                              children: [
                                _providersSection(
                                  context,
                                  service,
                                  onDeviceConfig,
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            // The Agents section / Models row / Approval mode all read
                            // from the live service (reconfigure, subagentManager,
                            // activeBaseUrl, …). Gate them on a non-null service
                            // so the no-service case still surfaces theme / keys /
                            // layout / debug logs / onboarding replay below.
                            if (service != null)
                              ..._modelsAndAgentsSections(service, taskModels),
                            const VisualDirectionSection(
                              includeThemeMode: true,
                            ),
                            const SizedBox(height: 16),
                            const ThemePacksSection(),
                            const SizedBox(height: 16),
                            // The DAP/1 hub connection (machine-shared `~/.dap` config,
                            // docs/dap.md §9) — service-independent, so it shows without
                            // an active agent service too.
                            if (!ProductConfigScope.of(
                              context,
                            ).hostOnlyChannels) ...[
                              const DapHubSection(),
                              const SizedBox(height: 16),
                            ],
                            // The GitHub account used for widget publishing (issue #35)
                            // — resolves its store from SessionKeysScope, so it renders
                            // without an active agent service, like DapHubSection. The
                            // env wires "My publications" to the live status polling.
                            GithubAccountSection(env: widget.env),
                            const SizedBox(height: 16),
                            const ChatTextSection(),
                            const SizedBox(height: 16),
                            // Issue #207: chat image previews decode downscaled (600px)
                            // by default; this switch lifts the constraint live.
                            const ImagePreviewsSection(),
                            const SizedBox(height: 16),
                            const TrajectorySettingsSection(),
                            const SizedBox(height: 16),
                            if (widget.layoutStore != null) ...[
                              HomeGridSection(layoutStore: widget.layoutStore!),
                              const SizedBox(height: 16),
                            ],
                            if (service != null) ...[
                              ResetAppsSection(service: service),
                              const SizedBox(height: 16),
                            ],
                            KeysSection(registry: widget.registry),
                            const SizedBox(height: 16),
                            if (service != null)
                              ..._approvalAndToolsSections(service),
                            // Registry-classified CLI-only settings, listed with their
                            // reasons — never a silent absence (issue #288 AC4).
                            // Deliberately OUTSIDE the `service != null` gate: the
                            // listing is registry-driven and static, so a fresh install
                            // with no service yet still shows WHY those settings are
                            // CLI-only.
                            if (!_hideHostOnlyWebSections(context)) ...[
                              const CliOnlySettingsSection(),
                              const SizedBox(height: 16),
                            ],
                            // The product flag gate (gh-2556): a branded
                            // profile without the `onDeviceModels` flag
                            // hides the on-device cache sections — no
                            // feature naming, no engine scans.
                            if (ProductConfigScope.of(
                              context,
                            ).onDeviceModelsEnabled)
                              WebLlmCacheSection(engine: widget.webLlmEngine),
                            ..._onDeviceCacheSections(),
                            const SizedBox(height: 16),
                            if (!_hideHostOnlyWebSections(context)) ...[
                              OnboardingReplaySection(
                                mediaModelsStore: MediaModelsScope.maybeOf(
                                  context,
                                ),
                                lastConnectionStore: widget.lastConnectionStore,
                                registry: widget.registry,
                              ),
                              const SizedBox(height: 16),
                            ],
                            if (widget.sessionManager != null) ...[
                              ArchivedSessionsSection(
                                manager: widget.sessionManager!,
                              ),
                              const SizedBox(height: 16),
                            ],
                            const DebugLogsSection(),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return _settingsGlassUnderlay(
      glass: glass,
      inGlassDialog: inGlassDialog,
      tokens: tokens,
      page: page,
    );
  }

  EdgeInsets _settingsPadding({
    required bool inDialog,
    required bool floatingPlatter,
  }) {
    if (inDialog) return EdgeInsets.zero;
    if (floatingPlatter) return const EdgeInsets.fromLTRB(8, 0, 8, 8);
    return EdgeInsets.zero;
  }

  double _settingsPlatterRadius({
    required bool floatingPlatter,
    required bool inDialog,
  }) {
    if (floatingPlatter && !inDialog) return 18;
    return 0;
  }

  Widget _settingsGlassUnderlay({
    required bool glass,
    required bool inGlassDialog,
    required faui.FaDesignTokens tokens,
    required Widget page,
  }) {
    if (!glass) return page;
    // The wide dialog already has the live app behind it — no underlay.
    if (inGlassDialog) return page;
    // Standalone glass route (pushed opaque route = nothing painted
    // below): a subtle token gradient underlay, local to this page, so
    // the glass platter and header have something real to sample.
    return DecoratedBox(
      key: const ValueKey('settingsGlassUnderlay'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            tokens.background,
            tokens.accentSoft.withValues(alpha: .20),
            tokens.background,
          ],
          stops: const [0, .5, 1],
        ),
      ),
      child: page,
    );
  }

  Widget _buildCategorized(
    BuildContext context,
    AgentService? service,
    TaskModelsStore? taskModels,
    OnDeviceConfigStore? onDeviceConfig,
  ) {
    final tokens = faui.FaDesignTokens.of(context);
    final category = _effectiveCategory;
    final duoRailWidth = faui.FaDuoControlRail.widthOf(context);
    final backButton = _settingsBackButton(category);
    final body = _categoryBody(category, service, taskModels, onDeviceConfig);
    final page = _categoryPage(
      header: _categoryHeader(category, duoRailWidth, backButton),
      body: body,
      duoRailWidth: duoRailWidth,
    );
    return widget.embedded
        ? _embeddedCategoryPage(page)
        : _standaloneCategoryPage(tokens, duoRailWidth, page);
  }

  /// The floating Back control: in-page category reset first (drilled
  /// category over the root picker), then the pushed-route back.
  faui.FaIconActionButton _settingsBackButton(SettingsCategory? category) {
    return faui.FaIconActionButton(
      buttonKey: const ValueKey('settingsBackButton'),
      diameter: 36,
      glyphSize: 20,
      glass: true,
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: () {
        if (widget.category == null && category != null) {
          setState(() => _selectedCategory = null);
        } else if (widget.onBack != null) {
          widget.onBack!();
        } else {
          Navigator.of(context).maybePop();
        }
      },
      child: const faui.FaIcon(faui.FaSemanticIcon.back),
    );
  }

  /// The category picker at the root, the drilled category's scroll
  /// otherwise.
  Widget _categoryBody(
    SettingsCategory? category,
    AgentService? service,
    TaskModelsStore? taskModels,
    OnDeviceConfigStore? onDeviceConfig,
  ) {
    return category == null
        ? SettingsCategoryPanel(
            selected: null,
            showHeader: false,
            topPadding: MessengerFloatingPageScaffold.bodyTop,
            onSelected: _selectCategory,
          )
        : _categoryScroll(category, service, taskModels, onDeviceConfig);
  }

  /// The floating header: root title or the drilled category's label.
  Widget _categoryHeader(
    SettingsCategory? category,
    double duoRailWidth,
    faui.FaIconActionButton backButton,
  ) {
    return MessengerFloatingPageHeader(
      key: const ValueKey('settingsCategoryHeader'),
      title: category?.localizedLabel(context) ?? context.l10n.settingsTitle,
      icon: Icons.settings_outlined,
      trafficLightClearance:
          !widget.embedded && !faui.FaDialogScope.of(context),
      leading: _categoryHeaderLeading(duoRailWidth, backButton),
      actions: _categoryHeaderActions(duoRailWidth, backButton),
    );
  }

  /// The Back control leads on desktop and root surfaces; the Duo rail
  /// lane replaces it.
  faui.FaIconActionButton? _categoryHeaderLeading(
    double duoRailWidth,
    faui.FaIconActionButton backButton,
  ) {
    return duoRailWidth == 0 && (!widget.embedded || widget.onBack != null)
        ? backButton
        : null;
  }

  /// With the Duo rail, the Back control rides the header actions instead
  /// of the leading slot.
  List<Widget> _categoryHeaderActions(
    double duoRailWidth,
    faui.FaIconActionButton backButton,
  ) {
    return [
      if (duoRailWidth > 0 && (!widget.embedded || widget.onBack != null))
        backButton,
    ];
  }

  /// The floating-page platter for the category root and its drilled
  /// category.
  Widget _categoryPage({
    required Widget header,
    required Widget body,
    required double duoRailWidth,
  }) {
    return MessengerFloatingPageScaffold(
      header: header,
      body: Padding(
        // Only the embedded wide shell owns a PERSISTENT Duo rail lane —
        // the shell's own chrome fills it top to bottom. A narrow (pushed)
        // Duo settings route has just the floating Back control inside the
        // header, so insetting the body lane a second time capped the
        // content column ~84px short of the free right edge. The header
        // still owns the rail zone; body rows scroll under its glass.
        padding: EdgeInsets.only(right: widget.embedded ? duoRailWidth : 0),
        child: SizedBox.expand(
          key: const ValueKey('settingsBodyContentLane'),
          child: body,
        ),
      ),
    );
  }

  /// The embedded wide-shell surface: a transparent Material over the
  /// shell's own wallpaper stack.
  Widget _embeddedCategoryPage(Widget page) {
    return Material(
      type: MaterialType.transparency,
      child: Stack(
        fit: StackFit.expand,
        children: [
          const Positioned.fill(child: FahWallpaper()),
          KeyedSubtree(
            key: const ValueKey('settingsCategoryContent'),
            child: page,
          ),
        ],
      ),
    );
  }

  /// The standalone route: wallpaper under the scaffold, the SafeArea
  /// matching a standalone Local chat route.
  Widget _standaloneCategoryPage(
    faui.FaDesignTokens tokens,
    double duoRailWidth,
    Widget page,
  ) {
    return Scaffold(
      key: const ValueKey('settingsCategoryContent'),
      backgroundColor: tokens.background,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Match a standalone Local chat route: the short glass controls
          // sample real wallpaper, not an opaque header slab.
          const Positioned.fill(child: FahWallpaper()),
          // The floating header owns the full-width Duo rail and the body
          // reserves that lane once; a SafeArea here would inset it twice.
          SafeArea(right: duoRailWidth == 0, child: page),
        ],
      ),
    );
  }

  void _selectCategory(SettingsCategory category) {
    setState(() => _selectedCategory = category);
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
  }

  Widget _categoryScroll(
    SettingsCategory category,
    AgentService? service,
    TaskModelsStore? taskModels,
    OnDeviceConfigStore? onDeviceConfig,
  ) {
    final query = MediaQuery.of(context);
    return MediaQuery(
      // Material's scrollbar painter insets the thumb by MediaQuery
      // padding.right. The Duo body lane is ALREADY bounded by that rail
      // inset (settingsBodyContentLane); letting the painter read it again
      // detached a fat thumb ~84px into the cards. Scope the padding out
      // for the scrollbar+viewport only — rows and cards keep their own
      // fixed padding, and desktop (padding.right == 0) is untouched.
      data: query.copyWith(padding: query.padding.copyWith(right: 0)),
      child: Scrollbar(
        key: const ValueKey('settingsScrollbar'),
        controller: _scrollController,
        thumbVisibility: widget.embedded,
        thickness: 5,
        radius: const Radius.circular(8),
        child: SingleChildScrollView(
          controller: _scrollController,
          padding: const EdgeInsets.fromLTRB(
            20,
            MessengerFloatingPageScaffold.bodyTop,
            24,
            32,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _categorySections(
              category,
              service,
              taskModels,
              onDeviceConfig,
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _categorySections(
    SettingsCategory category,
    AgentService? service,
    TaskModelsStore? taskModels,
    OnDeviceConfigStore? onDeviceConfig,
  ) {
    const gap = SizedBox(height: 16);
    return switch (category) {
      SettingsCategory.providersModels => [
        ...noServiceHint(context, service),
        SettingsGroup(
          label: context.l10n.settingsProvidersSectionTitle,
          children: [_providersSection(context, service, onDeviceConfig)],
        ),
        if (service != null) ...[
          gap,
          ModelsSettingsPage(
            service: service,
            registry: widget.registry,
            lastConnectionStore: widget.lastConnectionStore,
            modelsFetcher: widget.modelsFetcher,
            taskModelsStore: taskModels,
            webLlmEngine: widget.webLlmEngine,
            transformersJsEngine: widget.transformersJsEngine,
            contentOnly: true,
          ),
        ],
        gap,
        // The product flag gate (gh-2556): see the full-settings page —
        // branded profiles without the flag hide the on-device sections.
        if (ProductConfigScope.of(context).onDeviceModelsEnabled)
          WebLlmCacheSection(engine: widget.webLlmEngine),
        if (transformersJsProviderSupported &&
            ProductConfigScope.of(context).onDeviceModelsEnabled) ...[
          gap,
          TransformersJsCacheSection(engine: widget.transformersJsEngine),
        ],
      ],
      SettingsCategory.uiTheme => [
        const VisualDirectionSection(includeThemeMode: true),
        gap,
        const ThemePacksSection(),
        gap,
        const ChatTextSection(),
        gap,
        const ImagePreviewsSection(),
        gap,
        const TrajectorySettingsSection(),
        if (widget.layoutStore != null) ...[
          gap,
          HomeGridSection(layoutStore: widget.layoutStore!),
        ],
      ],
      SettingsCategory.accountsSecrets => [
        if (!ProductConfigScope.of(context).hostOnlyChannels) ...[
          const DapHubSection(),
          gap,
        ],
        GithubAccountSection(env: widget.env),
        gap,
        KeysSection(registry: widget.registry),
      ],
      SettingsCategory.skillsTools => [
        if (service != null) ...[
          if (skillsConsentSurfacesVisible) ...[
            SkillsAccessSection(service: service),
            gap,
          ],
          SkillsTogglesSection(service: service),
          gap,
          ToolsAvailabilitySection(service: service),
          gap,
          RedactionSection(service: service),
        ],
        if (mobilePlatformSupported && mobileFlavor == 'god') ...[
          if (service != null) gap,
          const MobileAutomationSection(),
        ],
      ],
      SettingsCategory.agentConfig => [
        if (service != null) ...[
          ApprovalModeSelector(service: service),
          gap,
          if (service.subagentManager case final manager?) ...[
            SettingsGroup(
              label: 'Agents', // l10n:ignore
              children: [
                faui.AgentsSection(
                  manager: manager,
                  mainDescription:
                      '${service.agentModelId} · '
                      '${service.messages.length} messages',
                  observe: service.observeSubagent,
                  send: service.sendToSubagent,
                ),
              ],
            ),
            gap,
          ],
          CompactionSection(
            projectDir: service.env.sessionCwd,
            docsUrl: Uri.parse(
              'https://github.com/IstiN/flutter_agent_harness/tree/'
              'main/docs',
            ),
          ),
          gap,
          // The owner context-window cap (gh-2479): the SAME
          // `agent.contextWindowCap` the CLI's context-cap flow writes;
          // edits re-cap the live session through the service seam.
          ContextWindowCapSection(
            service: service,
            projectDir: service.env.sessionCwd,
          ),
          gap,
        ],
        if (!_hideHostOnlyWebSections(context)) const CliOnlySettingsSection(),
      ],
      SettingsCategory.others => [
        if (widget.sessionManager != null) ...[
          ArchivedSessionsSection(manager: widget.sessionManager!),
          gap,
        ],
        if (widget.env != null)
          StoreGetBanner(
            env: widget.env!,
            showOnPlatform:
                kIsWeb || defaultTargetPlatform == TargetPlatform.macOS,
          ),
        if (widget.env != null) gap,
        if (service != null) ...[ResetAppsSection(service: service), gap],
        if (!_hideHostOnlyWebSections(context)) ...[
          OnboardingReplaySection(
            mediaModelsStore: MediaModelsScope.maybeOf(context),
            lastConnectionStore: widget.lastConnectionStore,
            registry: widget.registry,
          ),
          gap,
        ],
        const DebugLogsSection(),
      ],
    };
  }

  /// Internal: shared across the settings facade files.
  /// The shared fallback for connect flows when the host passed no
  /// last-connection store: an in-memory one keeps the flow shape without
  /// persisting anything.
  LastConnectionStore fallbackConnectionStore() =>
      widget.lastConnectionStore ?? LastConnectionStore.inMemory();

  /// Re-authentication dispatch for SSO-backed providers in the editor
  /// (issue #702: extracted from build for direct tests):
  /// AIIN entries re-run the AIIN sign-in flow in re-auth mode; Copilot
  /// entries re-auth through the GitHub device-code flow (the same sheet
  /// the connect uses; signing into the same account refreshes the
  /// entry's key and keeps its model); CodeMie entries re-run their SSO
  /// flow (the cookie key expires and cannot be refreshed by re-typing).
  Future<bool> _reauthenticateProvider(
    BuildContext context,
    AgentService? service,
    CustomProvider provider,
  ) async {
    final registry = widget.registry;
    if (registry == null) return false;
    if (isAiinBaseUrl(provider.baseUrl)) {
      return reauthenticateAiin(context, registry, service, provider);
    }
    return reauthenticateOther(context, registry, service, provider);
  }

  /// The providers block with every sign-in/connect wiring (issue #702:
  /// extracted from build; the flows themselves live in their services).
  Widget _providersSection(
    BuildContext context,
    AgentService? service,
    OnDeviceConfigStore? onDeviceConfig,
  ) {
    return ProvidersSection(
      registry: widget.registry,
      // The host-only catalog (gh-2391 addendum 4) never advertises the
      // third-party catalog; the host cabinet is the only sign-in path.
      showAddProvider: !ProductConfigScope.of(context).hostOnlyProviderCatalog,
      // Addendum 5: the section lists ONLY the host row.
      restrictToProviderId:
          ProductConfigScope.of(context).hostOnlyProviderCatalog
          ? 'host'
          : null,
      modelsFetcher: widget.modelsFetcher,
      // Quota meters + pull-to-refresh (issue #823 AC6).
      quotas: QuotaStore.instance.service,
      showTitle: false,
      openRouterOAuthCallbackUrl:
          OpenRouterOAuthCoordinator.instance.platformCallbackUrl,
      openRouterOAuthCapture: OpenRouterOAuthCoordinator.instance.capture,
      onCodeMieSso: () => runConnectFlow(
        (registry) => runCodemieSsoFlow(
          context: context,
          registry: registry,
          service: service,
          lastConnectionStore: fallbackConnectionStore(),
        ),
      ),
      onChatGptOAuth: () => runConnectFlow(
        (registry) => runChatGptOAuthFlow(
          context: context,
          registry: registry,
          service: service,
          lastConnectionStore: fallbackConnectionStore(),
        ),
      ),
      onAiinConnect: () => runConnectFlow(
        (registry) => runAiinConnectFlow(
          context: context,
          registry: registry,
          service: service,
          lastConnectionStore: fallbackConnectionStore(),
        ),
      ),
      onCopilotConnect: () => runConnectFlow(
        (registry) => runCopilotConnectFlow(
          context: context,
          registry: registry,
          service: service,
          lastConnectionStore: fallbackConnectionStore(),
        ),
      ),
      onProviderReauthenticate: (ctx, provider) =>
          _reauthenticateProvider(ctx, service, provider),
      onDeviceProviders: buildOnDeviceProviderRoutes(
        context,
        registry: widget.registry,
        configStore: onDeviceConfig,
        onApply: (config) async {
          await service?.reconfigure(config);
          await widget.lastConnectionStore?.saveFromConfig(config);
        },
        webLlmEngine: widget.webLlmEngine,
        transformersJsEngine: widget.transformersJsEngine,
      ),
      // On-device rows appear only for engines the user has configured
      // before; the rest are discovered via Add provider (the routes
      // above feed the picker's tiles).
      onDeviceRowVisible: onDeviceConfig?.isConfigured,
      onDeviceConnected: (config) async {
        final agentConfig = agentConfigFrom(config);
        const onDeviceKinds = {webLlmProviderKind, transformersJsProviderKind};
        if (onDeviceKinds.contains(agentConfig.providerKind)) {
          await onDeviceConfig?.markConfigured(agentConfig.providerKind);
        }
        await service?.reconfigure(agentConfig);
        await widget.lastConnectionStore?.saveFromConfig(agentConfig);
      },
    );
  }

  /// Model management and the live subagent tree (issue #702: extracted
  /// from build). Everything model-related (presets, chat model, task
  /// roles, the provider queue, media slots) lives on the dedicated
  /// Models page — the top level stays provider-focused.
  List<Widget> _modelsAndAgentsSections(
    AgentService service,
    TaskModelsStore? taskModels,
  ) {
    return [
      SettingsGroup(
        children: [
          ModelsRow(
            onTap: () {
              // pushFaPage: a centered dialog on wide canvases
              // (desktop/tablet), a full-screen page on the phone.
              unawaited(
                faui.pushFaPage<void>(
                  context,
                  ModelsSettingsPage(
                    service: service,
                    registry: widget.registry,
                    lastConnectionStore: widget.lastConnectionStore,
                    modelsFetcher: widget.modelsFetcher,
                    taskModelsStore: taskModels,
                    webLlmEngine: widget.webLlmEngine,
                    transformersJsEngine: widget.transformersJsEngine,
                  ),
                  allowDuoDialog: true,
                ),
              );
            },
          ),
        ],
      ),
      const SizedBox(height: 16),
      // The live subagent tree (CLI `/agents` panel parity):
      // main + retained children with observe/send.
      if (service.subagentManager case final manager?) ...[
        SettingsGroup(
          label: 'Agents', // l10n:ignore
          children: [
            faui.AgentsSection(
              manager: manager,
              mainDescription:
                  '${service.agentModelId} · '
                  '${service.messages.length} messages',
              observe: service.observeSubagent,
              send: service.sendToSubagent,
            ),
          ],
        ),
        const SizedBox(height: 16),
      ],
    ];
  }

  /// The service-gated control sections (issue #702: extracted from
  /// build): approval mode, skills consent, capability-gated tools, and
  /// the compaction engine picker. The provider queue editor lives on the
  /// Models page (issue #693).
  List<Widget> _approvalAndToolsSections(AgentService service) {
    return [
      ApprovalModeSelector(service: service),
      const SizedBox(height: 16),
      // Third-party skills consent — the roots don't exist on
      // mobile, so the section hides there entirely.
      if (skillsConsentSurfacesVisible) ...[
        SkillsAccessSection(service: service),
        const SizedBox(height: 16),
      ],
      // Per-skill toggles (issue #1151): the package builtins are embedded
      // data on every host — the rows render wherever the settings screen
      // does, no consent-style platform gating.
      SkillsTogglesSection(service: service),
      const SizedBox(height: 16),
      // Capability-gated tools (issue #19): live toggles, every
      // platform — the tool set exists everywhere.
      ToolsAvailabilitySection(service: service),
      const SizedBox(height: 16),
      // Secret redaction (issue #1078 AC4/E3): the live pipeline toggle.
      RedactionSection(service: service),
      const SizedBox(height: 16),
      // Compaction engine picker (issue #287): structured (2.0)
      // is the default; classic stays the in-settings rollback.
      // Resolves/writes the same config layers the per-compaction
      // loader in AgentService reads, so a flip applies at the
      // next compaction without a restart.
      CompactionSection(
        projectDir: service.env.sessionCwd,
        docsUrl: Uri.parse(
          'https://github.com/IstiN/flutter_agent_harness/tree/'
          'main/docs',
        ),
      ),
      const SizedBox(height: 16),
    ];
  }

  /// On-device engine cache sections (issue #702: extracted from build).
  /// The transformers.js section is web-only (its provider is).
  List<Widget> _onDeviceCacheSections() {
    return [
      // The transformers.js section is web-only (its provider is) —
      // and the product flag gate (gh-2556) hides it in branded
      // profiles without the `onDeviceModels` flag. Device automation
      // below is NOT on-device models and stays flag-independent.
      if (transformersJsProviderSupported &&
          ProductConfigScope.of(context).onDeviceModelsEnabled) ...[
        const SizedBox(height: 24),
        TransformersJsCacheSection(engine: widget.transformersJsEngine),
      ],
      // Device automation (issue #622): the consent surface exists
      // only in the god flavor on Android — store builds never
      // show it.
      if (mobilePlatformSupported && mobileFlavor == 'god') ...[
        const MobileAutomationSection(),
        const SizedBox(height: 16),
      ],
    ];
  }
}
