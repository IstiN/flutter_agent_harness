// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;

import 'package:fa/services/aiin_voice_stream.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';

export 'package:fa/services/asr_service_stub.dart'
    if (dart.library.io) 'package:fa/services/asr_service_io.dart'
    if (dart.library.html) 'package:fa/services/asr_service_web.dart';

/// One finished microphone recording: the host-side file [path] (a native
/// temporary `.m4a` or browser recording name the caller reads via
/// [AsrApi.readRecording]), the captured [durationMs], and the [sampleRate]
/// (Hz; zero when MediaRecorder does not expose it).
typedef AsrRecording = ({String path, int durationMs, int sampleRate});

/// Microphone capture (AVAudioRecorder on macOS/iOS via the `fah/mic`
/// method channel) for the chat composer's voice input, the agent's
/// `mic_record` tool, and the `jsr.fa.asr` JS bridge.
///
/// Use [createAsrService] (conditionally imported above) to obtain the
/// platform implementation: the `fah/mic` method channel on IO platforms,
/// MediaRecorder in the browser, and an unsupported stub elsewhere. Tests
/// inject fakes.
abstract interface class AsrApi {
  /// Whether this platform can record from the microphone at all.
  Future<bool> get isAvailable;

  /// Asks the OS for microphone access (prompts once, then returns the
  /// stored decision). True when recording may start.
  Future<bool> requestAccess();

  /// Starts capturing into a fresh temporary file. The native side caps a
  /// single take at [asrMaxRecordSeconds].
  Future<void> startRecording();

  /// Stops the in-flight recording and returns its file + duration.
  Future<AsrRecording> stopRecording();

  /// Reads the bytes of a recording (or any audio file) at a host [path].
  Future<Uint8List> readRecording(String path);
}

/// Optional metering capability on an [AsrApi]: normalized level 0..1.
abstract interface class AsrLevelSource {
  /// Latest normalized microphone level (0..1), or null when unavailable.
  Future<double?> recordingLevel();
}

/// Optional capability: while the native recorder is running, expose the
/// PCM16 16 kHz mono bytes already written, so a live STT WebSocket can be
/// fed during the utterance (true realtime instead of post-stop upload).
abstract interface class AsrLivePcmSource {
  /// Starts tailing the active recording; [onPcm] receives chunks as they
  /// are flushed to disk. Returns null when the platform cannot stream.
  Future<AsrLivePcmTap?> startLivePcm(void Function(Uint8List pcm) onPcm);
}

/// Handle for a running live PCM tailer.
abstract interface class AsrLivePcmTap {
  /// Stops polling and flushes any bytes written since the last poll.
  Future<void> finish();

  /// Stops polling and releases resources without flushing.
  Future<void> cancel();
}

/// Longest single recording in seconds — enforced natively (the recorder
/// auto-stops) and by the argument clamp [asrRecordSeconds].
const asrMaxRecordSeconds = 120;

/// Validates a `seconds` argument (1–[asrMaxRecordSeconds], default
/// [defaultSeconds]) shared by the agent tool and the JS bridge.
int asrRecordSeconds(num? value, {int defaultSeconds = 10}) {
  final seconds = (value ?? defaultSeconds).round();
  if (seconds < 1) return 1;
  if (seconds > asrMaxRecordSeconds) return asrMaxRecordSeconds;
  return seconds;
}

/// Speech-to-text for a recorded audio payload. Kept minimal and injectable
/// so tests never touch the network; the production implementation is
/// [WhisperTranscriber].
abstract interface class AsrTranscriber {
  /// Turns the audio [bytes] (named [filename] — endpoints key off the
  /// extension) into a transcript. [language] is an optional ISO-639-1 hint
  /// overriding the endpoint's configured default.
  Future<String> transcribe({
    required Uint8List bytes,
    required String filename,
    String? language,
  });
}

/// The user-facing explanation when no ASR-capable endpoint is configured
/// (shared by the chat composer and the JS bridge).
const asrNoEndpointMessage =
    'No ASR-capable endpoint is configured — connect an OpenAI-compatible '
    'provider (one that serves Whisper /audio/transcriptions) in the Fa '
    'settings, or add a "transcription" slot to media_models.json, then try '
    'again.';

/// The transcription endpoint for the active provider when it is an
/// OpenAI-compatible one (the only provider kind that can serve Whisper
/// `/audio/transcriptions`); `null` — meaning "no ASR-capable endpoint
/// configured", surface [asrNoEndpointMessage] — for the on-device backends,
/// Anthropic/Google, or a missing API key.
TranscribeAudioConfig? asrTranscribeConfig({
  required String providerKind,
  required String baseUrl,
  required String apiKey,
}) {
  if (providerKind != 'openai-completions' || apiKey.isEmpty) return null;
  return TranscribeAudioConfig(
    apiKey: apiKey,
    baseUrl: baseUrl.isEmpty ? null : baseUrl,
    wire: TranscriptionWire.whisperMultipart,
  );
}

/// The [AsrTranscriber] riding the active provider's endpoint (see
/// [asrTranscribeConfig]); `null` when no ASR-capable endpoint is
/// configured. [httpClient] is injectable for tests.
AsrTranscriber? whisperTranscriberFor({
  required String providerKind,
  required String baseUrl,
  required String apiKey,
  http.Client? httpClient,
}) {
  final config = asrTranscribeConfig(
    providerKind: providerKind,
    baseUrl: baseUrl,
    apiKey: apiKey,
  );
  if (config == null) return null;
  return WhisperTranscriber(config: config, httpClient: httpClient);
}

/// Resolves the [AsrTranscriber] through [gateway]'s
/// [MediaSlot.transcription] slot: a dedicated ASR endpoint (e.g.
/// `whisper-1` on a custom base URL) when one is configured in
/// `media_models.json`, otherwise the active provider as today
/// ([whisperTranscriberFor]). `null` — surface [asrNoEndpointMessage] —
/// when neither yields a usable OpenAI-compatible endpoint. Resolved per
/// call so slot edits and provider switches are picked up without a
/// reconnect. [httpClient] is injectable for tests.
Future<AsrTranscriber?> whisperTranscriberForGateway(
  MediaGateway gateway, {
  http.Client? httpClient,
}) async {
  final endpoint = await gateway.endpointFor(MediaSlot.transcription);
  if (endpoint == null) return null;
  return WhisperTranscriber(
    config: TranscribeAudioConfig(
      modelId: endpoint.modelId,
      apiKey: endpoint.apiKey,
      baseUrl: endpoint.baseUrl,
      wire: endpoint.wire,
    ),
    httpClient: httpClient,
    streaming: endpoint.streaming,
  );
}

/// [AsrTranscriber] over a Whisper-compatible `/audio/transcriptions`
/// endpoint (OpenAI, Groq, or a local whisper.cpp server) — the same wire
/// shape as the harness's `transcribe_audio` tool.
final class WhisperTranscriber implements AsrTranscriber {
  /// Creates a transcriber for [config]; [httpClient] and [ainWsConnector]
  /// are injectable for tests.
  const WhisperTranscriber({
    required this.config,
    this.httpClient,
    this.ainWsConnector,
    this.streaming,
  });

  /// Endpoint configuration (key, base URL, model id).
  final TranscribeAudioConfig config;

  /// Optional HTTP client override (tests).
  final http.Client? httpClient;

  /// Optional WebSocket connector override for the AIIN streaming protocol.
  final AiinWsConnector? ainWsConnector;

  /// Explicit transport choice (`true` streaming, `false` HTTP batch,
  /// `null` auto by model/host).
  final bool? streaming;

  @override
  Future<String> transcribe({
    required Uint8List bytes,
    required String filename,
    String? language,
    bool preferBatch = false,
  }) async {
    if (!preferBatch &&
        useAiinTranscriptionStreamConfig(
          baseUrl: config.baseUrl,
          modelId: config.modelId,
          streaming: streaming,
        )) {
      final watch = Stopwatch()..start();
      debugPrint(
        '[voice] ASR AIIN realtime-stream endpoint baseUrl=${config.baseUrl} '
        'model=${config.modelId} bytes=${bytes.length}',
      );
      try {
        final streamed = await aiinTranscribeStream(
          wav: bytes,
          baseUrl: config.baseUrl ?? 'https://api.aiin.by/v1',
          apiKey: config.apiKey,
          modelId: config.modelId,
          language: (language == null || language.isEmpty)
              ? config.language
              : language,
          connector: ainWsConnector,
        );
        debugPrint(
          '[voice] ASR AIIN realtime-stream done '
          'ms=${watch.elapsedMilliseconds} chars=${streamed.length}',
        );
        return streamed;
      } on AiinUnsupportedAudioException catch (error) {
        // Non-PCM16 container (m4a/webm) — fall back to the batch endpoint.
        debugPrint(
          '[voice] ASR AIIN realtime-stream skipped (${error.message}); '
          'using batch endpoint',
        );
      } on Object catch (error, stack) {
        // Never freeze the live call on a streaming-protocol failure: log
        // the exact error and use the batch endpoint.
        debugPrint(
          '[voice] ASR AIIN realtime-stream failed ($error); '
          'using batch endpoint',
        );
        debugPrint('[voice] ASR AIIN stack $stack');
      }
    }
    if (config.wire == TranscriptionWire.chatCompletionsAudio) {
      return _transcribeChatCompletions(bytes, filename, language);
    }
    final request = _whisperRequest(bytes, filename, language);
    final client = httpClient ?? http.Client();
    final http.Response response;
    try {
      response = await http.Response.fromStream(await client.send(request));
    } finally {
      if (httpClient == null) client.close();
    }
    if (response.statusCode != 200) {
      throw StateError(
        'Transcription failed (HTTP ${response.statusCode}): '
        '${response.body.trim()}',
      );
    }
    return _decodeWhisperResponse(response.body);
  }

  Future<String> _transcribeChatCompletions(
    Uint8List bytes,
    String filename,
    String? language,
  ) {
    final client = httpClient;
    final sameClient = client == null || identical(client, config.httpClient);
    final modelId = aiinBatchTranscriptionModelId(config.modelId);
    return transcribeAudioWithConfig(
      sameClient && modelId == config.modelId
          ? config
          : TranscribeAudioConfig(
              modelId: modelId,
              apiKey: config.apiKey,
              baseUrl: config.baseUrl,
              language: config.language,
              httpClient: client,
              wire: config.wire,
            ),
      bytes: bytes,
      filename: filename,
      language: language,
    );
  }

  http.MultipartRequest _whisperRequest(
    Uint8List bytes,
    String filename,
    String? language,
  ) {
    final baseUrl = config.baseUrl ?? 'https://api.openai.com/v1';
    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$baseUrl/audio/transcriptions'),
          )
          ..headers['authorization'] = 'Bearer ${config.apiKey}'
          ..fields['model'] = aiinBatchTranscriptionModelId(config.modelId)
          ..fields['response_format'] = 'json'
          ..files.add(
            // The file part's content type stays application/octet-stream;
            // the endpoints key off the filename extension instead.
            http.MultipartFile.fromBytes('file', bytes, filename: filename),
          );
    final hint = (language == null || language.isEmpty)
        ? config.language
        : language;
    if (hint != null && hint.isNotEmpty) request.fields['language'] = hint;
    return request;
  }

  String _decodeWhisperResponse(String body) {
    // `response_format=json` answers `{"text": "..."}`; whisper.cpp variants
    // may answer with the bare transcript, so fall back to the raw body.
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic> && decoded['text'] is String) {
        return (decoded['text'] as String).trim();
      }
    } on FormatException {
      // Not JSON: fall through to the raw body.
    }
    return body.trim();
  }
}
