// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The per-modality model slots [MediaModelsStore] manages.
///
/// Each slot may carry an override pointing at a dedicated endpoint. A slot
/// without an override is UNCONFIGURED — the main connection is never an
/// implicit fallback (gh-1844); it serves a slot only through the explicit
/// per-slot opt-in `useMainConnection: true` (see [MediaModelsStore.resolve]).
final class MediaSlot {
  MediaSlot._();

  /// Image generation (`generate_image`, `jsr.fa.media.generateImage`).
  static const imageGeneration = 'imageGeneration';

  /// Text-to-speech (`speak`, `jsr.fa.media.speak`).
  static const audioTts = 'audioTts';

  /// Music generation (`generate_music`, `jsr.fa.media.generateMusic`).
  static const musicGeneration = 'musicGeneration';

  /// Video generation (`generate_video`, `jsr.fa.media.generateVideo` —
  /// async job endpoint, no main-connection fallback).
  static const videoGeneration = 'videoGeneration';

  /// Image reading / vision (`read_video`, `jsr.fa.media.readVideo` — the
  /// main connection's model is the default when it accepts images; an
  /// override steers frame analysis to a dedicated model).
  static const vision = 'vision';

  /// Audio transcription (`transcribe_audio`, mic voice input,
  /// `jsr.fa.asr.transcribe` — defaults to Whisper on the main connection).
  static const transcription = 'transcription';

  /// Every known slot name, in declaration order.
  ///
  /// Derived from the harness's `mediaModelSlotIds` (the shared schema the
  /// CLI's `models:` config section also uses) — the constants above must
  /// stay string-identical to that list.
  static const all = mediaModelSlotIds;
}

/// A per-slot endpoint override: where ONE media modality is served when the
/// main connection should not handle it.
///
/// Non-secret by design: [apiKeyName] is the NAME of an environment/keychain
/// entry (e.g. `OPENAI_API_KEY`), never the key itself — values live in the
/// secrets/session-keys stores and are resolved at call time.
final class MediaSlotOverride {
  /// Creates an override. [providerKind], [baseUrl], and [modelId] should
  /// all be non-empty for the override to be usable. [keyless] records a
  /// DELIBERATE no-credential selection (gh-2660): the slot is called with
  /// the EMPTY key and no secret name is probed — never conflated with the
  /// `apiKeyName == null` "inherit the main connection's key" case.
  const MediaSlotOverride({
    required this.providerKind,
    required this.baseUrl,
    required this.modelId,
    this.apiKeyName,
    this.voice,
    this.providerId,
    this.useMainConnection = false,
    this.unsupported = false,
    this.keyless = false,
    this.wire = TranscriptionWire.whisperMultipart,
    this.thinkingLevel,
    this.voiceSpeed = 1.0,
    this.voiceLanguage,
    this.streaming,
  });

  /// Restores an override from its JSON form (see [toJson]).
  factory MediaSlotOverride.fromJson(Map<String, dynamic> json) =>
      MediaSlotOverride(
        providerKind: (json['providerKind'] ?? '').toString(),
        baseUrl: (json['baseUrl'] ?? '').toString(),
        modelId: (json['modelId'] ?? '').toString(),
        apiKeyName: json['apiKeyName']?.toString(),
        voice: json['voice']?.toString(),
        providerId: json['providerId']?.toString(),
        useMainConnection: json['useMainConnection'] == true,
        unsupported: json['unsupported'] == true,
        keyless: json['keyless'] == true,
        wire: transcriptionWireFromName(json['wire']),
        thinkingLevel: json['thinkingLevel']?.toString(),
        voiceSpeed: (json['voiceSpeed'] as num?)?.toDouble() ?? 1.0,
        voiceLanguage: json['voiceLanguage']?.toString(),
        streaming: json['streaming'] is bool ? json['streaming'] as bool : null,
      );

  /// Provider adapter kind; the media tools speak the OpenAI-compatible
  /// wire format, so usable overrides carry `openai-completions`.
  final String providerKind;

  /// OpenAI-compatible base URL (e.g. `https://api.openai.com/v1`); the
  /// per-modality path (`/images/generations`, …) is appended.
  final String baseUrl;

  /// Model id passed to the endpoint (e.g. `gpt-image-1`, `tts-1`).
  final String modelId;

  /// Name of the env/keychain entry holding the API key for this endpoint.
  /// When null the main connection's session key is reused (the common
  /// "same provider, different model" case).
  final String? apiKeyName;

  /// Default voice for the [MediaSlot.audioTts] endpoint (e.g. `alloy`,
  /// `af_heart`); null or empty lets the caller pick its own default.
  /// Meaningless for the other slots.
  final String? voice;

  /// The picked provider's stable id (custom id or preset name) — the
  /// default-chat flow keeps the provider's identity through the apply.
  final String? providerId;

  /// Explicit per-slot opt-in to serve the slot from the main connection
  /// (gh-1844). Default false: without an override the slot is
  /// UNCONFIGURED and media calls fail with an actionable "configure the
  /// slot" error — the main connection is never an implicit fallback.
  final bool useMainConnection;

  /// Explicit per-slot opt-OUT (issue #2085): the media capability is
  /// removed — media calls refuse the slot ([MediaModelsStore.resolve]
  /// returns null, like unconfigured) and the pickers stop suggesting the
  /// slot as a capability. Mutually exclusive with [useMainConnection].
  final bool unsupported;

  /// DELIBERATE no-credential selection (gh-2660): the endpoint is called
  /// with the EMPTY key. Legacy configs without the field keep the legacy
  /// interpretation (a null [apiKeyName] inherits the main key).
  final bool keyless;

  /// Transcription request dialect. Persisted only for the non-default
  /// chat-completions transport so existing stores remain byte-stable.
  final TranscriptionWire wire;

  /// Optional thinking/reasoning rung (`minimal|low|medium|high`; null is
  /// off) for the generic role/default-chat picker flow.
  final String? thinkingLevel;

  /// TTS speaking speed multiplier (1.0 = normal) for the live voice path.
  final double voiceSpeed;

  /// TTS/ASR language hint (`null`/`auto` = auto-detect).
  final String? voiceLanguage;

  /// Explicit voice transport choice for `audioTts` / `transcription`:
  /// `true` = streaming WebSocket, `false` = non-streaming HTTP, `null` =
  /// auto (by model id + provider host).
  final bool? streaming;

  /// Copies the live-voice tuning fields, preserving every endpoint field.
  MediaSlotOverride copyWithVoiceTuning({
    String? voice,
    double? voiceSpeed,
    String? voiceLanguage,
  }) => MediaSlotOverride(
    providerKind: providerKind,
    baseUrl: baseUrl,
    modelId: modelId,
    apiKeyName: apiKeyName,
    voice: voice ?? this.voice,
    providerId: providerId,
    useMainConnection: useMainConnection,
    unsupported: unsupported,
    keyless: keyless,
    wire: wire,
    thinkingLevel: thinkingLevel,
    voiceSpeed: voiceSpeed ?? this.voiceSpeed,
    voiceLanguage: voiceLanguage ?? this.voiceLanguage,
    streaming: streaming,
  );

  /// JSON form persisted in the store file; absent fields stay absent.
  Map<String, dynamic> toJson() => {
    'providerKind': providerKind,
    'baseUrl': baseUrl,
    'modelId': modelId,
    if (apiKeyName != null) 'apiKeyName': apiKeyName,
    if (voice != null && voice!.isNotEmpty) 'voice': voice,
    'providerId': providerId,
    if (useMainConnection) 'useMainConnection': true,
    if (unsupported) 'unsupported': true,
    if (keyless) 'keyless': true,
    if (wire != TranscriptionWire.whisperMultipart) 'wire': wire.wireName,
    if (thinkingLevel != null) 'thinkingLevel': thinkingLevel,
    if (voiceSpeed != 1.0) 'voiceSpeed': voiceSpeed,
    if (voiceLanguage != null && voiceLanguage!.isNotEmpty)
      'voiceLanguage': voiceLanguage,
    if (streaming != null) 'streaming': streaming,
  };

  @override
  String toString() => 'MediaSlotOverride($providerKind, $baseUrl, $modelId)';
}

/// Per-voice-agent overrides bound to ONE main session: the voice id,
/// speaking speed and language hint for the live voice subagent launched
/// from that session. Absent fields fall back to the global `audioTts`
/// slot tuning; the voice agent's own session/history and its parent main
/// session stay independent of every other session's voice agent.
final class VoiceSessionSettings {
  /// Creates session-scoped voice tuning.
  const VoiceSessionSettings({this.voice, this.voiceSpeed, this.voiceLanguage});

  /// Restores session tuning from its JSON form.
  factory VoiceSessionSettings.fromJson(Map<String, dynamic> json) =>
      VoiceSessionSettings(
        voice: json['voice']?.toString(),
        voiceSpeed: (json['voiceSpeed'] as num?)?.toDouble(),
        voiceLanguage: json['voiceLanguage']?.toString(),
      );

  /// TTS voice id; null keeps the global `audioTts` voice.
  final String? voice;

  /// Speaking speed multiplier; null keeps the global speed (1.0 default).
  final double? voiceSpeed;

  /// Language hint; null/empty keeps the global hint (auto-detect default).
  final String? voiceLanguage;

  /// True when no field overrides the global tuning.
  bool get isEmpty =>
      (voice == null || voice!.isEmpty) &&
      voiceSpeed == null &&
      (voiceLanguage == null || voiceLanguage!.isEmpty);

  /// Copies with explicit nullable clears (pass `clearVoice: true` etc.).
  VoiceSessionSettings copyWith({
    String? voice,
    double? voiceSpeed,
    String? voiceLanguage,
    bool clearVoice = false,
    bool clearVoiceSpeed = false,
    bool clearVoiceLanguage = false,
  }) => VoiceSessionSettings(
    voice: clearVoice ? null : (voice ?? this.voice),
    voiceSpeed: clearVoiceSpeed ? null : (voiceSpeed ?? this.voiceSpeed),
    voiceLanguage: clearVoiceLanguage
        ? null
        : (voiceLanguage ?? this.voiceLanguage),
  );

  /// JSON form persisted in the store file; empty fields stay absent.
  Map<String, dynamic> toJson() => {
    if (voice != null && voice!.isNotEmpty) 'voice': voice,
    if (voiceSpeed != null) 'voiceSpeed': voiceSpeed,
    if (voiceLanguage != null && voiceLanguage!.isNotEmpty)
      'voiceLanguage': voiceLanguage,
  };
}

/// The effective endpoint one media call should use — the resolved merge of
/// a slot override (if any) and the main connection.
final class MediaEndpoint {
  /// Creates an endpoint descriptor. [keyless] marks a DELIBERATE
  /// no-credential endpoint (gh-2660): the EMPTY [apiKey] is the intended
  /// credential — a local server that takes no Authorization header —
  /// and must not fail the usability gate.
  const MediaEndpoint({
    required this.providerKind,
    required this.baseUrl,
    required this.modelId,
    required this.apiKey,
    required this.fromOverride,
    this.voice,
    this.keyless = false,
    this.wire = TranscriptionWire.whisperMultipart,
    this.voiceSpeed = 1.0,
    this.voiceLanguage,
    this.streaming,
  });

  /// Provider adapter kind (usable media endpoints are
  /// `openai-completions`).
  final String providerKind;

  /// Base URL the per-modality path is appended to (never empty — an empty
  /// configured URL resolves to OpenAI's default).
  final String baseUrl;

  /// Model id sent in the request body.
  final String modelId;

  /// The resolved API key: the override's named key when it resolved, the
  /// main connection's session key otherwise. Empty means "no usable
  /// credential" — unless [keyless] marks the endpoint as deliberately
  /// credential-free.
  final String apiKey;

  /// True when the endpoint came from a slot override rather than the main
  /// connection.
  final bool fromOverride;

  /// DELIBERATE no-credential selection (gh-2660). The endpoint is called
  /// with the EMPTY key — the usability gate must not refuse it and no
  /// secret name may be probed for it.
  final bool keyless;

  /// The slot override's default voice (TTS only); null when the override
  /// sets none or the endpoint came from the main connection.
  final String? voice;

  /// Transcription request dialect; irrelevant to other media slots.
  final TranscriptionWire wire;

  /// TTS speaking speed multiplier for the live voice path.
  final double voiceSpeed;

  /// TTS/ASR language hint for the live voice path (null = auto-detect).
  final String? voiceLanguage;

  /// Explicit voice transport choice (`true` stream, `false` HTTP, `null`
  /// auto) carried from the slot override.
  final bool? streaming;
}

/// The main connection's endpoint details, supplied by the caller (built
/// from the active `AgentConfig`) as the fallback for slots without an
/// override.
final class MediaFallback {
  /// Creates a fallback descriptor.
  const MediaFallback({
    required this.providerKind,
    required this.baseUrl,
    required this.modelId,
    required this.apiKey,
  });

  /// [AgentConfig.providerKind] of the main connection.
  final String providerKind;

  /// [AgentConfig.baseUrl] of the main connection (empty for on-device).
  final String baseUrl;

  /// [AgentConfig.modelId] of the main connection.
  final String modelId;

  /// [AgentConfig.apiKey] of the main connection (session-only).
  final String apiKey;
}

/// Resolves a named secret (see [MediaSlotOverride.apiKeyName]) to its
/// value; returns null when the name is unknown.
typedef MediaKeyResolver = Future<String?> Function(String name);

/// Per-modality media model overrides, persisted as `media_models.json` in
/// the root of the sandbox filesystem ([ExecutionEnv.cwd]) — same
/// JSON-envelope pattern as [ProviderRegistry] / [LastConnectionStore].
///
/// **File shape** (shared contract — the future settings UI and the CLI's
/// models-config read and write this exact schema, so keep it stable):
///
/// ```json
/// {
///   "version": 1,
///   "slots": {
///     "imageGeneration": {
///       "providerKind": "openai-completions",
///       "baseUrl": "https://api.openai.com/v1",
///       "modelId": "gpt-image-1",
///       "apiKeyName": "OPENAI_API_KEY"
///     },
///     "audioTts": { "...": "same shape" },
///     "musicGeneration": { "...": "same shape" },
///     "videoGeneration": { "...": "same shape" },
///     "vision": { "...": "same shape" },
///     "transcription": { "...": "same shape" }
///   }
/// }
/// ```
///
/// Every slot is optional; a missing slot means "use the main connection"
/// (see [resolve]). `apiKeyName` references an env/keychain entry BY NAME —
/// key values are never written to this file. A missing, unreadable, or
/// corrupt file yields an empty store (never crashes boot).
class MediaModelsStore extends ChangeNotifier {
  MediaModelsStore._(this._env);

  /// A store without persistence (tests, widget fallbacks): mutations
  /// notify listeners but nothing is written anywhere.
  MediaModelsStore.inMemory() : _env = null;

  /// File name (under [ExecutionEnv.cwd]) the store persists to.
  static const fileName = 'media_models.json';

  /// Schema version of the JSON envelope; other versions load as empty.
  static const _version = 1;

  /// OpenAI's default base URL, used when a usable endpoint leaves the URL
  /// empty (mirrors the `transcribe_audio` default).
  static const defaultBaseUrl = 'https://api.openai.com/v1';

  /// Default model ids per slot when the user EXPLICITLY opts the slot
  /// into the main connection (`useMainConnection: true`): the chat model
  /// id is wrong for most media APIs, so the OpenAI defaults apply. Slots
  /// absent here (music/video — no OpenAI standard) ride the main model
  /// id, matching the CLI's opt-in behavior. Without the opt-in (or an
  /// override) the slot is UNCONFIGURED — there is no implicit fallback
  /// anymore (gh-1844).
  static const _fallbackModelIds = {
    MediaSlot.imageGeneration: 'gpt-image-1',
    MediaSlot.audioTts: 'tts-1',
    MediaSlot.transcription: 'whisper-1',
  };

  final ExecutionEnv? _env;
  final Map<String, MediaSlotOverride> _slots = {};
  final Map<String, VoiceSessionSettings> _voiceSessions = {};

  /// Loads the store persisted in [env]; a missing, unreadable, or corrupt
  /// file yields an empty store.
  static Future<MediaModelsStore> load(ExecutionEnv env) async {
    final store = MediaModelsStore._(env);
    await store._load();
    return store;
  }

  /// The override for [slot], if any.
  MediaSlotOverride? overrideFor(String slot) => _slots[slot];

  /// Session-scoped voice tuning for the voice agent launched from [sessionId].
  VoiceSessionSettings? voiceSessionSettings(String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) return null;
    return _voiceSessions[sessionId];
  }

  /// Sets (or clears, with null) the session-scoped voice tuning for
  /// [sessionId]. Persisted best effort like the slot overrides.
  Future<void> setVoiceSessionSettings(
    String sessionId,
    VoiceSessionSettings? settings,
  ) async {
    if (sessionId.isEmpty) return;
    if (settings == null || settings.isEmpty) {
      if (_voiceSessions.remove(sessionId) == null) return;
    } else {
      _voiceSessions[sessionId] = settings;
    }
    notifyListeners();
    await _save();
  }

  /// The slot names carrying an override, in [MediaSlot.all] order.
  List<String> get configuredSlots =>
      List.unmodifiable(MediaSlot.all.where(_slots.containsKey));

  /// Sets (or clears, with null) the override for [slot]. Unknown slot
  /// names are ignored — the schema above is the contract. Persistence is
  /// best effort: a failed write must not break the caller.
  Future<void> setOverride(String slot, MediaSlotOverride? override) async {
    if (!MediaSlot.all.contains(slot)) return;
    if (override == null) {
      if (_slots.remove(slot) == null) return;
    } else {
      _slots[slot] = override;
    }
    notifyListeners();
    await _save();
  }

  /// Removes every override.
  Future<void> clear() async {
    if (_slots.isEmpty) return;
    _slots.clear();
    notifyListeners();
    await _save();
  }

  /// Resolves the effective endpoint for [slot].
  ///
  /// gh-1844: without an override the slot is UNCONFIGURED (null) — the
  /// main connection is never an implicit fallback. The main connection
  /// serves the slot only through the EXPLICIT per-slot opt-in
  /// (`useMainConnection: true`), which preserves the pre-gh-1844 fallback
  /// outcome the user already had: the slot's OpenAI default model id (or
  /// the main model id for `vision` and slots without a standard default),
  /// on the main connection's endpoint and key.
  ///
  /// Returns null when the result is not a usable OpenAI-compatible
  /// endpoint (wrong provider kind, or no API key after [resolveKey] ran)
  /// — callers surface an actionable "configure the slot" error.
  Future<MediaEndpoint?> resolve(
    String slot,
    MediaFallback fallback, {
    MediaKeyResolver? resolveKey,
  }) async {
    final override = _slots[slot];
    if (override == null) {
      return null; // UNCONFIGURED — never an implicit fallback
    }
    // Issue #2085: the capability is removed — an unsupported slot serves
    // nothing (the caller surfaces the actionable error).
    if (override.unsupported) return null;
    if (override.useMainConnection) {
      final modelId = slot == MediaSlot.vision
          ? fallback.modelId
          : _fallbackModelIds[slot] ?? fallback.modelId;
      return _usable(
        MediaEndpoint(
          providerKind: fallback.providerKind,
          baseUrl: fallback.baseUrl,
          modelId: modelId,
          apiKey: fallback.apiKey,
          fromOverride: false,
        ),
      );
    }
    // A slot override is its own provider configuration: it NEVER inherits
    // the main connection key. Only the override's named key applies;
    // without one the endpoint is unusable (no key is sent anywhere) —
    // unless the override is DELIBERATELY keyless (gh-2660): the EMPTY key
    // is the intended credential and no secret name is probed.
    var apiKey = '';
    final keyName = override.apiKeyName;
    if (!override.keyless && keyName != null && keyName.isNotEmpty) {
      apiKey = (await resolveKey?.call(keyName)) ?? '';
    }
    return _usable(
      MediaEndpoint(
        providerKind: override.providerKind,
        baseUrl: override.baseUrl,
        modelId: override.modelId,
        apiKey: apiKey,
        fromOverride: true,
        voice: override.voice,
        keyless: override.keyless,
        wire: override.wire,
        voiceSpeed: override.voiceSpeed,
        voiceLanguage: override.voiceLanguage,
        streaming: override.streaming,
      ),
    );
  }

  /// The usability gate every media call shares: an OpenAI-compatible
  /// endpoint with a model id and a credential. MiniMax rides the same
  /// wire format (Bearer + JSON, `/image_generation`, `/v2/video_generation`,
  /// `/v1/music_generation`, `/v1/t2a_v2`) even though its catalog kind
  /// is its own — it must not be dropped here, otherwise the picker
  /// sees MiniMax but every media call fails with "no usable endpoint".
  static MediaEndpoint? _usable(MediaEndpoint endpoint) {
    final ok =
        endpoint.providerKind == 'openai-completions' ||
        endpoint.providerKind == 'minimax';
    if (!ok) return null;
    if (endpoint.modelId.isEmpty) return null;
    // gh-2660: a keyless endpoint's EMPTY credential is intended — the
    // gate refuses only an UNINTENDED empty key.
    if (endpoint.apiKey.isEmpty && !endpoint.keyless) return null;
    return MediaEndpoint(
      providerKind: endpoint.providerKind,
      baseUrl: endpoint.baseUrl.isEmpty ? defaultBaseUrl : endpoint.baseUrl,
      modelId: endpoint.modelId,
      apiKey: endpoint.apiKey,
      fromOverride: endpoint.fromOverride,
      voice: endpoint.voice,
      keyless: endpoint.keyless,
      wire: endpoint.wire,
      voiceSpeed: endpoint.voiceSpeed,
      voiceLanguage: endpoint.voiceLanguage,
    );
  }

  Future<void> _load() async {
    final loadEnv = _env;
    if (loadEnv == null) return;
    try {
      final text = (await loadEnv.readTextFile(
        '${loadEnv.cwd}/$fileName',
      )).valueOrNull;
      if (text == null) return;
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) return;
      if (decoded['version'] != _version) return;
      _slots.clear();
      _voiceSessions.clear();
      final slots = decoded['slots'];
      if (slots is Map) {
        for (final slot in MediaSlot.all) {
          final entry = slots[slot];
          if (entry is Map) {
            _slots[slot] = MediaSlotOverride.fromJson(
              entry.cast<String, dynamic>(),
            );
          }
        }
      }
      final voiceSessions = decoded['voiceSessions'];
      if (voiceSessions is Map) {
        for (final entry in voiceSessions.entries) {
          final value = entry.value;
          if (entry.key is String && value is Map) {
            final settings = VoiceSessionSettings.fromJson(
              value.cast<String, dynamic>(),
            );
            if (!settings.isEmpty) {
              _voiceSessions[entry.key as String] = settings;
            }
          }
        }
      }
    } on Object {
      // Corrupt or incompatible file → keep the current state, never crash.
    }
  }

  Future<void> _save() async {
    final env = _env;
    if (env == null) return;
    try {
      await env.writeFile(
        '${env.cwd}/$fileName',
        jsonEncode({
          'version': _version,
          'slots': {
            for (final entry in _slots.entries) entry.key: entry.value.toJson(),
          },
          if (_voiceSessions.isNotEmpty)
            'voiceSessions': {
              for (final entry in _voiceSessions.entries)
                entry.key: entry.value.toJson(),
            },
        }),
      );
    } on Object {
      // Best effort: a failed write must not break the settings UI.
    }
  }
}

/// Provides the app's [MediaModelsStore] to the widget tree (the settings
/// Media models section) without threading it through every intermediate
/// widget — the [SessionKeysScope] pattern.
class MediaModelsScope extends InheritedNotifier<MediaModelsStore> {
  /// Creates a scope exposing [store].
  const MediaModelsScope({
    super.key,
    required MediaModelsStore store,
    required super.child,
  }) : super(notifier: store);

  /// The nearest store, or `null` outside the app shell (tests).
  static MediaModelsStore? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MediaModelsScope>()?.notifier;
}
