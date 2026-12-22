// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import 'package:fa_ui/src/providers/add_provider_picker.dart';
import 'package:fa_ui/src/providers/connection.dart' show FaChatModelConfig;
import 'package:fa_ui/src/providers/default_chat_model.dart'
    show FaOnDeviceRoute;
import 'package:fa_ui/src/providers/provider_preset.dart';
import 'package:fa_ui/src/providers/voice_presets.dart';
import 'package:fa_ui/src/stores/media_models_store.dart';
import 'package:fa_ui/src/stores/provider_registry.dart';
import 'package:fa_ui/src/stores/session_keys_store.dart';
import 'package:fa_ui/src/stores/task_models_store.dart';
import 'package:fa_ui/src/utils/page_presentation.dart';
import 'package:fa_ui/src/strings/fa_ui_strings.dart';
import 'package:fa_ui/src/widgets/fa_route_header.dart';
import 'package:fa_ui/src/widgets/model_list_picker.dart';

/// The outcome of the media slot flow ([MediaSlotProviderPickerPage] →
/// [MediaSlotModelPage]): either a [override] to save or [cleared] (remove
/// the slot's override, restoring the fallback).
final class MediaSlotEditorResult {
  const MediaSlotEditorResult.save(this.override) : cleared = false;

  const MediaSlotEditorResult.clear() : cleared = true, override = null;

  /// True when the user chose the main connection (clearing the override).
  final bool cleared;

  /// The override to persist (null when [cleared]).
  final MediaSlotOverride? override;
}

/// Step (a) of the media slot flow: pick a provider — "Same as main
/// connection" (the explicit gh-1844 opt-in, saved as an override), a
/// hosted [ProviderPreset], or a saved
/// [CustomProvider] (check icon on the one backing [initial]) — or add a
/// new one. Endpoint providers continue to [MediaSlotModelPage]; a non-null
/// result from it pops the picker with the same result, so the settings
/// section's one push handles the whole flow.
/// The AIN-only catalog restriction scope (gh-2391 review r3): a
/// host-only branded build wraps its shell ONCE and every
/// [MediaSlotProviderPickerPage] resolves the restriction itself — no
/// construction site can forget it. The page's explicit
/// `restrictToProviderId` argument still wins (tests, previews).
class MediaSlotPickerCatalogScope extends InheritedWidget {
  const MediaSlotPickerCatalogScope({
    super.key,
    required this.restrictToProviderId,
    required super.child,
  });

  /// The only registry row id pickers may list, or null for the full
  /// stock catalog.
  final String? restrictToProviderId;

  /// The effective restriction at [context]; null when unrestricted.
  static String? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<MediaSlotPickerCatalogScope>()
      ?.restrictToProviderId;

  @override
  bool updateShouldNotify(MediaSlotPickerCatalogScope oldWidget) =>
      oldWidget.restrictToProviderId != restrictToProviderId;
}

class MediaSlotProviderPickerPage extends StatelessWidget {
  const MediaSlotProviderPickerPage({
    super.key,
    this.slot,
    required this.title,
    this.initial,
    this.mainBaseUrl = '',
    this.registry,
    this.modelsFetcher,
    this.connectedOnly = false,
    this.allowMainConnection = true,
    this.onDeviceRoutes = const [],
    this.addProviderPage,
    this.restrictToProviderId,
    this.skipSingleProviderStep = false,
    this.initialThinkingLevel,
  });

  /// The media slot being configured ([MediaSlot] name); null for the
  /// generic provider→model flow (agent/task roles): the model page then
  /// skips the slot-specific extras (voice field, capability chips).
  final String? slot;

  /// App bar title (`Edit Image generation`).
  final String title;

  /// The slot's current override (edit mode); `null` means the slot follows
  /// the main connection.
  final MediaSlotOverride? initial;

  /// The main connection's base URL, shown under the "Same as main
  /// connection" row.
  final String mainBaseUrl;

  /// The user-added providers listed in the picker; `null` falls back to a
  /// non-persisting in-memory registry (tests, previews).
  final ProviderRegistry? registry;

  /// `/models` fetch override (tests), forwarded to the model page.
  final ModelsEndpointFetcher? modelsFetcher;

  /// When true (the agent-role flow), hosted presets only appear when their
  /// key actually resolves — the role pickers choose among CONNECTED
  /// providers, not every preset the app knows about. Saved custom providers
  /// always list.
  final bool connectedOnly;

  /// Whether the leading "Same as main connection" row shows. False when
  /// editing the main connection itself (the default-chat-model flow) —
  /// clearing it makes no sense there.
  final bool allowMainConnection;

  /// On-device engine routes (WebLLM/…), rendered as tiles before the
  /// Add provider row (the default-chat flow offers them; role/media
  /// overrides don't).
  final List<FaOnDeviceRoute> onDeviceRoutes;

  /// A host-provided "Add provider" page builder — the preset picker with
  /// the host's SSO/OAuth tiles. When null, the same
  /// [AddProviderPresetPickerPage] is built from this picker's registry
  /// (issue #975: every add-provider entry opens the ONE settings flow).
  final WidgetBuilder? addProviderPage;

  /// The host-only catalog restriction (gh-2391 addendum 5): set to a
  /// provider id and the picker shows ONLY that registry row — no hosted
  /// presets, no on-device routes, no Add-provider row. The branded
  /// build's model/role/slot flows never advertise third parties.
  final String? restrictToProviderId;

  /// When true AND the restricted catalog leaves exactly one provider (the
  /// host-only branded build), skip this provider step entirely and land on
  /// the model list — a single preconfigured provider is not a choice.
  /// Opt-in so the other provider→model flows (media slots, task roles)
  /// keep their provider step unchanged.
  final bool skipSingleProviderStep;

  /// Pre-selected thinking rung for the generic role/default-chat flow
  /// (`minimal|low|medium|high`; null = off).
  final String? initialThinkingLevel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = FaUiStrings.of(context);
    final registry = this.registry ?? ProviderRegistry.inMemory();
    // gh-2391 review r3: the scope is the authoritative source — an
    // unargumented page under a host-only shell restricts itself, so the
    // five forgotten construction sites cannot leak the third-party zoo.
    final restrictToProviderId =
        this.restrictToProviderId ??
        MediaSlotPickerCatalogScope.maybeOf(context);
    debugPrint(
      '[fah][picker] $title: '
      'registry=${registry.providers.length} providers='
      '${registry.providers.map((p) => p.name).toList()} '
      'connectedOnly=$connectedOnly '
      'hadRegistry=${this.registry != null}',
    );
    // The provider backing the current override gets the check icon.
    final initial = this.initial;
    final selected = initial == null
        ? null
        : providerForBaseUrl(initial.baseUrl, registry);
    // gh-2749: a restricted catalog that leaves exactly ONE provider (the
    // host-only branded build) makes this step a no-op — there is nothing
    // to choose, so land straight on the model list instead of showing a
    // single-provider picker. Only the generic role flow (no main-
    // connection row, no media-slot rows) short-circuits like this.
    if (skipSingleProviderStep &&
        restrictToProviderId != null &&
        !allowMainConnection &&
        slot == null) {
      final only = registry.providers
          .where((p) => p.id == restrictToProviderId)
          .toList();
      if (only.length == 1) {
        return MediaSlotModelPage(
          slot: slot,
          provider: only.single,
          registry: registry,
          initialModel: _initialModelFor(only.single),
          initialVoice: _initialVoiceFor(only.single),
          initialThinkingLevel: _initialThinkingLevelFor(only.single),
          modelsFetcher: modelsFetcher,
        );
      }
    }
    return Scaffold(
      appBar: faRouteAppBar(context: context, title: Text(title)),
      body: SafeArea(
        child: ListenableBuilder(
          listenable: Listenable.merge([
            registry,
            if (TaskModelsScope.maybeOf(context) != null)
              TaskModelsScope.maybeOf(context)!,
          ]),
          builder: (context, _) {
            final voiceRouter = slot == MediaSlot.transcription
                ? TaskModelsScope.maybeOf(context)?.overrideFor(TaskRole.voice)
                : null;
            return ListView(
              padding: const EdgeInsets.symmetric(vertical: 8),
              children: [
                if (allowMainConnection)
                  _providerTile(
                    context,
                    theme,
                    label: strings.mediaModelsMainConnection,
                    subtitle: mainBaseUrl.isEmpty
                        ? null
                        : providerHostOf(mainBaseUrl),
                    // gh-1844: for an actual media slot the row is the
                    // explicit per-slot opt-in (checked when the saved
                    // override carries useMainConnection); the generic
                    // role flow (slot == null) has no opt-in — the row
                    // means "follow the main connection", i.e. no
                    // override, so it is checked only without one.
                    checked: slot == null
                        ? initial == null
                        : (initial?.useMainConnection ?? false),
                    onTap: () => Navigator.of(context).pop(
                      slot == null
                          ? const MediaSlotEditorResult.clear()
                          // gh-1844: "Same as main connection" is the
                          // EXPLICIT per-slot opt-in — saved as an
                          // override, never an implicit fallback. The
                          // slot == null consumers (task model roles)
                          // read a save result as a real override, so
                          // they get a clear instead.
                          : const MediaSlotEditorResult.save(
                              MediaSlotOverride(
                                providerKind: '',
                                baseUrl: '',
                                modelId: '',
                                useMainConnection: true,
                              ),
                            ),
                    ),
                  ),
                if (slot == MediaSlot.transcription && voiceRouter != null)
                  _providerTile(
                    context,
                    theme,
                    label: 'Same as voice router model',
                    subtitle:
                        '${voiceRouter.modelId} · '
                        '${providerHostOf(voiceRouter.baseUrl)}',
                    leading: Icons.graphic_eq_rounded,
                    checked:
                        initial?.providerId == 'voice-router' &&
                        initial?.modelId == voiceRouter.modelId &&
                        initial?.baseUrl == voiceRouter.baseUrl,
                    onTap: () => Navigator.of(context).pop(
                      MediaSlotEditorResult.save(
                        MediaSlotOverride(
                          providerKind: voiceRouter.providerKind,
                          baseUrl: voiceRouter.baseUrl,
                          modelId: voiceRouter.modelId,
                          apiKeyName: voiceRouter.apiKeyName,
                          keyless: voiceRouter.keyless,
                          providerId: 'voice-router',
                          // Voice router models are chat-completion models:
                          // transcribe through their audio chat wire, not
                          // Whisper multipart.
                          wire: TranscriptionWire.chatCompletionsAudio,
                          voiceSpeed: initial?.voiceSpeed ?? 1.0,
                          voiceLanguage: initial?.voiceLanguage,
                        ),
                      ),
                    ),
                  ),
                // Issue #2085: a media slot can be marked UNSUPPORTED —
                // the capability is removed (media calls refuse the slot,
                // the capability hints stop suggesting it). Media slots
                // only; the generic role flow has no such state.
                if (slot != null)
                  _providerTile(
                    context,
                    theme,
                    label: strings.mediaModelsUnsupported,
                    subtitle: strings.mediaModelsUnsupportedHint,
                    leading: Icons.block_outlined,
                    checked: initial?.unsupported ?? false,
                    onTap: () => Navigator.of(context).pop(
                      const MediaSlotEditorResult.save(
                        MediaSlotOverride(
                          providerKind: '',
                          baseUrl: '',
                          modelId: '',
                          unsupported: true,
                        ),
                      ),
                    ),
                  ),
                // Dedupe: a saved custom provider on a hosted preset's
                // endpoint covers it (the CodeMie/ChatGPT/OpenRouter flows
                // register their instance there) — never show both.
                for (final preset
                    in (restrictToProviderId == null
                        ? hostedProviderPresets.where(
                            (preset) =>
                                !registry.providers.any(
                                  (custom) => custom.baseUrl == preset.baseUrl,
                                ) &&
                                (!connectedOnly ||
                                    hostedProviderConnected(preset)),
                          )
                        : const <ProviderPreset>[]))
                  _providerTile(
                    context,
                    theme,
                    label: preset.labelFor(context),
                    subtitle: providerHostOf(preset.baseUrl!),
                    checked: selected == preset,
                    onTap: () => _openModelPage(context, registry, preset),
                  ),
                for (final provider in registry.providers.where(
                  (provider) =>
                      restrictToProviderId == null ||
                      provider.id == restrictToProviderId,
                ))
                  _providerTile(
                    context,
                    theme,
                    label: provider.name,
                    subtitle: providerHostOf(provider.baseUrl),
                    checked: selected == provider,
                    onTap: () => _openModelPage(context, registry, provider),
                  ),
                if (restrictToProviderId == null)
                  for (final route in onDeviceRoutes)
                    _providerTile(
                      context,
                      theme,
                      label: route.label,
                      leading: Icons.memory_outlined,
                      onTap: () => _openOnDevice(context, route),
                    ),
                if (restrictToProviderId == null) ...[
                  const Divider(),
                  _providerTile(
                    context,
                    theme,
                    label: strings.settingsAddProvider,
                    leading: Icons.add,
                    onTap: () => _addProvider(context, registry),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _providerTile(
    BuildContext context,
    ThemeData theme, {
    required String label,
    String? subtitle,
    IconData leading = Icons.cloud_outlined,
    bool checked = false,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(leading, color: theme.colorScheme.primary),
      title: Text(label),
      subtitle: subtitle == null
          ? null
          : Text(subtitle, overflow: TextOverflow.ellipsis),
      trailing: checked
          ? Icon(Icons.check, size: 20, color: theme.colorScheme.primary)
          : Icon(
              Icons.chevron_right,
              size: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
      onTap: onTap,
    );
  }

  /// The model id the model page prefills for [provider]: the current
  /// override's model when it points at this provider, otherwise the
  /// provider's own default (a saved preset-model override wins).
  String _initialModelFor(Object provider) {
    final initial = this.initial;
    final baseUrl = switch (provider) {
      ProviderPreset preset => preset.baseUrl ?? '',
      CustomProvider custom => custom.baseUrl,
      _ => '',
    };
    if (initial != null && initial.baseUrl == baseUrl) return initial.modelId;
    return switch (provider) {
      ProviderPreset preset =>
        registry?.presetModelOverride(preset.name) ?? preset.defaultModel,
      CustomProvider custom => custom.modelId,
      _ => '',
    };
  }

  /// The thinking rung the model page prefills for [provider].
  String? _initialThinkingLevelFor(Object provider) {
    final initial = this.initial;
    final baseUrl = switch (provider) {
      ProviderPreset preset => preset.baseUrl ?? '',
      CustomProvider custom => custom.baseUrl,
      _ => '',
    };
    if (initial != null && initial.baseUrl == baseUrl) {
      return initial.thinkingLevel;
    }
    return initialThinkingLevel;
  }

  /// The voice the model page prefills for [provider]: the current
  /// override's voice when it points at this provider, otherwise null
  /// (a provider switch must not leak the old endpoint's voice).
  String? _initialVoiceFor(Object provider) {
    final initial = this.initial;
    final baseUrl = switch (provider) {
      ProviderPreset preset => preset.baseUrl ?? '',
      CustomProvider custom => custom.baseUrl,
      _ => '',
    };
    if (initial != null && initial.baseUrl == baseUrl) return initial.voice;
    return null;
  }

  /// The transport choice the model page prefills for [provider]: only
  /// when the saved override points at the same provider.
  bool? _initialStreamingFor(Object provider) {
    final initial = this.initial;
    final baseUrl = switch (provider) {
      ProviderPreset preset => preset.baseUrl ?? '',
      CustomProvider custom => custom.baseUrl,
      _ => '',
    };
    if (initial != null && initial.baseUrl == baseUrl) return initial.streaming;
    return null;
  }

  Future<void> _openModelPage(
    BuildContext context,
    ProviderRegistry registry,
    Object provider,
  ) async {
    final result = await pushFaPage<MediaSlotEditorResult>(
      context,
      MediaSlotModelPage(
        slot: slot,
        provider: provider,
        registry: registry,
        initialModel: _initialModelFor(provider),
        initialVoice: _initialVoiceFor(provider),
        initialStreaming: _initialStreamingFor(provider),
        initialThinkingLevel: _initialThinkingLevelFor(provider),
        modelsFetcher: modelsFetcher,
      ),
    );
    // A saved override (or a clear) ends the whole flow.
    if (result != null && context.mounted) Navigator.of(context).pop(result);
  }

  /// On-device tile: the route's connect page; a completed connect maps to
  /// an override result carrying the engine's kind and pops the picker.
  Future<void> _openOnDevice(
    BuildContext context,
    FaOnDeviceRoute route,
  ) async {
    final config = await pushFaPage<FaChatModelConfig?>(
      context,
      route.pageBuilder(context, (config) async {
        if (context.mounted) Navigator.of(context).pop(config);
      }),
    );
    if (config == null || !context.mounted) return;
    Navigator.of(context).pop(
      MediaSlotEditorResult.save(
        MediaSlotOverride(
          providerKind: config.providerKind,
          baseUrl: config.baseUrl,
          modelId: config.modelId,
          apiKeyName: null,
        ),
      ),
    );
  }

  /// Adds a provider through the ONE add-provider flow (issue #975): the
  /// settings preset picker — the host builder adds the SSO/OAuth/on-device
  /// tiles, the fallback builds the same page (this picker's on-device
  /// routes ride along) from this picker's registry. The registry listener
  /// refreshes this list when it returns.
  Future<void> _addProvider(
    BuildContext context,
    ProviderRegistry registry,
  ) async {
    await pushAddProviderFlow(
      context,
      hostPage: addProviderPage,
      registry: registry,
      modelsFetcher: modelsFetcher,
      onDeviceRoutes: onDeviceRoutes,
    );
  }
}

/// Step (b) of the media slot flow for an endpoint provider: pick its model
/// — the endpoint's `/models` list feeds the quick select (any custom id
/// stays valid), capability hint chips derive from the fetched ids. Save
/// pops a [MediaSlotEditorResult.save] whose override stores the provider's
/// resolved URL and its key NAME (never a key value): the hosted preset's
/// well-known name ([hostedProviderKeyName], null for keyless presets), a
/// custom provider's host-scoped name ([ProviderRegistry.keyNameFor]).
class MediaSlotModelPage extends StatefulWidget {
  const MediaSlotModelPage({
    super.key,
    this.slot,
    required this.provider,
    this.registry,
    this.initialModel = '',
    this.initialVoice,
    this.initialStreaming,
    this.initialThinkingLevel,
    this.apiKeyOverride,
    this.modelsFetcher,
    this.priceClient,
  });

  /// The media slot being configured ([MediaSlot] name); null for the
  /// generic provider→model flow (agent/task roles) — no voice field, no
  /// capability chips, and the saved override carries the dial-aware
  /// provider kind.
  final String? slot;

  /// The picked provider: a hosted [ProviderPreset] or a [CustomProvider].
  final Object provider;

  /// The provider registry (custom-provider session keys, preset model
  /// overrides).
  final ProviderRegistry? registry;

  /// The model id the field starts with (the current override's model, or
  /// the provider's default).
  final String initialModel;

  /// The voice the TTS field starts with (the current override's voice);
  /// the field only renders for the [MediaSlot.audioTts] slot.
  final String? initialVoice;

  /// The explicit voice transport choice the page starts with
  /// (`true` streaming, `false` HTTP, `null` auto).
  final bool? initialStreaming;

  /// Pre-selected thinking rung for generic role/default-chat pickers.
  final String? initialThinkingLevel;

  /// The API key the `/models` fetch authorizes with INSTEAD of the stored
  /// one — the provider editor passes the freshly typed (unsaved) key so
  /// the picker works before the provider is saved. Null falls back to
  /// [resolveProviderKey].
  final String? apiKeyOverride;

  /// `/models` fetch override (tests); production goes through the core
  /// [fetchModelsForEndpoint] dispatch directly.
  final ModelsEndpointFetcher? modelsFetcher;

  /// HTTP client override for the best-effort price catalog fetch (tests).
  /// Production uses the package's top-level GET helper.
  final http.Client? priceClient;

  @override
  State<MediaSlotModelPage> createState() => _MediaSlotModelPageState();
}

class _MediaSlotModelPageState extends State<MediaSlotModelPage> {
  late final TextEditingController _modelController;
  late final TextEditingController _voiceController;
  String? _thinkingLevel;
  bool? _streaming;
  static const _thinkingLevels = <String?>[
    null,
    'minimal',
    'low',
    'medium',
    'high',
  ];

  /// The endpoint's `/models` ids feeding the model field's quick select.
  List<String> _endpointModels = const [];
  var _modelsLoading = false;

  /// Per-model price labels (media unit rates or prompt/completion BYN per
  /// 1M tokens), keyed by model id, fetched best-effort from the endpoint's
  /// `/models` catalog and shown as the picker row subtitle. Empty when the
  /// endpoint reports no price metadata (most third-party endpoints).
  var _priceLabels = const <String, String>{};

  /// Live voice enum fetched from `GET {base}/audio/speech/models` for the
  /// current model (null until the fetch lands; no hardcoded voice list).
  List<FaVoicePreset>? _remoteVoicePresets;
  String? _remoteVoicePresetsKey;
  Timer? _voiceFetchDebounce;

  /// Whether the list answered from the bundled offline catalog (the live
  /// fetch failed) — drives the picker's provenance note.
  var _fromBundledCatalog = false;

  /// WHY the endpoint answered no models (gh-1990) — the named failure
  /// from the fetch report, shown in the picker's empty state.
  String? _endpointModelsEmptyReason;

  String? _error;

  /// The provider kind for a save: DIAL endpoints get 'dial' (their own
  /// URL/auth dialect), Copilot endpoints get 'copilot' (the GitHub→
  /// Copilot token exchange + Bearer wire), Google endpoints get 'google'
  /// (the Gemini adapter handles inlineData images), everything else is
  /// openai-completions. Media-slot saves always speak the OpenAI dialect;
  /// the generic role flow (slot == null) maps each endpoint to its real
  /// adapter so role runs use the same wire as the chat path.
  ///
  /// Identity first: a persisted entry kind ([_entryKind], e.g.
  /// 'chatgpt-codex' after OAuth) wins over every URL-shape check below,
  /// so an edited/proxied codex URL still saves — and dispatches — as its
  /// real kind; URL shape only classifies entries without a persisted
  /// kind.
  String _mediaSlotProviderKind(String? slot, String baseUrl) {
    if (slot != null) return 'openai-completions';
    return providerKindForEntry(_entryKind, baseUrl);
  }

  /// Id fragments suggesting a media capability, matched case-insensitively
  /// against the endpoint's `/models` ids. Vision uses the shared
  /// [modelIdSuggestsVision] heuristic instead (its marker list is far
  /// broader). These are HINTS only — most endpoints expose no modality
  /// metadata, so the chips never gate anything.
  static const _capabilityMarkers = <String, List<String>>{
    MediaSlot.imageGeneration: [
      'image',
      'dall-e',
      'flux',
      'stable-diffusion',
      'sdxl',
    ],
    MediaSlot.audioTts: ['tts', 'speech'],
    MediaSlot.musicGeneration: ['music'],
    MediaSlot.videoGeneration: ['video', 'sora', 'veo'],
    MediaSlot.transcription: ['whisper', 'transcribe', 'asr'],
  };

  String get _baseUrl => switch (widget.provider) {
    ProviderPreset preset => preset.baseUrl ?? '',
    CustomProvider custom => custom.baseUrl,
    _ => '',
  };

  /// The source entry's persisted identity ([CustomProvider.kind]) — wins
  /// over URL matching in the fetch hint and the generic-role save path.
  String? get _entryKind => switch (widget.provider) {
    CustomProvider custom => custom.kind,
    _ => null,
  };

  String get _voiceKey =>
      '$_baseUrl|${_modelController.text.trim().toLowerCase()}';

  void _onModelChanged() {
    setState(() {});
    _scheduleVoicePresetsFetch();
  }

  /// The voice presets matching the currently typed model id (empty → the
  /// free-text voice field stays). Known static presets win; AIIN models
  /// use the endpoint's fetched enum.
  List<FaVoicePreset> get _voicePresets {
    final local = faVoicePresetsFor(
      baseUrl: _baseUrl.isEmpty ? null : _baseUrl,
      modelId: _modelController.text,
    );
    if (local.isNotEmpty) return local;
    if (_remoteVoicePresetsKey == _voiceKey) {
      return _remoteVoicePresets ?? const [];
    }
    return const [];
  }

  void _scheduleVoicePresetsFetch() {
    final model = _modelController.text.trim();
    if (!isAiinSpeechModelId(model)) return;
    if (_remoteVoicePresetsKey == _voiceKey && _remoteVoicePresets != null) {
      return;
    }
    _voiceFetchDebounce?.cancel();
    _voiceFetchDebounce = Timer(const Duration(milliseconds: 350), () {
      if (mounted) unawaited(_fetchVoicePresets());
    });
  }

  Future<void> _fetchVoicePresets() async {
    final base = _baseUrl.trim();
    final model = _modelController.text.trim();
    if (base.isEmpty || !isAiinSpeechModelId(model)) return;
    final key = _voiceKey;
    if (_remoteVoicePresetsKey == key && _remoteVoicePresets != null) return;
    final client = widget.priceClient ?? http.Client();
    try {
      final uri = Uri.parse(
        '${base.replaceAll(RegExp(r'/+$'), '')}/audio/speech/models',
      );
      final response = await client
          .get(uri, headers: {'accept': 'application/json'})
          .timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return;
      final presets = faVoicePresetsFromSpeechModelsJson(
        jsonDecode(response.body),
        modelId: model,
      );
      if (!mounted || key != _voiceKey) return;
      setState(() {
        _remoteVoicePresetsKey = key;
        _remoteVoicePresets = presets;
        // A legacy voice from another provider (e.g. OpenAI `alloy`) is
        // not valid for this model: clear it instead of keeping a raw
        // stale entry in the picker.
        final current = _voiceController.text.trim();
        final lower = current.toLowerCase();
        if (presets.isNotEmpty &&
            current.isNotEmpty &&
            lower != 'ru' &&
            lower != 'en' &&
            !presets.any((preset) => preset.id.toLowerCase() == lower)) {
          _voiceController.text = '';
        }
      });
    } on Object {
      // Best effort — the free-text voice field remains available.
    } finally {
      if (widget.priceClient == null) client.close();
    }
  }

  @override
  void initState() {
    super.initState();
    _modelController = TextEditingController(text: widget.initialModel);
    _voiceController = TextEditingController(text: widget.initialVoice);
    _thinkingLevel = widget.initialThinkingLevel;
    _streaming = widget.initialStreaming;
    // The TTS voice presets derive from the typed model id — rebuild on
    // every edit so the picker appears/disappears live.
    _modelController.addListener(_onModelChanged);
    // The fetch resolves the provider key through the inherited saved-keys
    // scope — unavailable during initState, so it runs after the frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_fetchEndpointModels());
        unawaited(_fetchPriceLabels());
        unawaited(_fetchVoicePresets());
      }
    });
  }

  @override
  void dispose() {
    _voiceFetchDebounce?.cancel();
    _modelController.dispose();
    _voiceController.dispose();
    super.dispose();
  }

  /// Fetches the endpoint's model list for the picker: the injected
  /// [MediaSlotModelPage.modelsFetcher] override (tests, host codemie
  /// wiring) wins; otherwise the core [fetchModelsForEndpoint] dispatch
  /// handles the DIAL deployments endpoint, the CodeMie marker, the
  /// bundled Codex catalog, and the Copilot token exchange itself (see
  /// [modelsDispatchHintFor]). Silent on failure — free-text entry always
  /// works; a bundled-catalog answer shows the provenance note.
  Future<void> _fetchEndpointModels() async {
    final baseUrl = _baseUrl;
    if (baseUrl.isEmpty) return;
    setState(() => _modelsLoading = true);
    var fromBundledCatalog = false;
    String? emptyReason;
    try {
      final key =
          widget.apiKeyOverride ??
          resolveProviderKey(
            widget.provider,
            registry: widget.registry,
            keysStore: SessionKeysScope.maybeOf(context),
          );
      final override = widget.modelsFetcher;
      final report = override != null
          ? ModelsFetchReport(info: await override(baseUrl, apiKey: key))
          : await fetchModelsForEndpointReport(
              baseUrl,
              apiKey: key,
              provider: modelsDispatchHintForEntry(_entryKind, baseUrl),
              onBundledFallback: () => fromBundledCatalog = true,
            );
      final (ids, _, _, _) = report.info;
      // gh-1990 review (DRY): the canonical formatting rule — no
      // hand-rolled `message — hint` join.
      emptyReason = report.userFacingReason;
      if (!mounted) return;
      setState(() {
        _endpointModels = ids;
        _fromBundledCatalog = fromBundledCatalog;
        _endpointModelsEmptyReason = ids.isEmpty ? emptyReason : null;
      });
    } on Object {
      if (mounted) {
        setState(() {
          _endpointModels = const [];
          _fromBundledCatalog = false;
          _endpointModelsEmptyReason = null;
        });
      }
    } finally {
      if (mounted) setState(() => _modelsLoading = false);
    }
  }

  /// Best-effort price metadata: GET the endpoint's `/models` and read each
  /// model's BYN-per-1M-token prices into picker row subtitles. Independent
  /// of [_fetchEndpointModels] so a price failure never blanks the id list.
  Future<void> _fetchPriceLabels() async {
    final baseUrl = _baseUrl;
    if (baseUrl.isEmpty) return;
    try {
      final key =
          widget.apiKeyOverride ??
          resolveProviderKey(
            widget.provider,
            registry: widget.registry,
            keysStore: SessionKeysScope.maybeOf(context),
          );
      final uri = Uri.parse('$baseUrl/models');
      final headers = <String, String>{
        'Accept': 'application/json',
        if (key.isNotEmpty) 'Authorization': 'Bearer $key',
      };
      final client = widget.priceClient;
      final response = client == null
          ? await http.get(uri, headers: headers)
          : await client.get(uri, headers: headers);
      if (response.statusCode != 200) return;
      final decoded = jsonDecode(response.body);
      final models = decoded is Map<String, dynamic> ? decoded['models'] : null;
      if (models is! List || !mounted) return;
      final strings = FaUiStrings.of(context);
      final labels = <String, String>{};
      for (final m in models) {
        if (m is! Map<String, dynamic>) continue;
        final alias = m['alias'] ?? m['id'];
        if (alias is! String) continue;
        final label = _priceLabel(m, strings);
        if (label.isNotEmpty) labels[alias] = label;
      }
      if (!mounted) return;
      setState(() => _priceLabels = labels);
    } on Object {
      // Price metadata is best-effort: a fetch/parse failure leaves the
      // picker subtitles empty without touching the model id list.
    }
  }

  /// Formats AIN's full price metadata: unit prices for media (including
  /// variant/tier ranges), token prices for text, and localized free or
  /// usage-based labels. Unpriced models carry no subtitle.
  String _priceLabel(Map<String, dynamic> m, FaUiStrings strings) {
    if (m['priced'] == false) return '';
    if (m['free'] == true) return strings.modelPickerPriceFree;
    final price = m['price'];
    if (price is! Map<String, dynamic>) return '';

    final rawUnit = price['unit'];
    final unit = rawUnit is String ? rawUnit.trim() : '';
    if (unit.isNotEmpty) {
      double? cheapest;
      void addEstimate(dynamic value) {
        final estimate = value is num
            ? value.toDouble()
            : double.tryParse('$value');
        if (estimate == null ||
            !estimate.isFinite ||
            estimate <= 0 ||
            (cheapest != null && estimate >= cheapest!)) {
          return;
        }
        cheapest = estimate;
      }

      var hasOptions = false;
      void addOptions(dynamic options) {
        final entries = options is Map
            ? options.values
            : options is Iterable
            ? options
            : const <dynamic>[];
        for (final option in entries) {
          hasOptions = true;
          if (option is Map) {
            addEstimate(option['unit_price_byn']);
            final optionPrice = option['price'];
            if (optionPrice is Map) {
              addEstimate(optionPrice['unit_price_byn']);
            }
          } else {
            addEstimate(option);
          }
        }
      }

      addEstimate(price['unit_price_byn']);
      addOptions(price['variants']);
      addOptions(price['tiers']);
      if (cheapest == null) return strings.modelPickerPriceUsageBased;

      final estimate = unit == 'character' ? cheapest! * 1e6 : cheapest!;
      final suffix = switch (unit) {
        'image' => 'img',
        'video_second' => 'video/s',
        'song' => 'song',
        'character' => '1M characters',
        _ => 'video',
      };
      final label = '${_fmtPrice(estimate)} BYN/$suffix';
      return hasOptions ? strings.modelPickerPriceFrom(label) : label;
    }

    final prompt = price['prompt_byn_1m'];
    final completion = price['completion_byn_1m'];
    if (prompt == null && completion == null) return '';
    return '${_fmtPrice(prompt)}/${_fmtPrice(completion)} BYN';
  }

  String _fmtPrice(dynamic v) {
    final n = v is num ? v.toDouble() : double.tryParse('$v') ?? 0;
    return n.toStringAsFixed(n < 1 ? 2 : 1);
  }

  /// order. Empty when nothing was fetched or nothing matched — the hints
  /// stay hidden rather than claiming "no support". Always empty in the
  /// generic role flow (no slot). Slots marked unsupported (issue #2085)
  /// are dropped: the user removed that capability, so the provider's
  /// model ids must not re-advertise it.
  List<String> get _suggestedCapabilities {
    if (widget.slot == null || _endpointModels.isEmpty) return const [];
    final store = MediaModelsScope.maybeOf(context);
    bool excluded(String slot) =>
        store?.overrideFor(slot)?.unsupported ?? false;
    bool suggests(String slot, String id) {
      if (slot == MediaSlot.vision) return modelIdSuggestsVision(id);
      final markers = _capabilityMarkers[slot];
      return markers != null && markers.any(id.contains);
    }

    return [
      for (final slot in MediaSlot.all)
        if (!excluded(slot) &&
            _endpointModels
                .map((id) => id.toLowerCase())
                .any((id) => suggests(slot, id)))
          slot,
    ];
  }

  void _save() {
    final model = _modelController.text.trim();
    if (model.isEmpty) {
      setState(() => _error = FaUiStrings.of(context).settingsModelIdRequired);
      return;
    }
    final provider = widget.provider;
    // gh-2660: an entry that never remembered a key AND resolves none
    // through the live chain is keyless BY DESIGN — the synthesized
    // host-scoped slot must not pretend a credential exists (the endpoint
    // would never see it probed). `requiresKey` alone cannot decide this:
    // a host-session entry's bridged key is remembered via
    // [ProviderRegistry.rememberSessionKey], which (the #2391 invariant)
    // never flips the persisted marker — so the keyless claim must consult
    // the SAME resolution chain the consumers use ([resolveProviderKey]:
    // session keys, the entry-scoped Copilot slot, the host chain and the
    // saved-keys store). A resolvable key keeps the NAMED row and the
    // consumer resolves its value under [ProviderRegistry.keyNameFor].
    final resolvedKey = switch (provider) {
      CustomProvider custom => resolveProviderKey(
        custom,
        registry: widget.registry,
        keysStore: SessionKeysScope.maybeOf(context),
      ),
      _ => '',
    };
    final keyless = switch (provider) {
      CustomProvider custom => !custom.requiresKey && resolvedKey.isEmpty,
      _ => false,
    };
    final keyName = switch (provider) {
      ProviderPreset preset => hostedProviderKeyName(preset),
      CustomProvider custom =>
        custom.requiresKey || !keyless
            ? ProviderRegistry.keyNameFor(_baseUrl)
            : null,
      _ => null,
    };
    // The voice only applies to the TTS slot; an empty field clears it.
    final voice = widget.slot == MediaSlot.audioTts
        ? _voiceController.text.trim()
        : '';
    Navigator.of(context).pop(
      MediaSlotEditorResult.save(
        MediaSlotOverride(
          // Media tools speak the OpenAI dialect; the generic role flow
          // (slot == null) maps DIAL endpoints to their own adapter kind.
          // Google endpoints use the Gemini adapter (inlineData, not
          // image_url) so image-based media slots work.
          providerKind: _mediaSlotProviderKind(widget.slot, _baseUrl),
          baseUrl: _baseUrl,
          modelId: model,
          apiKeyName: keyName,
          keyless: keyless,
          voice: voice.isEmpty ? null : voice,
          providerId: switch (provider) {
            CustomProvider custom => custom.id,
            ProviderPreset preset => preset.name,
            _ => null,
          },
          thinkingLevel: widget.slot == null ? _thinkingLevel : null,
          streaming:
              widget.slot == MediaSlot.audioTts ||
                  widget.slot == MediaSlot.transcription
              ? _streaming
              : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = FaUiStrings.of(context);
    final capabilities = _suggestedCapabilities;
    return Scaffold(
      appBar: faRouteAppBar(
        context: context,
        title: Text(providerDisplayName(context, widget.provider)),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  Icons.cloud_outlined,
                  color: theme.colorScheme.primary,
                ),
                title: Text(providerDisplayName(context, widget.provider)),
                subtitle: Text(
                  providerHostOf(_baseUrl),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(height: 12),
              FaModelListPicker(
                controller: _modelController,
                models: _endpointModels,
                loading: _modelsLoading,
                fromBundledCatalog: _fromBundledCatalog,
                emptyReason: _endpointModelsEmptyReason,
                priceLabels: _priceLabels,
              ),
              if (widget.slot == null) ...[
                const SizedBox(height: 16),
                Text(
                  'Thinking',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final level in _thinkingLevels)
                      ChoiceChip(
                        label: Text(level ?? 'off'),
                        selected: _thinkingLevel == level,
                        onSelected: (_) =>
                            setState(() => _thinkingLevel = level),
                      ),
                  ],
                ),
              ],
              if (widget.slot == MediaSlot.audioTts) ...[
                const SizedBox(height: 16),
                // Known models get the preset picker (with sample previews);
                // anything else keeps the free-text field.
                if (_voicePresets.isNotEmpty)
                  FaVoicePresetPicker(
                    presets: _voicePresets,
                    value: _voiceController.text.trim().isEmpty
                        ? null
                        : _voiceController.text.trim(),
                    onChanged: (voice) =>
                        setState(() => _voiceController.text = voice),
                  )
                else
                  TextField(
                    controller: _voiceController,
                    decoration: InputDecoration(
                      labelText: strings.mediaModelsVoiceLabel,
                      hintText: strings.mediaModelsVoiceHint,
                    ),
                  ),
              ],
              if (widget.slot == MediaSlot.audioTts ||
                  widget.slot == MediaSlot.transcription) ...[
                const SizedBox(height: 16),
                Text(
                  'Voice transport',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    ChoiceChip(
                      label: const Text('Auto'),
                      selected: _streaming == null,
                      onSelected: (_) => setState(() => _streaming = null),
                    ),
                    ChoiceChip(
                      label: const Text('Streaming'),
                      selected: _streaming == true,
                      onSelected: (_) => setState(() => _streaming = true),
                    ),
                    ChoiceChip(
                      label: const Text('Non-streaming'),
                      selected: _streaming == false,
                      onSelected: (_) => setState(() => _streaming = false),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Auto picks the AIIN WebSocket for AIIN speech/transcribe '
                  'models; Streaming forces it; Non-streaming uses HTTP.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              if (capabilities.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text(
                  strings.mediaModelsCapabilitiesNote,
                  style: theme.textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final capability in capabilities)
                      Chip(
                        label: Text(faMediaSlotLabel(strings, capability)),
                        // The slot being edited is highlighted; the rest are
                        // neutral hints about the provider.
                        backgroundColor: capability == widget.slot
                            ? theme.colorScheme.primaryContainer
                            : null,
                        side: capability == widget.slot
                            ? BorderSide.none
                            : BorderSide(
                                color: theme.colorScheme.outlineVariant,
                              ),
                      ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ],
              const SizedBox(height: 24),
              FilledButton(
                onPressed: _save,
                child: Text(strings.settingsSaveButton),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
