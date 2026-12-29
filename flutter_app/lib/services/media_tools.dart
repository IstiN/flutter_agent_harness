// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;

import 'package:fa/services/aiin_voice_stream.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/media_models_store.dart';

// The tool-name constants live in the fa_ui package (the shared chat
// message tile keys its inline rendering off them); re-exported here so
// existing `media_tools.dart` imports keep working.
import 'package:fa_ui/fa_ui.dart'
    show generateImageToolName, speakToolName, generateMusicToolName;
export 'package:fa_ui/fa_ui.dart'
    show generateImageToolName, speakToolName, generateMusicToolName;

typedef IntStringPair = (int?, String?);
typedef StringStringPair = (String, String);
typedef IntIntPair = (int, int);

/// Directory (relative to the env's working directory) generated media
/// files are saved into so the agent (and JS apps) can reference them with
/// the regular file tools.
const generatedMediaDir = 'generated';

/// One generated media file staged in the sandbox: the env-relative [path],
/// its [bytes], and a human/LLM-facing [detail] (image size, voice, source
/// URL, …) for the result text.
final class GeneratedMediaFile {
  /// Creates a result.
  const GeneratedMediaFile({
    required this.path,
    required this.bytes,
    required this.detail,
  });

  /// Env-relative sandbox path (under [generatedMediaDir]).
  final String path;

  /// The file content.
  final Uint8List bytes;

  /// Extra detail for the result text (e.g. `1024x1024`, `voice "alloy"`).
  final String detail;

  /// JSON form for the `jsr.fa.media.*` bridge (bytes stay host-side — the
  /// app reads the file from the sandbox).
  Map<String, Object?> toBridgeJson() => {
    'path': path,
    'bytes': bytes.length,
    'detail': detail,
  };
}

/// Media generation against the per-modality endpoints configured in
/// [MediaModelsStore] (falling back to the app's main connection).
///
/// Shared by the agent's `generate_image` / `speak` / `generate_music` /
/// `generate_video` tools and the `jsr.fa.media.*` JS bridge so both
/// resolve endpoints identically. The store is (re)loaded per call when none was injected, so
/// edits to `media_models.json` take effect without a reconnect. All
/// failures surface as [StateError] with an actionable, user-readable
/// message (never a bare exception).
typedef _SpeechAudio = ({Uint8List bytes, String extension});

final class _SpeechCachePlan {
  const _SpeechCachePlan({
    required this.usedVoice,
    required this.key,
    required this.possibleExtensions,
    required this.google,
    required this.managed,
    required this.trimmed,
  });

  final String? usedVoice;
  final String key;
  final List<String> possibleExtensions;
  final bool google;
  final bool managed;
  final String trimmed;
}

final class MediaGateway {
  /// Creates a gateway over [env]. [_fallback] supplies the main
  /// connection's endpoint details (called per request, so provider
  /// switches are picked up). [_httpClient] is injectable for tests.
  MediaGateway({
    required this.env,
    required this._fallback,
    this._store,
    this._resolveKey,
    this._httpClient,
    this._ainWsConnector,
    this._videoPollInterval = const Duration(seconds: 3),
    this._videoPollTimeout = const Duration(minutes: 4),
  });

  /// The sandbox filesystem generated files land in.
  final ExecutionEnv env;

  final MediaFallback Function() _fallback;
  final MediaModelsStore? _store;
  final MediaKeyResolver? _resolveKey;
  final http.Client? _httpClient;

  /// Optional WebSocket connector override for AIIN streaming voice tests.
  final AiinWsConnector? _ainWsConnector;

  /// Persistent AIIN TTS WebSockets reused across live voice replies.
  /// Two slots preserve sentence prefetch concurrency while still keeping
  /// the handshake out of sequential replies.
  final List<AiinTtsSession> _ainTtsSessions = [];
  String? _ainTtsSessionKey;
  int _ainTtsSessionCursor = 0;

  /// Public accessor for the live-text voice path: returns a persistent
  /// AIIN TTS session for [endpoint] (created/reused).
  AiinTtsSession ainTtsSessionFor(MediaEndpoint endpoint) =>
      _ainTtsSessionFor(endpoint);

  AiinTtsSession _ainTtsSessionFor(MediaEndpoint endpoint) {
    final key = '${endpoint.baseUrl}\n${endpoint.modelId}\n${endpoint.apiKey}';
    if (_ainTtsSessionKey != key) {
      for (final session in _ainTtsSessions) {
        unawaited(session.close());
      }
      _ainTtsSessions.clear();
      _ainTtsSessionKey = key;
    }
    for (final session in _ainTtsSessions) {
      if (session.isIdle) return session;
    }
    if (_ainTtsSessions.length < 2) {
      final created = AiinTtsSession(
        baseUrl: endpoint.baseUrl,
        apiKey: endpoint.apiKey,
        modelId: endpoint.modelId,
        connector: _ainWsConnector,
      );
      _ainTtsSessions.add(created);
      return created;
    }
    final session =
        _ainTtsSessions[_ainTtsSessionCursor++ % _ainTtsSessions.length];
    return session;
  }

  /// Opens the persistent AIIN TTS WebSocket ahead of the first voice
  /// reply (voice call start) so the WS/TLS handshake overlaps the user's
  /// speech. Best effort — failures retry lazily in [speakStream].
  Future<void> prewarmAiinTtsSession(
    MediaEndpoint endpoint, {
    String? voice,
  }) async {
    if (!useAiinTtsStreamEndpoint(endpoint)) return;
    await _ainTtsSessionFor(endpoint).prewarm(voice: voice);
  }

  /// Closes the persistent AIIN TTS WebSockets (voice call end / provider
  /// switch); the next live synthesis reconnects lazily.
  Future<void> closeAiinTtsSession() async {
    final sessions = List<AiinTtsSession>.of(_ainTtsSessions);
    _ainTtsSessions.clear();
    _ainTtsSessionKey = null;
    _ainTtsSessionCursor = 0;
    for (final session in sessions) {
      await session.close();
    }
  }

  /// Shared HTTP override for another media consumer (notably the live
  /// inspect_image resolver). Null retains the standard per-call client.
  http.Client? get httpClient => _httpClient;

  /// How often [generateVideo] polls the job status (injectable for tests).
  final Duration _videoPollInterval;

  /// How long [generateVideo] waits for a job before failing (injectable
  /// for tests).
  final Duration _videoPollTimeout;

  /// Resolves the endpoint for [slot] (see [MediaModelsStore.resolve]);
  /// null when no usable endpoint exists.
  Future<MediaEndpoint?> endpointFor(String slot) async {
    final store = _store ?? await MediaModelsStore.load(env);
    return store.resolve(slot, _fallback(), resolveKey: _resolveKey);
  }

  /// Generates an image on the [MediaSlot.imageGeneration] endpoint
  /// (OpenAI-compatible `POST /images/generations`, `b64_json` response;
  /// providers that answer with a URL are fetched instead) and saves the
  /// PNG into [generatedMediaDir].
  Future<GeneratedMediaFile> generateImage({
    required String prompt,
    String? size,
    String? aspectRatio,
    String? resolution,
    String? quality,
    String? model,
    Map<String, Object?>? parameters,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) throw StateError('prompt is required');
    final endpoint = await _requireEndpoint(MediaSlot.imageGeneration);
    if (_isGoogleEndpoint(endpoint)) {
      throw StateError(
        'Image generation is not supported for the Google provider yet — '
        'point the imageGeneration slot at an OpenAI-compatible endpoint.',
      );
    }
    final usedModel = _overrideOrEndpointModel(model, endpoint.modelId);
    final body = <String, Object?>{
      ...?parameters,
      'model': usedModel,
      'prompt': trimmed,
      'n': parameters?['n'] ?? 1,
      'response_format': parameters?['response_format'] ?? 'b64_json',
      ..._imageOptionalFields(
        size: size,
        aspectRatio: aspectRatio,
        resolution: resolution,
        quality: quality,
      ),
    };
    final decoded = await _postJson(
      endpoint,
      '/images/generations',
      body,
      what: 'Image generation',
    );
    final first = _firstDataEntry(decoded, what: 'Image generation');
    final bytes = await _payloadBytes(first, endpoint, what: 'Image');
    return _save('image', 'png', bytes, detail: size ?? 'default size');
  }

  /// Synthesizes speech on the [MediaSlot.audioTts] endpoint
  /// (OpenAI-compatible `POST /audio/speech`, binary mp3 response) and
  /// saves it into [generatedMediaDir]. A Google (`generativelanguage`)
  /// endpoint speaks the native Gemini TTS protocol instead:
  /// `POST /models/{model}:generateContent` with `x-goog-api-key`, answering
  /// base64 LINEAR16 PCM (24 kHz mono) that is wrapped in a WAV header and
  /// saved as `.wav`.
  ///
  /// The voice resolves in order: an explicit [voice] argument, the slot
  /// override's configured voice, then `alloy` (`Kore` on Google endpoints).
  Future<GeneratedMediaFile> speak({
    required String text,
    String? voice,
    String? model,
    Map<String, Object?>? parameters,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) throw StateError('text is required');
    final endpoint = await _requireEndpoint(MediaSlot.audioTts);
    final argument = voice?.trim();
    final configured = endpoint.voice?.trim();
    final usedModel = _overrideOrEndpointModel(model, endpoint.modelId);
    if (useAiinTtsStreamEndpoint(endpoint)) {
      final usedVoice = aiinVoiceName(
        (argument != null && argument.isNotEmpty) ? argument : configured,
      );
      final audio = await _synthesizeAiinSpeech(endpoint, trimmed, usedVoice);
      return _save(
        'speech',
        audio.extension,
        audio.bytes,
        detail: 'voice "$usedVoice"',
      );
    }
    if (_isGoogleEndpoint(endpoint)) {
      return _speakGoogle(
        endpoint,
        trimmed,
        _resolveVoice(argument, configured, 'Kore'),
      );
    }
    if (_isManagedSpeechAlias(endpoint) || _isManagedSpeechModelId(usedModel)) {
      return _speakManaged(endpoint, trimmed, argument, usedModel, parameters);
    }
    return _speakOpenAi(
      endpoint,
      trimmed,
      _resolveVoice(argument, configured, 'alloy'),
      usedModel,
      parameters,
    );
  }

  Future<GeneratedMediaFile> _speakManaged(
    MediaEndpoint endpoint,
    String text,
    String? argument,
    String usedModel,
    Map<String, Object?>? parameters,
  ) async {
    // Managed alias: leave `voice` empty; the server routes the default
    // voice for its upstream (a saved/argument voice may be invalid there).
    final response = await _postSpeech(
      endpoint,
      text,
      '',
      managed: true,
      model: usedModel,
      parameters: parameters,
    );
    final audio = _managedSpeechAudio(response);
    return _save(
      'speech',
      audio.extension,
      audio.bytes,
      detail: 'voice "auto"',
    );
  }

  Future<GeneratedMediaFile> _speakOpenAi(
    MediaEndpoint endpoint,
    String text,
    String usedVoice,
    String usedModel,
    Map<String, Object?>? parameters,
  ) async {
    final response = await _postSpeech(
      endpoint,
      text,
      usedVoice,
      model: usedModel,
      parameters: parameters,
    );
    final audio = _speechAudioFromResponse(response);
    return _save(
      'speech',
      audio.extension,
      audio.bytes,
      detail: 'voice "$usedVoice"',
    );
  }

  static String _overrideOrEndpointModel(String? model, String fallback) =>
      (model != null && model.trim().isNotEmpty) ? model.trim() : fallback;

  static bool _isManagedSpeechModelId(String model) =>
      _isManagedSpeechAliasId(model);

  static bool _isManagedSpeechAliasId(String model) {
    final normalized = model.trim().toLowerCase();
    return normalized == 'aiin/aiin_speech' ||
        normalized == 'ain/aiin_speech' ||
        normalized == 'aiin/ain_speech' ||
        normalized == 'ain/ain_speech' ||
        normalized == 'aiin_speech' ||
        normalized == 'ain_speech';
  }

  static Map<String, Object?> _imageOptionalFields({
    String? size,
    String? aspectRatio,
    String? resolution,
    String? quality,
  }) => <String, Object?>{
    if (size != null && size.trim().isNotEmpty) 'size': size.trim(),
    if (aspectRatio != null && aspectRatio.trim().isNotEmpty)
      'aspect_ratio': aspectRatio.trim(),
    if (resolution != null && resolution.trim().isNotEmpty)
      'resolution': resolution.trim(),
    if (quality != null && quality.trim().isNotEmpty) 'quality': quality.trim(),
  };

  /// Streams speech as playable audio chunks for the live voice path.
  ///
  /// Requests OpenRouter/OpenAI-compatible `response_format: "pcm"`, reads
  /// the chunked response to completion, wraps the raw PCM (16-bit, 24 kHz
  /// mono by default) into one WAV container and yields that single playable
  /// chunk. Per-chunk playback through `audioplayers` adds a set_source gap
  /// (~100 ms) at every boundary, which makes speech sound choppy; sentence
  /// level prefetching keeps consecutive sentences overlapping instead.
  /// Non-PCM responses and cached clips are yielded as one chunk too.
  /// Caches the full WAV under `generated/tts/`.
  Stream<Uint8List> speakStream({
    required String text,
    String? voice,
    bool liveChunks = false,
  }) async* {
    final trimmed = text.trim();
    if (trimmed.isEmpty) throw StateError('text is required');
    final endpoint = await _requireEndpoint(MediaSlot.audioTts);
    final plan = _speechCachePlan(endpoint, trimmed, voice);
    final dir = '$generatedMediaDir/tts';
    final cached = await _readCachedSpeech(
      dir,
      plan.key,
      plan.possibleExtensions,
      plan.usedVoice,
    );
    if (cached != null) {
      _logSpeechCacheHit(endpoint, cached.bytes);
      yield cached.bytes;
      return;
    }
    if (useAiinTtsStreamEndpoint(endpoint)) {
      final usedVoice = _speechVoiceFor(voice, endpoint);
      if (liveChunks) {
        yield* _speakAiinLive(endpoint, trimmed, usedVoice);
        return;
      }
      final audio = await _synthesizeAiinSpeech(endpoint, trimmed, usedVoice);
      await _cacheSpeechBytes(dir, plan.key, audio.extension, audio.bytes);
      yield audio.bytes;
      return;
    }
    if (plan.google) {
      final file = await speakCached(text: trimmed, voice: voice);
      yield file.bytes;
      return;
    }
    if (plan.managed) {
      yield* _speakManagedSpeech(endpoint, trimmed, plan, dir);
      return;
    }
    yield* _speakHttpSpeech(endpoint, trimmed, plan, dir);
  }

  void _logSpeechCacheHit(MediaEndpoint endpoint, Uint8List bytes) {
    if (!useAiinTtsStreamEndpoint(endpoint)) return;
    debugPrint(
      '[voice] AIIN TTS stream cache hit model=${endpoint.modelId} '
      'bytes=${bytes.length}',
    );
  }

  String? _speechVoiceFor(String? voice, MediaEndpoint endpoint) =>
      (voice != null && voice.trim().isNotEmpty) ? voice.trim() : endpoint.voice;

  Stream<Uint8List> _speakAiinLive(
    MediaEndpoint endpoint,
    String trimmed,
    String? usedVoice,
  ) async* {
    final watch = Stopwatch()..start();
    var frames = 0;
    var pcmBytes = 0;
    debugPrint(
      '[voice] AIIN TTS live endpoint model=${endpoint.modelId} '
      'voice=${usedVoice ?? '-'} chars=${trimmed.length}',
    );
    const firstBatchBytes = 24 * 1024;
    final firstBatch = BytesBuilder(copy: false);
    var chunks = 0;
    await for (final pcm in _ainTtsSessionFor(
      endpoint,
    ).synthesize(trimmed, voice: usedVoice)) {
      frames++;
      pcmBytes += pcm.length;
      if (chunks == 0 && firstBatch.length + pcm.length < firstBatchBytes) {
        firstBatch.add(pcm);
        continue;
      }
      if (chunks == 0) {
        final batch = <int>[...firstBatch.takeBytes(), ...pcm];
        chunks++;
        yield _wrapPcmInWav(
          Uint8List.fromList(batch),
          sampleRate: 24000,
          channels: 1,
        );
        continue;
      }
      chunks++;
      yield _wrapPcmInWav(pcm, sampleRate: 24000, channels: 1);
    }
    if (chunks == 0 && firstBatch.isNotEmpty) {
      chunks++;
      yield _wrapPcmInWav(
        firstBatch.takeBytes(),
        sampleRate: 24000,
        channels: 1,
      );
    }
    if (chunks == 0) {
      throw StateError('AIIN TTS returned no audio');
    }
    debugPrint(
      '[voice] AIIN TTS live done ms=${watch.elapsedMilliseconds} '
      'frames=$frames chunks=$chunks pcm_bytes=$pcmBytes',
    );
  }

  Stream<Uint8List> _speakManagedSpeech(
    MediaEndpoint endpoint,
    String trimmed,
    dynamic plan,
    String dir,
  ) async* {
    final response = await _postSpeech(
      endpoint,
      trimmed,
      plan.usedVoice ?? '',
      managed: true,
    );
    final audio = _managedSpeechAudio(response);
    await _cacheSpeechBytes(dir, plan.key, audio.extension, audio.bytes);
    yield audio.bytes;
  }

  Stream<Uint8List> _speakHttpSpeech(
    MediaEndpoint endpoint,
    String trimmed,
    dynamic plan,
    String dir,
  ) async* {
    final client = _httpClient ?? http.Client();
    try {
      final response = await _openSpeechWithFallback(
        client,
        endpoint,
        trimmed,
        plan.usedVoice,
      );
      final contentType = (response.headers['content-type'] ?? '')
          .toLowerCase();
      if (!_isPcmContentType(contentType)) {
        final bytes = await _readResponseBytes(response);
        final audio = (bytes: bytes, extension: _speechExtensionFor(bytes));
        await _cacheSpeechBytes(dir, plan.key, audio.extension, audio.bytes);
        yield audio.bytes;
        return;
      }
      yield await _readPcmWav(response, contentType, dir, plan);
    } finally {
      if (_httpClient == null) client.close();
    }
  }

  Future<http.StreamedResponse> _openSpeechWithFallback(
    http.Client client,
    MediaEndpoint endpoint,
    String trimmed,
    String? usedVoice,
  ) async {
    http.StreamedResponse? response;
    String? lastError;
    for (final format in const ['pcm', 'wav', 'mp3']) {
      response = await _openSpeechStream(
        client,
        endpoint,
        trimmed,
        usedVoice,
        managed: false,
        format: format,
      );
      if (response.statusCode == 200) return response;
      lastError = await response.stream.bytesToString();
      if (response.statusCode != 400) {
        throw StateError(
          'Speech synthesis failed (HTTP ${response.statusCode}): '
          '$lastError',
        );
      }
    }
    throw StateError('Speech synthesis failed: ${lastError ?? 'unknown'}');
  }

  bool _isPcmContentType(String contentType) =>
      contentType.startsWith('audio/pcm') ||
      contentType.contains('audio/l16') ||
      contentType.contains('linear16');

  int _contentTypeInt(String contentType, String key, int fallback) =>
      int.tryParse(RegExp('$key=(\d+)').firstMatch(contentType)?.group(1) ?? '') ??
      fallback;

  Future<Uint8List> _readPcmWav(
    http.StreamedResponse response,
    String contentType,
    String dir,
    dynamic plan,
  ) async {
    final rate = _contentTypeInt(contentType, 'rate', 24000);
    final channels = _contentTypeInt(contentType, 'channels', 1);
    final all = BytesBuilder(copy: false);
    await for (final part in response.stream) {
      if (part.isNotEmpty) all.add(part);
    }
    final fullWav = _wrapPcmInWav(
      all.takeBytes(),
      sampleRate: rate,
      channels: channels,
    );
    await _cacheSpeechBytes(dir, plan.key, 'wav', fullWav);
    return fullWav;
  }

  Future<http.StreamedResponse> _openSpeechStream(
    http.Client client,
    MediaEndpoint endpoint,
    String text,
    String? voice, {
    required bool managed,
    required String format,
  }) async {
    final payload = <String, Object?>{
      'model': endpoint.modelId,
      'input': text,
      'response_format': format,
    };
    if (managed) {
      if (voice != null && voice.isNotEmpty) payload['voice'] = voice;
    } else {
      payload['voice'] = voice ?? '';
    }
    if (isAiinVoiceHost(endpoint.baseUrl)) {
      payload['stress_mode'] = aiinBlueTtsStressMode;
    }
    final request =
        http.Request('POST', Uri.parse('${endpoint.baseUrl}/audio/speech'))
          ..headers.addAll({
            ..._authHeaders(endpoint),
            'content-type': 'application/json',
          })
          ..body = jsonEncode(payload);
    return client.send(request);
  }

  Future<Uint8List> _readResponseBytes(http.StreamedResponse response) async {
    final builder = BytesBuilder(copy: false);
    await for (final part in response.stream) {
      builder.add(part);
    }
    return builder.takeBytes();
  }

  Future<void> _cacheSpeechBytes(
    String dir,
    String key,
    String extension,
    Uint8List bytes,
  ) async {
    try {
      await _ensureGeneratedDir(dir);
      await env.writeBinaryFile('$dir/$key.$extension', bytes);
      AppAnalytics.instance.mediaGenerated('speak');
    } on Object {
      // Caching is best effort: streamed playback already reached the user.
    }
  }

  /// Synthesizes speech and caches the audio under `generated/tts/`.
  ///
  /// The cache key covers the endpoint, model, voice and text, so speaking
  /// the same chat message or text file twice reuses the stored audio file
  /// instead of calling the TTS endpoint again. Used by the UI «speak»
  /// affordances (chat messages, Files previews).
  Future<GeneratedMediaFile> speakCached({
    required String text,
    String? voice,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) throw StateError('text is required');
    final endpoint = await _requireEndpoint(MediaSlot.audioTts);
    final plan = _speechCachePlan(endpoint, trimmed, voice);
    final dir = '$generatedMediaDir/tts';
    final cached = await _readCachedSpeech(
      dir,
      plan.key,
      plan.possibleExtensions,
      plan.usedVoice,
    );
    if (cached != null) return cached;
    final audio = await _synthesizeSpeech(endpoint, trimmed, plan);
    final path = '$dir/${plan.key}.${audio.extension}';
    await _ensureGeneratedDir(dir);
    final result = await env.writeBinaryFile(path, audio.bytes);
    if (result.isErr) {
      throw StateError(
        'Could not store the generated file: ${result.errorOrNull!.message}',
      );
    }
    AppAnalytics.instance.mediaGenerated('speak');
    return GeneratedMediaFile(
      path: path,
      bytes: audio.bytes,
      detail: 'voice "${plan.usedVoice ?? 'auto'}"',
    );
  }

  _SpeechCachePlan _speechCachePlan(
    MediaEndpoint endpoint,
    String trimmed,
    String? voice,
  ) {
    final argument = voice?.trim();
    final configured = endpoint.voice?.trim();
    final google = _isGoogleEndpoint(endpoint);
    final managed = _isManagedSpeechAlias(endpoint);
    // Ignore a saved OpenAI-style voice on the managed alias: the server
    // routes by upstream (Gemini wants Kore, Qwen wants serena, …) and a
    // stale `alloy` is exactly what made the Gemini leg answer 400.
    // The managed alias routes server-side and its default voice depends on
    // the upstream; a saved voice from another TTS model can be invalid, so
    // the alias always goes voice-less (the server picks the default).
    const String? configuredUsable = null;
    final usedVoice = managed
        ? null
        : _speechCacheVoice(
            argument,
            configured,
            configuredUsable,
            google,
            managed,
          );
    final key = sha256
        .convert(
          utf8.encode(
            '${endpoint.baseUrl}|${endpoint.modelId}|${usedVoice ?? ''}|'
            '${google
                ? 'google'
                : managed
                ? 'managed'
                : 'openai'}|$trimmed',
          ),
        )
        .toString();
    final possibleExtensions = managed
        ? const ['wav', 'mp3', 'ogg', 'flac']
        : const ['wav', 'mp3'];
    return _SpeechCachePlan(
      usedVoice: usedVoice,
      key: key,
      possibleExtensions: possibleExtensions,
      google: google,
      managed: managed,
      trimmed: trimmed,
    );
  }

  String? _speechCacheVoice(
    String? argument,
    String? configured,
    String? configuredUsable,
    bool google,
    bool managed,
  ) => managed
      ? null
      : _resolveVoice(argument, configured, google ? 'Kore' : 'alloy');

  Future<GeneratedMediaFile?> _readCachedSpeech(
    String dir,
    String key,
    List<String> possibleExtensions,
    String? usedVoice,
  ) async {
    for (final extension in possibleExtensions) {
      final path = '$dir/$key.$extension';
      final existing = await env.readBinaryFile(path);
      final cached = existing.valueOrNull;
      if (cached != null) {
        return GeneratedMediaFile(
          path: path,
          bytes: cached,
          detail: 'voice "${usedVoice ?? 'auto'}" (cached)',
        );
      }
    }
    return null;
  }

  /// AIIN streaming TTS (`/v1/text-to-speech/stream`): `text.delta` /
  /// `text.done`, binary PCM16 24 kHz frames → one playable WAV.
  Future<_SpeechAudio> _synthesizeAiinSpeech(
    MediaEndpoint endpoint,
    String text,
    String? voice,
  ) async {
    debugPrint(
      '[voice] AIIN TTS stream endpoint model=${endpoint.modelId} '
      'voice=${voice ?? '-'} chars=${text.length}',
    );
    final watch = Stopwatch()..start();
    final builder = BytesBuilder(copy: false);
    var frames = 0;
    await for (final chunk in aiinSynthesizeStream(
      text: text,
      baseUrl: endpoint.baseUrl,
      apiKey: endpoint.apiKey,
      modelId: endpoint.modelId,
      voice: voice,
      connector: _ainWsConnector,
    )) {
      frames++;
      builder.add(chunk);
    }
    final pcm = builder.takeBytes();
    if (pcm.isEmpty) {
      debugPrint('[voice] AIIN TTS stream empty model=${endpoint.modelId}');
      throw StateError('AIIN TTS returned no audio');
    }
    debugPrint(
      '[voice] AIIN TTS stream done ms=${watch.elapsedMilliseconds} '
      'frames=$frames pcm_bytes=${pcm.length}',
    );
    return (
      bytes: _wrapPcmInWav(pcm, sampleRate: 24000, channels: 1),
      extension: 'wav',
    );
  }

  Future<_SpeechAudio> _synthesizeSpeech(
    MediaEndpoint endpoint,
    String text,
    _SpeechCachePlan plan,
  ) async {
    if (useAiinTtsStreamEndpoint(endpoint)) {
      return _synthesizeAiinSpeech(
        endpoint,
        text,
        plan.usedVoice ?? endpoint.voice,
      );
    }
    if (plan.google) {
      return (
        bytes: await _speakGoogleBytes(
          endpoint,
          plan.trimmed,
          plan.usedVoice ?? 'Kore',
        ),
        extension: 'wav',
      );
    }
    final response = await _postSpeech(
      endpoint,
      text,
      plan.usedVoice ?? '',
      managed: plan.managed,
    );
    if (plan.managed) return _managedSpeechAudio(response);
    return _speechAudioFromResponse(response);
  }

  /// Sniffs the response container (wrapping raw PCM in WAV); shared by the
  /// OpenAI-compatible speech paths so wav/pcm-only providers are saved with
  /// an honest extension.
  static _SpeechAudio _speechAudioFromResponse(http.Response response) {
    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    if (contentType.startsWith('audio/pcm') ||
        contentType.contains('audio/l16') ||
        contentType.contains('linear16')) {
      return (bytes: _wrapPcmInWav(response.bodyBytes), extension: 'wav');
    }
    return (
      bytes: response.bodyBytes,
      extension: _speechExtensionFor(response.bodyBytes),
    );
  }

  Future<void> _ensureGeneratedDir(String dir) async {
    final dirResult = await env.createDir(dir);
    if (dirResult.isErr) {
      throw StateError(
        'Could not create $dir: ${dirResult.errorOrNull!.message}',
      );
    }
  }

  /// Whether [endpoint] is AIIN's managed speech alias, whose server-side
  /// router chooses per-upstream default voice/format when the request
  /// leaves them unset.
  static bool _isManagedSpeechAlias(MediaEndpoint endpoint) =>
      _isManagedSpeechAliasId(endpoint.modelId);

  /// Normalizes a managed-alias audio response: raw `audio/pcm` (the
  /// OpenRouter default when no format is requested, e.g. Fish Audio legs)
  /// is wrapped into a playable WAV; otherwise the container is sniffed.
  static _SpeechAudio _managedSpeechAudio(http.Response response) {
    final contentType = (response.headers['content-type'] ?? '').toLowerCase();
    final raw = response.bodyBytes;
    if (contentType.startsWith('audio/pcm') ||
        contentType.contains('audio/l16') ||
        contentType.contains('linear16')) {
      return (bytes: _wrapPcmInWav(raw), extension: 'wav');
    }
    return (bytes: raw, extension: _speechExtensionFor(raw));
  }

  /// Sniffs the audio container from the first bytes so managed alias
  /// responses (Gemini wav vs Qwen mp3) land with the honest extension.
  @visibleForTesting
  static String speechExtensionFor(Uint8List bytes) =>
      _speechExtensionFor(bytes);

  static String _speechExtensionFor(Uint8List bytes) {
    if (bytes.length >= 12 && _startsWithAscii(bytes, 'RIFF')) return 'wav';
    if (_startsWithAscii(bytes, 'OggS')) return 'ogg';
    if (_startsWithAscii(bytes, 'fLaC')) return 'flac';
    return 'mp3';
  }

  static bool _startsWithAscii(Uint8List bytes, String prefix) {
    if (bytes.length < prefix.length) return false;
    for (var i = 0; i < prefix.length; i++) {
      if (bytes[i] != prefix.codeUnitAt(i)) return false;
    }
    return true;
  }

  /// Resolves the TTS voice: an explicit [argument], else the slot's
  /// configured [configured] voice, else [fallback].
  static String _resolveVoice(
    String? argument,
    String? configured,
    String fallback,
  ) {
    if (argument != null && argument.isNotEmpty) return argument;
    if (configured != null && configured.isNotEmpty) return configured;
    return fallback;
  }

  /// Posts the OpenAI-compatible `POST /audio/speech` request for [text]
  /// with [voice] and validates the HTTP status (200 expected), answering
  /// the raw mp3 response. Closes the client when it is self-owned.
  Future<http.Response> _postSpeech(
    MediaEndpoint endpoint,
    String text,
    String voice, {
    bool managed = false,
    String? model,
    Map<String, Object?>? parameters,
  }) async {
    final client = _httpClient ?? http.Client();
    Future<http.Response> post(String format) {
      final payload = <String, Object?>{
        ...?parameters,
        'model': model ?? endpoint.modelId,
        'input': text,
        if (isAiinVoiceHost(endpoint.baseUrl))
          'stress_mode': aiinBlueTtsStressMode,
      };
      if (managed) {
        // Leave voice empty for the managed alias: server-side default.
      } else {
        payload['voice'] = voice;
        payload['response_format'] = format;
      }
      return client.post(
        Uri.parse('${endpoint.baseUrl}/audio/speech'),
        headers: {
          ..._authHeaders(endpoint),
          'content-type': 'application/json',
        },
        body: jsonEncode(payload),
      );
    }

    final http.Response response;
    try {
      if (managed) {
        response = await post('');
      } else {
        final preferred = parameters?['response_format']?.toString() ?? 'mp3';
        final formats = <String>[
          preferred,
          for (final candidate in const ['wav', 'pcm', 'mp3'])
            if (candidate != preferred) candidate,
        ];
        http.Response? last;
        String? lastBody;
        for (final format in formats) {
          last = await post(format);
          if (last.statusCode == 200) break;
          lastBody = last.body.trim();
          if (last.statusCode != 400 ||
              !lastBody.toLowerCase().contains('response_format')) {
            throw StateError(
              'Speech synthesis failed (HTTP ${last.statusCode}): $lastBody',
            );
          }
        }
        if (last == null || last.statusCode != 200) {
          throw StateError(
            'Speech synthesis failed (HTTP ${last?.statusCode ?? 0}): '
            '${lastBody ?? 'unknown'}',
          );
        }
        response = last;
      }
    } finally {
      if (_httpClient == null) client.close();
    }
    if (response.statusCode != 200) {
      throw StateError(
        'Speech synthesis failed (HTTP ${response.statusCode}): '
        '${response.body.trim()}',
      );
    }
    return response;
  }

  /// The Google-native speech path (see [speak]): Gemini TTS over
  /// `generateContent`, PCM wrapped as WAV.
  Future<GeneratedMediaFile> _speakGoogle(
    MediaEndpoint endpoint,
    String text,
    String voice,
  ) async {
    final bytes = await _speakGoogleBytes(endpoint, text, voice);
    return _save('speech', 'wav', bytes, detail: 'voice "$voice"');
  }

  /// Raw Gemini TTS synthesis: `generateContent` answering base64 LINEAR16
  /// PCM that is wrapped in a WAV header. Shared by [speak] and
  /// [speakCached].
  Future<Uint8List> _speakGoogleBytes(
    MediaEndpoint endpoint,
    String text,
    String voice,
  ) async {
    final decoded = await _postJson(
      endpoint,
      '/models/${endpoint.modelId}:generateContent',
      {
        'contents': [
          {
            'parts': [
              {'text': text},
            ],
          },
        ],
        'generationConfig': {
          'responseModalities': ['AUDIO'],
          'speechConfig': {
            'voiceConfig': {
              'prebuiltVoiceConfig': {'voiceName': voice},
            },
          },
        },
      },
      what: 'Speech synthesis',
      googleApiKey: true,
    );
    final pcm = _googleInlineAudioBytes(decoded, what: 'Speech synthesis');
    return _wrapPcmInWav(pcm);
  }

  /// Generates music on the [MediaSlot.musicGeneration] endpoint and saves
  /// the audio into [generatedMediaDir].
  ///
  /// Music generation is NOT an OpenAI standard, so the endpoint is
  /// user-configured and must conform to an OpenAI-images-style contract:
  /// `POST {baseUrl}/music/generations` with `{model, prompt, duration}`
  /// answering `{data: [{b64_json | url}]}` (audio bytes base64-encoded, or
  /// a URL to fetch). A Google (`generativelanguage`) endpoint instead gets
  /// `POST {baseUrl}/interactions` with `{model, input}`; the base64 audio
  /// is deep-searched in the response. Without a configured slot the call
  /// fails with an actionable error — there is no main-connection fallback.
  Future<GeneratedMediaFile> generateMusic({
    required String prompt,
    int? seconds,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) throw StateError('prompt is required');
    final endpoint = await _requireEndpoint(MediaSlot.musicGeneration);
    final duration = seconds == null || seconds < 1 ? 30 : seconds;
    if (_isGoogleEndpoint(endpoint)) {
      final decoded = await _postJson(
        endpoint,
        '/interactions',
        {'model': endpoint.modelId, 'input': trimmed},
        what: 'Music generation',
        googleApiKey: true,
      );
      final b64 = _deepFindAudioBase64(decoded);
      if (b64 == null) {
        throw StateError('Music generation returned no audio payload.');
      }
      return _save(
        'music',
        'mp3',
        base64Decode(b64),
        detail: '$duration s requested',
      );
    }
    final decoded = await _postJson(endpoint, '/music/generations', {
      'model': endpoint.modelId,
      'prompt': trimmed,
      'duration': duration,
    }, what: 'Music generation');
    final first = _firstDataEntry(decoded, what: 'Music generation');
    final bytes = await _payloadBytes(first, endpoint, what: 'Music');
    // Some providers return WAV/PCM (Lyria) while others return MP3 — keep
    // the saved extension in sync with the actual bytes so playback works.
    final ext =
        bytes.length >= 4 &&
            bytes[0] == 0x52 &&
            bytes[1] == 0x49 &&
            bytes[2] == 0x46 &&
            bytes[3] == 0x46
        ? 'wav'
        : 'mp3';
    return _save('music', ext, bytes, detail: '$duration s requested');
  }

  /// Generates a video clip on the [MediaSlot.videoGeneration] endpoint and
  /// saves the mp4 into [generatedMediaDir].
  ///
  /// Video generation is asynchronous, so the endpoint must follow the
  /// OpenAI/OpenRouter videos contract: `POST {baseUrl}/videos` with
  /// `{model, prompt, duration?, size?}` answers a job `{id, status}`
  /// (200 or 202 Accepted); the job is polled at its `polling_url` (or
  /// `GET {baseUrl}/videos/{id}`) every [videoPollInterval] until a
  /// terminal status — `completed` downloads the mp4 (from the job's
  /// `unsigned_urls`/`url` when present, otherwise
  /// `GET {baseUrl}/videos/{id}/content`), `failed`/`cancelled`/`expired`
  /// is an error — giving up after [videoPollTimeout]. [cancelToken] aborts
  /// the wait between polls. Without a configured slot the call fails with
  /// an actionable error — there is no main-connection fallback.
  Future<GeneratedMediaFile> generateVideo({
    required String prompt,
    int? seconds,
    String? size,
    String? resolution,
    String? aspectRatio,
    String? model,
    Map<String, Object?>? parameters,
    CancelToken? cancelToken,
  }) async {
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) throw StateError('prompt is required');
    final endpoint = await _requireEndpoint(MediaSlot.videoGeneration);
    cancelToken?.throwIfCancelled();
    if (_isGoogleEndpoint(endpoint)) {
      throw StateError(
        'Video generation is not supported for the Google provider yet — '
        'point the videoGeneration slot at an OpenAI-compatible endpoint.',
      );
    }
    // MiniMax rides its own async contract (V2 /video_generation with
    // polling at /query/video_generation) — dispatch on the baseUrl
    // marker, same shape as MiniMaxImageDialect in the CLI's
    // generate_video.dart. The OpenAI /videos path stays as the
    // fallback for every other provider.
    if (endpoint.baseUrl.contains('minimax')) {
      return _generateMiniMaxVideo(
        endpoint: endpoint,
        prompt: trimmed,
        seconds: seconds,
        size: size,
        cancelToken: cancelToken,
      );
    }
    final (usedSeconds, usedSize) = _normalizedVideoOptions(seconds, size);
    final usedModel = (model != null && model.trim().isNotEmpty)
        ? model.trim()
        : endpoint.modelId;
    final created = await _postJson(
      endpoint,
      '/videos',
      {
        ...?parameters,
        'model': usedModel,
        'prompt': trimmed,
        'duration': ?usedSeconds,
        'size': ?usedSize,
        if (resolution != null && resolution.trim().isNotEmpty)
          'resolution': resolution.trim(),
        if (aspectRatio != null && aspectRatio.trim().isNotEmpty)
          'aspect_ratio': aspectRatio.trim(),
      },
      what: 'Video generation',
      okStatuses: const {200, 202},
    );
    final jobId = _videoJobId(created);
    final pollUri = _videoJobPollUri(created, endpoint, jobId);
    final deadline = DateTime.now().add(_videoPollTimeout);
    final job = await _pollVideoJob(
      pollUri,
      endpoint,
      jobId,
      deadline,
      cancelToken,
    );
    final bytes = await _videoBytes(job, endpoint, jobId);
    return _save(
      'video',
      'mp4',
      bytes,
      detail: _videoSaveDetail(usedSeconds, usedSize),
    );
  }

  /// Normalizes optional video options: `seconds` must be positive and
  /// `size` non-blank — otherwise both fall back to provider defaults
  /// (null = omit from the request).
  static IntStringPair _normalizedVideoOptions(int? seconds, String? size) => (
    seconds != null && seconds > 0 ? seconds : null,
    size != null && size.trim().isNotEmpty ? size.trim() : null,
  );

  /// Job id from a video-creation response; errors when absent since the
  /// poll loop cannot run without it.
  static String _videoJobId(Map<String, dynamic> created) {
    final jobId = created['id']?.toString();
    if (jobId == null || jobId.isEmpty) {
      throw StateError('Video generation returned no job id.');
    }
    return jobId;
  }

  /// Polling URL for a video job: the job's `polling_url` when present,
  /// else the default `GET {baseUrl}/videos/{id}`.
  static Uri _videoJobPollUri(
    Map<String, dynamic> created,
    MediaEndpoint endpoint,
    String jobId,
  ) {
    final pollingUrl = created['polling_url']?.toString();
    return Uri.parse(
      pollingUrl != null && pollingUrl.isNotEmpty
          ? pollingUrl
          : '${endpoint.baseUrl}/videos/$jobId',
    );
  }

  /// Human-readable save detail for a generated video, e.g. `10s, 720p`;
  /// `provider defaults` when no explicit options were requested.
  static String _videoSaveDetail(int? seconds, String? size) {
    final detail = [if (seconds != null) '${seconds}s', ?size];
    return detail.isEmpty ? 'provider defaults' : detail.join(', ');
  }

  /// MiniMax V2 async video generation (`POST {base}/video_generation`,
  /// `task_id` → `GET {base}/v2/query/video_generation?task_id=…` polling
  /// → `file_url` download). Dispatched from [generateVideo] when the
  /// endpoint's baseUrl contains the `minimax` marker.
  Future<GeneratedMediaFile> _generateMiniMaxVideo({
    required MediaEndpoint endpoint,
    required String prompt,
    int? seconds,
    String? size,
    CancelToken? cancelToken,
  }) async {
    final base = _trimSlash(endpoint.baseUrl);
    final headers = _minimaxHeaders(endpoint);
    final (resolution, ratio) = _minimaxVideoSize(size);
    final duration = seconds != null && seconds > 0 ? seconds : 5;
    final client = _httpClient ?? http.Client();
    final create = await _minimaxVideoCreate(
      client,
      base,
      headers,
      endpoint.modelId,
      prompt,
      resolution,
      ratio,
      duration,
    );
    final taskId = _minimaxVideoTaskId(create);
    final fileUrl = await _minimaxVideoPoll(
      client,
      base,
      headers,
      taskId,
      cancelToken,
    );
    final bytes = await _minimaxVideoDownload(client, fileUrl);
    final detail = [if (duration > 0) '${duration}s', size];
    return _save(
      'video',
      'mp4',
      bytes,
      detail: detail.whereType<String>().isEmpty
          ? 'MiniMax MiniMax-H3'
          : detail.whereType<String>().join(', '),
    );
  }

  String _trimSlash(String url) =>
      url.endsWith('/') ? url.substring(0, url.length - 1) : url;

  /// gh-2660 empty-credential boundary: a keyless endpoint's EMPTY key
  /// sends NO Authorization header — never the malformed `Bearer ` value a
  /// strict no-auth local server may reject.
  Map<String, String> _authHeaders(MediaEndpoint endpoint) => {
    if (endpoint.apiKey.isNotEmpty)
      'authorization': 'Bearer ${endpoint.apiKey}',
  };

  Map<String, String> _minimaxHeaders(MediaEndpoint endpoint) => {
    'Content-Type': 'application/json',
    if (endpoint.apiKey.isNotEmpty)
      'Authorization': 'Bearer ${endpoint.apiKey}',
  };

  StringStringPair _minimaxVideoSize(String? size) =>
      minimaxVideoSizeRequest(size) ?? ('2K', '16:9');

  Future<http.Response> _minimaxVideoCreate(
    http.Client client,
    String base,
    Map<String, String> headers,
    String model,
    String prompt,
    String resolution,
    String ratio,
    int duration,
  ) async {
    final create = await client
        .post(
          Uri.parse('$base/v2/video_generation'),
          headers: headers,
          body: jsonEncode({
            'model': model,
            'content': [
              {'type': 'text', 'text': prompt},
            ],
            'resolution': resolution,
            'ratio': ratio,
            'duration': duration,
          }),
        )
        .timeout(const Duration(seconds: 30));
    if (create.statusCode != 200) {
      throw StateError(
        'Video generation failed: HTTP ${create.statusCode}: ${create.body}',
      );
    }
    return create;
  }

  String _minimaxVideoTaskId(http.Response create) {
    final created = jsonDecode(create.body) as Map<String, dynamic>;
    final taskId = created['task_id'] as String?;
    if (taskId == null) {
      throw StateError(
        'Video generation: MiniMax response missing task_id: ${create.body}',
      );
    }
    return taskId;
  }

  Future<String> _minimaxVideoPoll(
    http.Client client,
    String base,
    Map<String, String> headers,
    String taskId,
    CancelToken? cancelToken,
  ) async {
    for (var i = 0; i < 20; i++) {
      cancelToken?.throwIfCancelled();
      final query = await client.get(
        Uri.parse('$base/v2/query/video_generation?task_id=$taskId'),
        headers: headers,
      );
      if (query.statusCode != 200) {
        throw StateError(
          'Video task query failed: HTTP ${query.statusCode}: ${query.body}',
        );
      }
      final data = jsonDecode(query.body) as Map<String, dynamic>;
      final fileUrl = _minimaxVideoStatus(data, taskId);
      if (fileUrl != null) return fileUrl;
      final delaySeconds = (3 + i).clamp(3, 10);
      await Future<void>.delayed(Duration(seconds: delaySeconds));
    }
    throw StateError(
      'Video task $taskId did not finish within the polling window',
    );
  }

  /// Terminal-status dispatch for one MiniMax poll: the file URL on
  /// `Success`, null while still pending, `StateError` on terminal failure.
  String? _minimaxVideoStatus(Map<String, dynamic> data, String taskId) {
    final status = data['status'] as String?;
    switch (status) {
      case 'Success':
        return _minimaxVideoFileUrl(data, taskId);
      case 'Failed':
        throw StateError('Video task $taskId failed: ${jsonEncode(data)}');
      case 'Cancelled':
        throw StateError('Video task $taskId was cancelled');
    }
    return null;
  }

  String _minimaxVideoFileUrl(Map<String, dynamic> data, String taskId) {
    final fileUrl = data['file_url'] as String?;
    if (fileUrl == null) {
      throw StateError(
        'Video task $taskId succeeded without file_url: ${jsonEncode(data)}',
      );
    }
    return fileUrl;
  }

  Future<Uint8List> _minimaxVideoDownload(
    http.Client client,
    String fileUrl,
  ) async {
    final video = await client.get(Uri.parse(fileUrl));
    if (video.statusCode != 200) {
      throw StateError(
        'Video download failed: HTTP ${video.statusCode} for $fileUrl',
      );
    }
    return video.bodyBytes;
  }

  /// Polls the video job at [pollUri] until it reaches a terminal status,
  /// returning the completed job payload. `failed`/`cancelled`/`expired`
  /// jobs and the [deadline] are [StateError]s; [cancelToken] aborts the
  /// wait between polls.
  Future<Map<String, dynamic>> _pollVideoJob(
    Uri pollUri,
    MediaEndpoint endpoint,
    String jobId,
    DateTime deadline,
    CancelToken? cancelToken,
  ) async {
    for (;;) {
      cancelToken?.throwIfCancelled();
      final job = await _getJson(pollUri, endpoint, what: 'Video generation');
      final status = job['status']?.toString() ?? '';
      if (status == 'completed' || status == 'succeeded') return job;
      if (status == 'failed' || status == 'cancelled' || status == 'expired') {
        final error = job['error'];
        throw StateError(
          'Video generation job $status${error == null ? '' : ': $error'}.',
        );
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError(
          'Video generation timed out after '
          '${(_videoPollTimeout.inSeconds / 60).round()} minutes '
          '(job $jobId is still "$status").',
        );
      }
      await _pollSleep(cancelToken);
    }
  }

  /// Waits [_videoPollInterval] between job status polls, waking early when
  /// [cancelToken] is cancelled.
  Future<void> _pollSleep(CancelToken? cancelToken) async {
    if (cancelToken == null) {
      await Future<void>.delayed(_videoPollInterval);
      return;
    }
    await Future.any<void>([
      Future<void>.delayed(_videoPollInterval),
      cancelToken.onCancel,
    ]);
    cancelToken.throwIfCancelled();
  }

  /// The mp4 bytes of a completed video job: an explicit URL from the job
  /// (`unsigned_urls` first, then `url`) fetched as-is, otherwise the
  /// authenticated content endpoint.
  Future<Uint8List> _videoBytes(
    Map<String, dynamic> job,
    MediaEndpoint endpoint,
    String jobId,
  ) async {
    String? url;
    final unsigned = job['unsigned_urls'];
    if (unsigned is List && unsigned.isNotEmpty) {
      url = unsigned.first?.toString();
    }
    url ??= job['url']?.toString();
    final authed = url == null || url.isEmpty;
    final uri = Uri.parse(
      authed ? '${endpoint.baseUrl}/videos/$jobId/content' : url,
    );
    // OpenRouter fills the completed job's `url` with the AUTHENTICATED
    // content endpoint (.../videos/<id>/content?index=0) rather than a
    // public link — fetching it "as-is" 401s. Send the key whenever the
    // URL lives on the endpoint's origin; truly public URLs skip it.
    final endpointHost = Uri.tryParse(endpoint.baseUrl)?.host;
    final sendAuth = authed || uri.host == endpointHost;
    final client = _httpClient ?? http.Client();
    final http.Response response;
    try {
      response = await client.get(
        uri,
        headers: sendAuth && endpoint.apiKey.isNotEmpty
            ? {'authorization': 'Bearer ${endpoint.apiKey}'}
            : null,
      );
    } finally {
      if (_httpClient == null) client.close();
    }
    if (response.statusCode != 200) {
      throw StateError(
        'Video download failed (HTTP ${response.statusCode}) for $uri',
      );
    }
    return response.bodyBytes;
  }

  /// Authenticated JSON GET (the video job status poll), with the same
  /// error contract as [_postJson].
  Future<Map<String, dynamic>> _getJson(
    Uri uri,
    MediaEndpoint endpoint, {
    required String what,
  }) async {
    final client = _httpClient ?? http.Client();
    final http.Response response;
    try {
      response = await client.get(uri, headers: _authHeaders(endpoint));
    } finally {
      if (_httpClient == null) client.close();
    }
    if (response.statusCode != 200) {
      throw StateError(
        '$what status poll failed (HTTP ${response.statusCode}): '
        '${response.body.trim()}',
      );
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // fall through
    }
    throw StateError(
      '$what status poll returned an unexpected response (not JSON).',
    );
  }

  /// The shared "no usable endpoint" error: points at the slot in
  /// `media_models.json` (and, for the main-connection fallback, at the
  /// provider requirements).
  Future<MediaEndpoint> _requireEndpoint(String slot) async {
    final endpoint = await endpointFor(slot);
    if (endpoint != null) return endpoint;
    final store = _store ?? await MediaModelsStore.load(env);
    final override = store.overrideFor(slot);
    if (override != null) {
      // Issue #2085 (review): an unsupported slot is a deliberate opt-out
      // — the capability is removed; refuse with the un-mark guidance,
      // never the provider-requirements text.
      if (override.unsupported) {
        throw StateError(
          'The "$slot" capability is marked unsupported — media calls are '
          'refused; clear "unsupported" for "$slot" in '
          '${MediaModelsStore.fileName} (or Fa settings → Media models → '
          'pick a model) to re-enable it.',
        );
      }
      throw StateError(
        'The "$slot" endpoint in ${MediaModelsStore.fileName} is not '
        'usable — it needs providerKind "openai-completions", a modelId, '
        'and a resolvable API key'
        '${override.apiKeyName != null ? ' (named "${override.apiKeyName}" — save it in the Fa settings Keys section)' : ''}.',
      );
    }
    throw StateError(
      'No $slot endpoint is configured. Either connect an '
      'OpenAI-compatible provider in the Fa settings, or add a "$slot" '
      'slot to ${MediaModelsStore.fileName} '
      '({providerKind, baseUrl, modelId, apiKeyName?}).',
    );
  }

  Future<Map<String, dynamic>> _postJson(
    MediaEndpoint endpoint,
    String path,
    Map<String, Object?> body, {
    required String what,
    Set<int> okStatuses = const {200},
    bool googleApiKey = false,
  }) async {
    final client = _httpClient ?? http.Client();
    final http.Response response;
    try {
      response = await client.post(
        Uri.parse('${endpoint.baseUrl}$path'),
        headers: googleApiKey
            ? {
                'x-goog-api-key': endpoint.apiKey,
                'content-type': 'application/json',
              }
            : {..._authHeaders(endpoint), 'content-type': 'application/json'},
        body: jsonEncode(body),
      );
    } finally {
      if (_httpClient == null) client.close();
    }
    if (!okStatuses.contains(response.statusCode)) {
      throw StateError(
        '$what failed (HTTP ${response.statusCode}): ${response.body.trim()}',
      );
    }
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // fall through
    }
    throw StateError('$what returned an unexpected response (not JSON).');
  }

  static Map<String, dynamic> _firstDataEntry(
    Map<String, dynamic> decoded, {
    required String what,
  }) {
    final data = decoded['data'];
    if (data is List && data.isNotEmpty && data.first is Map) {
      return (data.first as Map).cast<String, dynamic>();
    }
    // AIIN's /v1/images/generations normalizes to `{images:[{url}]}`.
    final images = decoded['images'];
    if (images is List && images.isNotEmpty && images.first is Map) {
      return (images.first as Map).cast<String, dynamic>();
    }
    throw StateError('$what returned no media payload.');
  }

  /// The media bytes of one `data[]` entry: inline base64 (`b64_json`, or
  /// `b64_audio` on music variants) or a URL to fetch.
  Future<Uint8List> _payloadBytes(
    Map<String, dynamic> entry,
    MediaEndpoint endpoint, {
    required String what,
  }) async {
    final b64 = (entry['b64_json'] ?? entry['b64_audio'])?.toString();
    if (b64 != null && b64.isNotEmpty) return base64Decode(b64);
    final url = entry['url']?.toString();
    if (url != null && url.isNotEmpty) {
      return _downloadPayloadUrl(url, endpoint, what: what);
    }
    throw StateError('$what returned neither b64_json nor a URL.');
  }

  Future<Uint8List> _downloadPayloadUrl(
    String url,
    MediaEndpoint endpoint, {
    required String what,
  }) async {
    final uri = _resolvePayloadUri(url, endpoint.baseUrl);
    if (uri == null) {
      throw StateError('$what returned an invalid URL: $url');
    }
    final sameOrigin = uri.host == Uri.tryParse(endpoint.baseUrl)?.host;
    final client = _httpClient ?? http.Client();
    final http.Response response;
    try {
      response = await client.get(
        uri,
        headers: sameOrigin && endpoint.apiKey.isNotEmpty
            ? {'authorization': 'Bearer ${endpoint.apiKey}'}
            : null,
      );
    } finally {
      if (_httpClient == null) client.close();
    }
    if (response.statusCode != 200) {
      throw StateError(
        '$what download failed (HTTP ${response.statusCode}) for $url',
      );
    }
    return response.bodyBytes;
  }

  Uri? _resolvePayloadUri(String url, String baseUrl) {
    final parsed = Uri.tryParse(url);
    if (parsed == null) return null;
    if (parsed.hasScheme) return parsed;
    return Uri.tryParse(baseUrl)?.resolve(url);
  }

  /// True when [endpoint] points at Google's Generative Language API — the
  /// media calls then speak the native Gemini protocol (and authenticate
  /// with `x-goog-api-key`) instead of the OpenAI-compatible one.
  static bool _isGoogleEndpoint(MediaEndpoint endpoint) =>
      endpoint.baseUrl.contains('generativelanguage');

  /// The audio bytes of a Gemini `generateContent` response:
  /// `candidates[].content.parts[].inlineData.data` (base64).
  static Uint8List _googleInlineAudioBytes(
    Map<String, dynamic> decoded, {
    required String what,
  }) {
    final candidates = decoded['candidates'];
    if (candidates is List) {
      for (final candidate in candidates) {
        if (candidate is! Map) continue;
        final content = candidate['content'];
        if (content is! Map) continue;
        final parts = content['parts'];
        if (parts is! List) continue;
        for (final part in parts) {
          if (part is! Map) continue;
          final inline = part['inlineData'] ?? part['inline_data'];
          if (inline is! Map) continue;
          final data = inline['data'];
          if (data is String && data.isNotEmpty) return base64Decode(data);
        }
      }
    }
    throw StateError('$what returned no audio payload.');
  }

  /// Deep-searches a decoded JSON tree for base64 audio: `b64_json`, a
  /// content block with `type: "audio"`, or an `output_audio`/`outputAudio`/
  /// `audio`/`inlineData` map carrying a non-empty `data` string.
  static String? _deepFindAudioBase64(Object? node) {
    if (node is Map) return _audioFromMap(node);
    if (node is List) return _audioFromList(node);
    return null;
  }

  /// Checks one decoded JSON map for directly-attached base64 audio
  /// (see [_deepFindAudioBase64]); recurses into the map's values when
  /// nothing is attached to the map itself.
  static String? _audioFromMap(Map node) {
    final direct = _directAudioBase64(node);
    if (direct != null) return direct;
    for (final value in node.values) {
      final found = _deepFindAudioBase64(value);
      if (found != null) return found;
    }
    return null;
  }

  /// Scans a decoded JSON list for base64 audio, depth-first in order.
  static String? _audioFromList(List node) {
    for (final value in node) {
      final found = _deepFindAudioBase64(value);
      if (found != null) return found;
    }
    return null;
  }

  /// Base64 audio attached to [node] itself: `b64_json`, one of the
  /// audio-carrying fields (`output_audio`/`outputAudio`/`audio`/
  /// `inlineData`/`inline_data`), or a `{type: "audio", data: …}` block.
  static String? _directAudioBase64(Map node) {
    final b64 = _nonEmptyString(node['b64_json']);
    if (b64 != null) return b64;
    for (final key in const [
      'output_audio',
      'outputAudio',
      'audio',
      'inlineData',
      'inline_data',
    ]) {
      final data = _nonEmptyString(_audioFieldData(node[key]));
      if (data != null) return data;
    }
    if (node['type'] == 'audio') return _nonEmptyString(node['data']);
    return null;
  }

  /// The `data` entry of an audio-carrying field, or null when [value]
  /// is not a map.
  static Object? _audioFieldData(Object? value) =>
      value is Map ? value['data'] : null;

  /// [value] when it is a non-empty string, null otherwise.
  static String? _nonEmptyString(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  /// Wraps raw LINEAR16 PCM (24 kHz mono — the Gemini TTS output format) in
  /// a 44-byte RIFF/WAVE header so the bytes play as a `.wav` file.
  static Uint8List _wrapPcmInWav(
    Uint8List pcm, {
    int sampleRate = 24000,
    int channels = 1,
  }) {
    const bitsPerSample = 16;
    final blockAlign = channels * bitsPerSample ~/ 8;
    final header = ByteData(44);
    void ascii(int offset, String text) {
      for (var i = 0; i < text.length; i++) {
        header.setUint8(offset + i, text.codeUnitAt(i));
      }
    }

    ascii(0, 'RIFF');
    header.setUint32(4, 36 + pcm.length, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    header.setUint32(16, 16, Endian.little); // PCM chunk size
    header.setUint16(20, 1, Endian.little); // PCM format
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, sampleRate * blockAlign, Endian.little);
    header.setUint16(32, blockAlign, Endian.little);
    header.setUint16(34, bitsPerSample, Endian.little);
    ascii(36, 'data');
    header.setUint32(40, pcm.length, Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...pcm]);
  }

  Future<GeneratedMediaFile> _save(
    String prefix,
    String extension,
    Uint8List bytes, {
    required String detail,
  }) async {
    final dirResult = await env.createDir(generatedMediaDir);
    if (dirResult.isErr) {
      throw StateError(
        'Could not create $generatedMediaDir: '
        '${dirResult.errorOrNull!.message}',
      );
    }
    final path =
        '$generatedMediaDir/$prefix-${DateTime.now().millisecondsSinceEpoch}.$extension';
    final writeResult = await env.writeBinaryFile(path, bytes);
    if (writeResult.isErr) {
      throw StateError(
        'Could not store the generated file: '
        '${writeResult.errorOrNull!.message}',
      );
    }
    // The file prefixes are 'image'/'speech'/'music'/'video'; the event
    // kinds follow the tool names ('speak' for speech).
    AppAnalytics.instance.mediaGenerated(prefix == 'speech' ? 'speak' : prefix);
    return GeneratedMediaFile(path: path, bytes: bytes, detail: detail);
  }
}

Map<String, Object?>? _asParameters(Object? raw) {
  if (raw is Map) {
    return raw.map((key, value) => MapEntry(key.toString(), value));
  }
  return null;
}

/// Name of the agent tool that generates a video clip.
const generateVideoToolName = 'generate_video';

/// Creates the `generate_image` tool bound to [gateway].
///
/// Tier write: it spends API quota and writes a file, so the approval gate
/// applies. Texts are LLM-facing and stay literal English.
AgentTool generateImageTool(MediaGateway gateway) {
  return AgentTool(
    name: generateImageToolName,
    label: generateImageToolName,
    tier: ApprovalTier.write,
    description:
        'Generate an image from a text prompt. Requires the configured '
        'imageGeneration endpoint (a media_models.json override, or '
        'useMainConnection: true to opt the slot into the connected '
        'provider explicitly). Saves a PNG into '
        'the sandbox generated/ folder and returns its path — reference it '
        'in your reply as ![alt](<path>) to display it inline in the chat, '
        'or from a JS app. Call model_docs for the model\'s llms.txt before '
        'passing provider-specific parameters.',
    parameters: const {
      'type': 'object',
      'properties': {
        'prompt': {
          'type': 'string',
          'description': 'Text description of the image (required)',
        },
        'size': {
          'type': 'string',
          'description':
              'Image size, e.g. "1024x1024", "1024x1792", "1792x1024" '
              '(provider-dependent; default: provider default)',
        },
        'aspect_ratio': {
          'type': 'string',
          'description':
              'Aspect ratio, e.g. "1:1", "16:9", "9:16", "4:3" '
              '(provider-dependent; alternative to size)',
        },
        'resolution': {
          'type': 'string',
          'description':
              'Resolution tier, e.g. "1K", "2K", "4K" '
              '(provider-dependent; default: provider default)',
        },
        'quality': {
          'type': 'string',
          'description':
              'Quality hint, e.g. "low", "medium", "high" '
              '(provider-dependent; ignored by providers without it)',
        },
        'model': {
          'type': 'string',
          'description':
              'Optional model/alias override for this call (e.g. an AIIN '
              'alias from its llms.txt); default: the configured slot model',
        },
        'parameters': {
          'type': 'object',
          'description':
              'Provider-specific request fields merged verbatim into the '
              'request body, e.g. input_references (reference images), '
              'seed, output_format, background. See the model llms.txt.',
          'additionalProperties': true,
        },
      },
      'required': ['prompt'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      try {
        final file = await gateway.generateImage(
          prompt: (arguments['prompt'] ?? '').toString(),
          size: arguments['size']?.toString(),
          aspectRatio: arguments['aspect_ratio']?.toString(),
          resolution: arguments['resolution']?.toString(),
          quality: arguments['quality']?.toString(),
          model: arguments['model']?.toString(),
          parameters: _asParameters(arguments['parameters']),
        );
        return ToolExecutionResult.text(
          'Generated image saved to ${file.path} '
          '(${file.bytes.length} bytes, ${file.detail}). '
          'Reference it as ![image](${file.path}) to display it inline in '
          'the chat.',
        );
      } on Object catch (error) {
        return ToolExecutionResult.text(_errorText(error));
      }
    },
  );
}

/// Creates the `speak` tool bound to [gateway].
///
/// Tier write (API quota + file write), same as [generateImageTool].
AgentTool speakTool(MediaGateway gateway) {
  return AgentTool(
    name: speakToolName,
    label: speakToolName,
    tier: ApprovalTier.write,
    description:
        'Convert text to speech. Requires the configured audioTts '
        'endpoint (a media_models.json override, or useMainConnection: true '
        'to opt the slot into the connected provider explicitly; a Google '
        'generativelanguage endpoint is called with the native Gemini TTS '
        'protocol). Saves the audio (mp3, wav on the Google provider) into '
        'the sandbox generated/ folder and returns its path.',
    parameters: const {
      'type': 'object',
      'properties': {
        'text': {
          'type': 'string',
          'description': 'The text to speak (required)',
        },
        'voice': {
          'type': 'string',
          'description':
              'Voice name (provider-dependent, e.g. "alloy", "nova"; '
              'default: the audioTts slot\'s configured voice, else "alloy")',
        },
        'model': {
          'type': 'string',
          'description':
              'Optional TTS model/alias override for this call; default: the '
              'configured audioTts slot model',
        },
        'parameters': {
          'type': 'object',
          'description':
              'Provider-specific request fields merged verbatim, e.g. '
              'response_format, speed, instructions (see the model '
              'llms.txt).',
          'additionalProperties': true,
        },
      },
      'required': ['text'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      try {
        final file = await gateway.speak(
          text: (arguments['text'] ?? '').toString(),
          voice: arguments['voice']?.toString(),
          model: arguments['model']?.toString(),
          parameters: _asParameters(arguments['parameters']),
        );
        // Rough duration hint: mp3 at ~128 kbps ≈ 16 KB/s; the Google TTS
        // wav (LINEAR16 PCM, 24 kHz mono) is 48 KB/s.
        final bytesPerSecond = file.path.endsWith('.wav') ? 48000 : 16000;
        final seconds = (file.bytes.length / bytesPerSecond).round();
        return ToolExecutionResult.text(
          'Speech saved to ${file.path} '
          '(${file.bytes.length} bytes, ${file.detail}, ~${seconds}s).',
        );
      } on Object catch (error) {
        return ToolExecutionResult.text(_errorText(error));
      }
    },
  );
}

/// Creates the `generate_music` tool bound to [gateway].
///
/// Music generation has no OpenAI standard, so the tool only works with a
/// configured `musicGeneration` slot; the description documents the
/// expected endpoint shape so custom endpoints can conform.
AgentTool generateMusicTool(MediaGateway gateway) {
  return AgentTool(
    name: generateMusicToolName,
    label: generateMusicToolName,
    tier: ApprovalTier.write,
    description:
        'Generate music from a text prompt. Requires a musicGeneration '
        'endpoint configured in media_models.json (music generation is not '
        'an OpenAI standard — there is no provider fallback). The endpoint '
        'must accept POST {baseUrl}/music/generations with a JSON body '
        '{model, prompt, duration} and answer like the OpenAI images API: '
        '{"data": [{"b64_json": "<audio base64>"}]} or {"data": [{"url": '
        '"<audio url>"}]}. A Google (generativelanguage) endpoint is called '
        'via POST {baseUrl}/interactions with {model, input} instead. Saves '
        'an mp3 into the sandbox generated/ folder and returns its path.',
    parameters: const {
      'type': 'object',
      'properties': {
        'prompt': {
          'type': 'string',
          'description': 'Description of the music to generate (required)',
        },
        'seconds': {
          'type': 'integer',
          'description': 'Requested duration in seconds (default: 30)',
        },
      },
      'required': ['prompt'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      try {
        final file = await gateway.generateMusic(
          prompt: (arguments['prompt'] ?? '').toString(),
          seconds: (arguments['seconds'] as num?)?.toInt(),
        );
        return ToolExecutionResult.text(
          'Music saved to ${file.path} '
          '(${file.bytes.length} bytes, ${file.detail}).',
        );
      } on Object catch (error) {
        return ToolExecutionResult.text(_errorText(error));
      }
    },
  );
}

/// Creates the `generate_video` tool bound to [gateway].
///
/// Video generation has no main-connection fallback, so the tool only works
/// with a configured `videoGeneration` slot; the description documents the
/// async endpoint contract so custom endpoints can conform. Generation can
/// take minutes — the gateway polls the job to completion inside the tool
/// call (honoring the cancel token).
AgentTool generateVideoTool(MediaGateway gateway) {
  return AgentTool(
    name: generateVideoToolName,
    label: generateVideoToolName,
    tier: ApprovalTier.write,
    description:
        'Generate a video clip from a text prompt. Requires a '
        'videoGeneration endpoint configured in media_models.json (video '
        'generation is asynchronous — there is no provider fallback). The '
        'endpoint must follow the OpenAI/OpenRouter videos contract: POST '
        '{baseUrl}/videos with a JSON body {model, prompt, duration?, '
        'size?} answers a job {id, status}, polled at GET '
        '{baseUrl}/videos/{id} until completed/failed; the mp4 comes from '
        'the job\'s unsigned_urls or GET {baseUrl}/videos/{id}/content. '
        'Generation can take several minutes. Saves an mp4 into the sandbox '
        'generated/ folder and returns its path.',
    parameters: const {
      'type': 'object',
      'properties': {
        'prompt': {
          'type': 'string',
          'description':
              'Text description of the video to generate (required) — '
              'include motion, camera, and scene details',
        },
        'seconds': {
          'type': 'integer',
          'description':
              'Requested clip length in seconds (provider-dependent, short '
              'clips of 4-16s are typical; capped at 30; default: provider '
              'default)',
        },
        'size': {
          'type': 'string',
          'description':
              'Pixel dimensions as "WIDTHxHEIGHT", e.g. "1280x720" '
              '(landscape) or "720x1280" (portrait; provider-dependent, '
              'default: provider default)',
        },
        'resolution': {
          'type': 'string',
          'description':
              'Resolution tier/short side, e.g. "360p", "720p", "1080p" '
              '(provider-dependent; alternative to size)',
        },
        'aspect_ratio': {
          'type': 'string',
          'description':
              'Aspect ratio, e.g. "16:9", "9:16" '
              '(provider-dependent; alternative to size)',
        },
        'model': {
          'type': 'string',
          'description':
              'Optional model/alias override for this call (e.g. '
              '"bytedance/seedance-2.0-mini" from its llms.txt); default: the '
              'configured videoGeneration slot model. Call model_docs(category: "video", model: ...) for the model\'s llms.txt to see supported request fields/enums.',
        },
        'parameters': {
          'type': 'object',
          'description':
              'Provider-specific request fields merged verbatim, e.g. '
              'generate_audio, frame_images, input_references (image/video/'
              'audio references), seed, callback_url, quality. See the model '
              'llms.txt for the supported set.',
          'additionalProperties': true,
        },
      },
      'required': ['prompt'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      try {
        final seconds = (arguments['seconds'] as num?)?.toInt().clamp(1, 30);
        final file = await gateway.generateVideo(
          prompt: (arguments['prompt'] ?? '').toString(),
          seconds: seconds?.toInt(),
          size: arguments['size']?.toString(),
          resolution: arguments['resolution']?.toString(),
          aspectRatio: arguments['aspect_ratio']?.toString(),
          model: arguments['model']?.toString(),
          parameters: _asParameters(arguments['parameters']),
          cancelToken: cancelToken,
        );
        return ToolExecutionResult.text(
          'Video saved to ${file.path} '
          '(${file.bytes.length} bytes, ${file.detail}).',
        );
      } on CancelledException {
        rethrow;
      } on Object catch (error) {
        return ToolExecutionResult.text(_errorText(error));
      }
    },
  );
}

/// Renders a caught error as LLM-facing text (StateError messages are the
/// actionable ones; anything else is stringified).
String _errorText(Object error) =>
    'Error: ${error is StateError ? error.message : error}';

/// MiniMax video size string → the (resolution, aspect-ratio) request
/// pair; null when [size] is not a usable `WxH` pair (the caller falls
/// back to the provider default `2K`, `16:9`).
@visibleForTesting
StringStringPair? minimaxVideoSizeRequest(String? size) {
  final dims = minimaxVideoDims(size);
  if (dims == null) return null;
  final (width, height) = dims;
  final g = _minimaxGcd(width, height);
  return (width >= 1920 ? '2K' : '1080P', '${width ~/ g}:${height ~/ g}');
}

/// Parses a `WIDTHxHEIGHT` string (case-insensitive) into positive
/// dimensions; null when [size] is missing, not exactly `WxH`, or not
/// two positive integers.
@visibleForTesting
IntIntPair? minimaxVideoDims(String? size) {
  if (size == null || size.trim().isEmpty) return null;
  final parts = size.toLowerCase().split('x');
  if (parts.length != 2) return null;
  final w = int.tryParse(parts[0]);
  final h = int.tryParse(parts[1]);
  if (!_minimaxDimsValid(w, h)) return null;
  return (w!, h!);
}

bool _minimaxDimsValid(int? w, int? h) =>
    w != null && h != null && w > 0 && h > 0;

int _minimaxGcd(int a, int b) {
  var x = a;
  var y = b;
  while (y != 0) {
    final t = x % y;
    x = y;
    y = t;
  }
  return x;
}
