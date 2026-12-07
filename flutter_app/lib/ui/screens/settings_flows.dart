// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// The settings connect/re-auth flow helpers (gh-1848 tier-3): a library
// imported by `settings.dart` (gh-1232 god-file ceiling — the sweep's
// extractions live here so the host file stays under the loc gate).
// Extension members resolve via the facade's import, so the
// callers in `settings.dart` are unchanged.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa_ui/fa_ui.dart' as faui;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/aiin_connect_flow.dart';
import 'package:fa/services/copilot_connect_flow.dart';
import 'package:fa/services/codemie_sso_flow.dart';
import 'package:fa/services/openrouter_oauth_links_stub.dart'
    if (dart.library.html) 'package:fa/services/openrouter_oauth_links_web.dart';
import 'package:fa/ui/widgets/provider_selection_list.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/quota_store.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/settings_tiles.dart';
import 'package:fa/transformers_js/transformers_js_types.dart';
import 'package:fa/ui/screens/provider_editor_page.dart';
import 'package:fa/webllm/webllm_types.dart';

import 'settings_home_sections.dart';
import 'settings_web_llm.dart';
import 'settings.dart';

/// Internal: shared across the settings facade files.
/// Connect/re-auth/reset flow helpers of [SettingsScreenState].
extension SettingsFlowHelpers on SettingsScreenState {
  /// Internal: shared across the settings facade files.
  /// The non-AIIN re-auth dispatch (gh-1848 tier-3 split): the Copilot
  /// connect flow for Copilot base URLs, the Codemie SSO flow otherwise.
  Future<bool> reauthenticateOther(
    BuildContext context,
    ProviderRegistry registry,
    AgentService? service,
    CustomProvider provider,
  ) {
    if (isCopilotBaseUrl(provider.baseUrl)) {
      return runCopilotConnectFlow(
        context: context,
        registry: registry,
        service: service,
        lastConnectionStore: fallbackConnectionStore(),
      );
    }
    return runCodemieSsoFlow(
      context: context,
      registry: registry,
      service: service,
      lastConnectionStore: fallbackConnectionStore(),
      orgUrl: codeMieOrgUrl(provider.baseUrl),
    );
  }

  /// Internal: shared across the settings facade files.
  /// AIIN entries re-run the AIIN sign-in flow in re-auth mode
  /// (gh-1848 split).
  Future<bool> reauthenticateAiin(
    BuildContext context,
    ProviderRegistry registry,
    AgentService? service,
    CustomProvider provider,
  ) {
    return runAiinConnectFlow(
      context: context,
      registry: registry,
      service: service,
      lastConnectionStore: fallbackConnectionStore(),
      reauthenticateFor: provider,
    );
  }

  /// Internal: shared across the settings facade files.
  /// Runs one connect flow after a registry guard — the shared shape of
  /// the section's connect callbacks: a null registry renders the
  /// section but the flows do nothing (gh-1848 split).
  Future<void> runConnectFlow(
    Future<void> Function(ProviderRegistry registry) run,
  ) async {
    final registry = widget.registry;
    if (registry == null) return;
    await run(registry);
  }
}

/// Internal: shared across the settings facade files.
/// Build/connect/re-auth-flow helpers of the provider-connection form
/// (`AgentSettingsFormState`, gh-1848 tier-4): a helper extracted from
/// `settings.dart` (gh-1232 god-file ceiling — the sweep's extractions
/// live here so the host file stays under the loc gate). Extension
/// members resolve via the facade's import, so the callers in
/// `settings.dart` are unchanged.
extension SettingsFormFlowHelpers on AgentSettingsFormState {
  // ─── build (gh-1848 tier-4) ──────────────────────────────────────────────

  /// Internal: shared across the settings facade files.
  /// The CORS note of the current selection; custom providers share the
  /// custom preset's note.
  String? corsNoteFor(Object selection) => switch (selection) {
    ProviderPreset preset => preset.corsNote(context),
    _ => ProviderPreset.custom.corsNote(context),
  };

  /// Custom providers may run keyless (local servers); see connect.
  bool get _keyIsOptional =>
      selection is CustomProvider || selection == ProviderPreset.custom;

  /// Internal: shared across the settings facade files.
  /// The provider-first flow header: the picker (visible unless a
  /// provider was forced — the on-device settings route locks to its
  /// engine: no provider list, no change-provider detour) and the
  /// change-provider link once a provider is picked.
  List<Widget> buildProviderHeader() => [
    if (widget.initialProvider == null)
      ProviderSelectionList(
        selected: selection,
        onSelect: (value) => selectProvider(value),
        onAdd: addProvider,
        registry: registry,
        onEdit: (provider) => editProvider(provider),
        isWeb: isWeb,
      ),
    if (!showProviderListOnly && widget.initialProvider == null) ...[
      const SizedBox(height: 12),
      _buildChangeProviderLink(),
      const SizedBox(height: 4),
    ],
  ];

  /// "Back to providers" link.
  Widget _buildChangeProviderLink() => Align(
    alignment: Alignment.centerLeft,
    child: faui.FaButton(
      label: 'Change provider', // l10n:ignore — see above
      icon: Icons.arrow_back,
      variant: faui.FaButtonVariant.ghost,
      onPressed: () => formSetState(() => showProviderListOnly = true),
    ),
  );

  /// Internal: shared across the settings facade files.
  /// The fields section of the picked provider kind: the on-device
  /// engines have dedicated pickers, the rest share the key/model/URL
  /// form.
  Widget buildProviderConfigFields(
    ThemeData theme,
    Object selection,
    String? corsNote,
  ) {
    if (isOnDevice) return buildWebLlmFields(theme);
    if (isTransformersJs) return buildTransformersJsFields(theme);
    return _buildStandardFields(theme, selection, corsNote);
  }

  /// The hosted/custom form: API key, model id, vision, base URL, the
  /// key-storage note, and the info notes (CORS, stale model).
  Widget _buildStandardFields(
    ThemeData theme,
    Object selection,
    String? corsNote,
  ) => Column(
    children: [
      _buildApiKeyField(),
      if (selection == ProviderPreset.openrouter) ...[
        const SizedBox(height: 12),
        _buildOpenRouterButton(),
      ],
      const SizedBox(height: 12),
      _buildModelIdField(),
      _buildVisionCheckbox(),
      const SizedBox(height: 12),
      _buildBaseUrlField(),
      const SizedBox(height: 16),
      _buildKeyNoteRow(theme, selection),
    ],
  );

  Widget _buildApiKeyField() {
    final keyOptional = _keyIsOptional;
    return faui.FaTextField(
      controller: keyController,
      dense: true,
      obscureText: true,
      hintText: keyOptional
          ? context.l10n.settingsApiKeyOptionalLabel
          : context.l10n.settingsApiKeyLabel,
      helperText: keyOptional ? context.l10n.settingsApiKeyLocalHelper : null,
      autocorrect: false,
      enableSuggestions: false,
    );
  }

  Widget _buildOpenRouterButton() => faui.OpenRouterOAuthButton(
    callbackUrl: oauthCallbackUrl,
    onCapture: captureOAuthCallback,
    onStoreVerifier: storeOpenRouterOAuthVerifier,
    onSuccess: (key) {
      keyController.text = key;
      final keyName = faui.hostedProviderKeyName(ProviderPreset.openrouter);
      if (keyName != null) {
        widget.keysStore?.set(keyName, key);
      }
    },
  );

  Widget _buildModelIdField() => ModelIdAutocompleteField(
    controller: modelController,
    focusNode: modelFocusNode,
    models: models.models,
    loading: models.loading,
    fromBundledCatalog: models.fromBundledCatalog,
    emptyReason: models.emptyReason,
    provenanceNote: models.fetchProvenance,
  );

  Widget _buildVisionCheckbox() => SettingsSwitchRow(
    value: vision,
    onChanged: (value) => formSetState(() {
      vision = value;
      visionOverridden = true;
    }),
    title: Text(context.l10n.settingsVisionLabel),
  );

  Widget _buildBaseUrlField() => faui.FaTextField(
    controller: urlController,
    dense: true,
    enabled: hasEditableBaseUrl,
    hintText: context.l10n.settingsBaseUrlLabel,
    helperText: hasEditableBaseUrl ? context.l10n.settingsBaseUrlHelper : null,
  );

  Widget _buildKeyNoteRow(ThemeData theme, Object selection) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(
        Icons.lock_outline,
        size: 16,
        color: faui.FaDesignTokens.of(context).accent,
      ),
      const SizedBox(width: 8),
      Expanded(
        child: Text(
          selection is CustomProvider
              ? settingsKeyNoteCustomFor(context.l10n)
              : settingsKeyNoteHostedFor(context.l10n),
          style: theme.textTheme.bodySmall,
        ),
      ),
    ],
  );

  /// Internal: shared across the settings facade files.
  List<Widget> buildConfigNotes(ThemeData theme, String? corsNote) => [
    if (corsNote != null) _infoNote(theme, corsNote),
    if (staleModelNote != null) _infoNote(theme, staleModelNote!),
  ];

  Widget _infoNote(ThemeData theme, String text) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Icon(
        Icons.info_outline,
        size: 16,
        color: faui.FaDesignTokens.of(context).info,
      ),
      const SizedBox(width: 8),
      Expanded(child: Text(text, style: theme.textTheme.bodySmall)),
    ],
  );

  /// Internal: shared across the settings facade files.
  Widget buildErrorText(ThemeData theme) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Text(
      error!,
      style: TextStyle(color: faui.FaDesignTokens.of(context).danger),
    ),
  );

  /// Internal: shared across the settings facade files.
  Widget buildConnectButton(ThemeData theme) => faui.FaButton(
    label: _connectButtonLabel(),
    busy: loading,
    expanded: true,
    onPressed: loading ? null : connect,
  );

  String _connectButtonLabel() => loading
      ? context.l10n.settingsLoadingModel
      : widget.connectLabel ?? context.l10n.settingsStartChat;

  // ─── _applyLastConnection (gh-1848 tier-4) ───────────────────────────────

  /// Internal: shared across the settings facade files.
  /// WebLLM record: Web-only; a record written on web must not resurrect
  /// the row on host platforms where the picker hides it.
  void applyWebLlmLastConnection(LastConnection connection) {
    if (!webLlmProviderVisible(isWeb: isWeb)) return;
    final preset = findWebLlmPreset(
      connection.webllmPresetId ?? connection.modelId,
    );
    if (preset == null) return;
    selection = ProviderPreset.webllm;
    webllmModel = preset;
    unawaited(verifyWebLlmCache(preset));
  }

  /// Internal: shared across the settings facade files.
  /// transformers.js record: web-only, like the picker entry.
  void applyTransformersJsLastConnection(LastConnection connection) {
    if (!transformersJsProviderVisible(isWeb: isWeb)) return;
    final preset = findTransformersJsPreset(
      connection.transformersJsPresetId ?? connection.modelId,
    );
    if (preset == null) return;
    selection = ProviderPreset.transformersJs;
    transformersJsModel = preset;
    unawaited(verifyTransformersJsCache(preset));
  }

  /// Internal: shared across the settings facade files.
  /// Hosted/custom record: re-select the saved custom provider with the
  /// same endpoint+model when there is one, else fall back to the preset
  /// for the base URL and prefill model/key from it.
  void applyHostedLastConnection(LastConnection connection) {
    final baseUrl = connection.baseUrl;
    if (baseUrl == null || baseUrl.isEmpty) return;
    for (final provider in registry.providers) {
      if (provider.baseUrl == baseUrl &&
          provider.modelId == connection.modelId) {
        // Use applyCustomProvider so the key is loaded from the registry
        // (keychain on iOS/macOS, session memory otherwise).
        applyCustomProvider(provider);
        return;
      }
    }
    final preset = ProviderPreset.fromBaseUrl(baseUrl);
    selection = preset;
    urlController.text = baseUrl;
    modelController.text = connection.modelId.isNotEmpty
        ? connection.modelId
        : presetDefaultModel(preset);
    lastDefaultModel = modelController.text;
    keyController.text = prefillKeyForPreset(preset);
  }

  // ─── connect (gh-1848 tier-4) ───────────────────────────────────────────

  /// Internal: shared across the settings facade files.
  /// The hosted connect: validate the form, flip into the loading state,
  /// hand the config to onConnect; analytics + the session key remember
  /// ride the success path, failures surface in [SettingsScreenState.error].
  Future<void> connectHosted() async {
    final key = keyController.text.trim();
    final model = modelController.text.trim();
    final baseUrl = urlController.text.trim();
    final errorText = _hostedValidationError(
      key: key,
      model: model,
      baseUrl: baseUrl,
    );
    if (errorText != null) {
      formSetState(() => error = errorText);
      return;
    }
    formSetState(() {
      loading = true;
      error = null;
    });
    try {
      await _connectHostedWith(key: key, model: model, baseUrl: baseUrl);
    } catch (e) {
      _showHostedConnectFailure(e);
    } finally {
      if (mounted) formSetState(() => loading = false);
    }
  }

  /// Custom providers may point at keyless local servers (llama.cpp,
  /// Ollama, LM Studio), so the key is optional for them; the hosted
  /// presets (OpenRouter, Ollama Cloud) keep requiring one.
  String? _hostedValidationError({
    required String key,
    required String model,
    required String baseUrl,
  }) {
    if (!_keyIsOptional && key.isEmpty) {
      return context.l10n.settingsApiKeyRequired;
    }
    if (model.isEmpty) return context.l10n.settingsModelIdRequired;
    if (baseUrl.isEmpty) return context.l10n.settingsBaseUrlRequired;
    return null;
  }

  Future<void> _connectHostedWith({
    required String key,
    required String model,
    required String baseUrl,
  }) async {
    AppAnalytics.instance.modelPickedFromSuggestions(
      fromSuggestions: models.models.contains(model),
    );
    await widget.onConnect(
      AgentConfig(
        providerKind: 'openai-completions',
        modelId: model,
        baseUrl: baseUrl,
        apiKey: key,
        // Endpoint-reported limits (the /models quick-select fetch) win
        // over the catalog, the pinned fallback last (gh-1077 AC3).
        contextWindow:
            models.contextWindows[model] ??
            resolveAppContextWindow(providerKind: 'openai-completions'),
        maxTokens: models.maxTokens[model] ?? fallbackMaxTokens,
        supportsImages: vision,
      ),
    );
    _onHostedConnectSuccess(key);
  }

  /// Connected: keep the key for this session so reopening settings (or
  /// re-picking the provider) prefills it. Never persisted.
  void _onHostedConnectSuccess(String key) {
    AppAnalytics.instance.connectResult(
      success: true,
      providerKind: 'openai-completions',
      isCustomProvider: this.selection is CustomProvider,
      isOnDevice: false,
    );
    final selection = this.selection;
    if (selection is CustomProvider) {
      registry.rememberKey(selection.id, key);
    }
  }

  void _showHostedConnectFailure(Object e) {
    AppAnalytics.instance.connectResult(
      success: false,
      providerKind: 'openai-completions',
      isCustomProvider: selection is CustomProvider,
      isOnDevice: false,
    );
    if (mounted) formSetState(() => error = e.toString());
  }
}

/// Internal: shared across the settings facade files.
/// Category-content helpers of [SettingsScreenState] (gh-2479 split:
/// settings.dart sits at the repo's 2800-line god-file ceiling — these
/// moved out of the class body into the library's extension, same
/// members, same callers).
extension SettingsCategoryHelpers on SettingsScreenState {
  /// Internal: shared across the settings facade files.
  /// The connect-a-provider CTA shown only when there is no active
  /// service AND no saved provider to fall back on — if the user already
  /// configured one (just hasn't applied it yet) the hint is noise.
  /// ProvidersSection below carries its own Add-provider row.
  List<Widget> noServiceHint(BuildContext context, AgentService? service) {
    final registry = widget.registry;
    if (service != null) return const [];
    if (registry != null && registry.providers.isNotEmpty) return const [];
    return [
      NoServiceSettings(onAddProvider: () => _addProviderFromCta(context)),
      const SizedBox(height: 16),
    ];
  }

  /// The add-provider flow behind the no-service CTA: opens the editor,
  /// saves the provider, remembers a non-empty key, and reports to
  /// analytics (issue #702: extracted from build for direct tests).
  Future<void> _addProviderFromCta(BuildContext context) async {
    final registry = widget.registry;
    if (registry == null) return;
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
      // gh-1378 AC3: the manual add probes the endpoint immediately.
      QuotaStore.instance.confirmEndpoint(provider.baseUrl);
    }
    AppAnalytics.instance.providerSaved('add');
  }
}
