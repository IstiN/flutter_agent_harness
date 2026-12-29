// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// AIIN streaming speech protocol (https://www.aiin.by/docs/):
///
/// - STT realtime (ElevenLabs-compatible):
///   `wss://api.aiin.by/v1/speech-to-text/realtime?audio_format=pcm_16000&
///   language_code=ru&commit_strategy=manual&token=KEY` — PCM16 16 kHz
///   is sent as `input_audio_chunk` messages with `audio_base_64` and
///   `commit`; the stream answers `partial_transcript` /
///   `committed_transcript` (OpenAI-Realtime style transcript events are
///   accepted too).
/// - TTS stream: `wss://api.aiin.by/v1/text-to-speech/stream` —
///   `session.update` → `text.delta` → `text.done`; the server answers
///   binary PCM16 (24 kHz mono s16le) frames followed by `audio.done`.
///
/// The WebSocket transport is injectable ([AiinWsConnector]) so tests use
/// an in-memory fake and production uses the conditional real connector.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:fa_ui/fa_ui.dart' show MediaEndpoint;
import 'package:fa_voice/fa_voice.dart';

import 'aiin_ws.dart';
import 'aiin_ws_stub.dart'
    if (dart.library.io) 'aiin_ws_io.dart'
    if (dart.library.html) 'aiin_ws_web.dart'
    as ws;

export 'aiin_ws.dart';

/// AIIN realtime STT endpoint path.
const String aiinSttRealtimePath = '/speech-to-text/realtime';

/// AIIN streaming TTS endpoint path.
const String aiinTtsStreamPath = '/text-to-speech/stream';

/// BlueTTS stress mode sent on AIIN speech requests. mix honours explicit
/// plus-stress marks and still resolves unmarked homographs automatically.
const String aiinBlueTtsStressMode = 'mix';

/// True when [baseUrl] points at the AIIN gateway host.
bool isAiinVoiceHost(String? baseUrl) {
  final host = Uri.tryParse((baseUrl ?? '').trim())?.host.toLowerCase() ?? '';
  return host == 'aiin.by' || host.endsWith('.aiin.by');
}

/// True when the transcription endpoint speaks AIIN's streaming STT model.
bool isAiinTranscriptionStreamConfig({
  required String? baseUrl,
  required String? modelId,
}) {
  final model = (modelId ?? '').trim().toLowerCase();
  // Accepts the settings/live-catalog aliases (`ain/aiin_transcribe`) and
  // the current docs name (`ain/ain_transcribe_stream`).
  if (!model.contains('transcribe')) return false;
  return isAiinVoiceHost(baseUrl);
}

/// AIIN's realtime STT model alias streams live audio; the batch
/// `/audio/transcriptions` endpoint rejects that alias with
/// `model_not_transcription` and expects `aiin/aiin_transcribe` instead.
String aiinBatchTranscriptionModelId(String modelId) {
  final id = modelId.trim();
  final lower = id.toLowerCase();
  if (lower.contains('aiin_transcribe_stream') ||
      lower.contains('ain_transcribe_stream')) {
    return 'aiin/aiin_transcribe';
  }
  return id;
}

/// True when an `audioTts` endpoint speaks AIIN's streaming TTS protocol.
/// Covers the settings alias (`ain/aiin_speech`) and docs name
/// (`ain/ain_tts`).
bool isAiinTtsStreamEndpoint(MediaEndpoint endpoint) {
  final model = endpoint.modelId.trim().toLowerCase();
  final isAinSpeech =
      model.contains('ain_tts') ||
      model.contains('aiin_tts') ||
      model.contains('ain_speech') ||
      model.contains('aiin_speech');
  if (!isAinSpeech) return false;
  return isAiinVoiceHost(endpoint.baseUrl) || model.startsWith('ain/');
}

/// Canonical AIIN streaming TTS model id for [configured]: the settings
/// alias (`ain/aiin_speech`) maps to the docs streaming model
/// (`ain/ain_tts`).
String aiinTtsModelFor(String? configured) {
  final model = (configured ?? '').trim();
  if (model.isEmpty) return 'ain/ain_tts';
  final lower = model.toLowerCase();
  if (lower.contains('ain_tts') || lower.contains('aiin_tts')) return model;
  return 'ain/ain_tts';
}

/// Explicit transport decision for an `audioTts` endpoint: `streaming`
/// false forces HTTP, true forces the AIIN WebSocket, null keeps the
/// model/host auto-detection.
bool useAiinTtsStreamEndpoint(MediaEndpoint endpoint) {
  if (endpoint.streaming == false) return false;
  if (endpoint.streaming == true) {
    return isAiinVoiceHost(endpoint.baseUrl) ||
        isAiinTtsStreamEndpoint(endpoint);
  }
  return isAiinTtsStreamEndpoint(endpoint);
}

/// Explicit transport decision for a transcription endpoint: `streaming`
/// false forces HTTP batch, true forces the AIIN realtime WebSocket, null
/// keeps the model/host auto-detection.
bool useAiinTranscriptionStreamConfig({
  required String? baseUrl,
  required String? modelId,
  bool? streaming,
}) {
  if (streaming == false) return false;
  if (streaming == true) {
    return isAiinVoiceHost(baseUrl) ||
        isAiinTranscriptionStreamConfig(baseUrl: baseUrl, modelId: modelId);
  }
  return isAiinTranscriptionStreamConfig(baseUrl: baseUrl, modelId: modelId);
}

/// Maps a configured TTS voice to the AIIN wire value: empty → `auto`,
/// `ru`/`en` prefixes force the language, every other voice name is passed
/// through as configured (the endpoint's `/audio/speech/models` catalog is
/// the source of truth for the speaker enum — no hardcoded voice list here).
String aiinVoiceName(String? voice) {
  final v = (voice ?? '').trim().toLowerCase();
  if (v.isEmpty) return 'auto';
  if (v == 'ru' || v == 'en') return v;
  if (v.startsWith('ru-') || v.startsWith('ru_')) return 'ru';
  if (v.startsWith('en-') || v.startsWith('en_')) return 'en';
  return v;
}

/// Thrown when the input audio is not PCM16 WAV (the streaming STT wire
/// requires PCM16 16 kHz); callers may fall back to the batch endpoint.
final class AiinUnsupportedAudioException implements Exception {
  /// Creates the exception.
  const AiinUnsupportedAudioException(this.message);

  /// Why the audio cannot be streamed.
  final String message;

  @override
  String toString() => message;
}

/// Decodes a PCM16 WAV payload to mono 16 kHz little-endian PCM bytes.
/// Returns null for non-WAV/unsupported input.
Uint8List? wavPcm16To16kMono(Uint8List bytes) {
  if (bytes.length < 44) return null;
  if (String.fromCharCodes(bytes.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(bytes.sublist(8, 12)) != 'WAVE') {
    return null;
  }
  final view = ByteData.sublistView(bytes);
  int? format;
  int? channels;
  int? sampleRate;
  int? bits;
  int? dataOffset;
  int? dataLength;
  var offset = 12;
  while (offset + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes.sublist(offset, offset + 4));
    final chunkLength = view.getUint32(offset + 4, Endian.little);
    final body = offset + 8;
    if (id == 'fmt ' && body + 16 <= bytes.length) {
      format = view.getUint16(body, Endian.little);
      channels = view.getUint16(body + 2, Endian.little);
      sampleRate = view.getUint32(body + 4, Endian.little);
      bits = view.getUint16(body + 14, Endian.little);
    } else if (id == 'data') {
      dataOffset = body;
      dataLength = math.min(chunkLength, bytes.length - body);
      break;
    }
    offset = body + chunkLength + (chunkLength.isOdd ? 1 : 0);
  }
  if (format != 1 ||
      bits != 16 ||
      channels == null ||
      channels < 1 ||
      channels > 2 ||
      sampleRate == null ||
      sampleRate <= 0 ||
      dataOffset == null ||
      dataLength == null ||
      dataLength < 2) {
    return null;
  }
  final sampleCount = dataLength ~/ (2 * channels);
  if (sampleCount == 0) return null;
  final mono = Int16List(sampleCount);
  for (var i = 0; i < sampleCount; i++) {
    final base = dataOffset + i * 2 * channels;
    if (channels == 1) {
      mono[i] = view.getInt16(base, Endian.little);
    } else {
      final left = view.getInt16(base, Endian.little);
      final right = view.getInt16(base + 2, Endian.little);
      mono[i] = ((left + right) ~/ 2);
    }
  }
  if (sampleRate == voicePcmSampleRate) {
    final out = Uint8List(mono.length * 2);
    final outView = ByteData.sublistView(out);
    for (var i = 0; i < mono.length; i++) {
      outView.setInt16(i * 2, mono[i], Endian.little);
    }
    return out;
  }
  final outLength = math.max(
    1,
    (mono.length * voicePcmSampleRate / sampleRate).round(),
  );
  final resampled = Uint8List(outLength * 2);
  final outView = ByteData.sublistView(resampled);
  final ratio = sampleRate / voicePcmSampleRate;
  for (var i = 0; i < outLength; i++) {
    final position = i * ratio;
    final index = position.floor();
    final fraction = position - index;
    final a = mono[math.min(index, mono.length - 1)];
    final b = mono[math.min(index + 1, mono.length - 1)];
    final value = (a + (b - a) * fraction).round().clamp(-32768, 32767);
    outView.setInt16(i * 2, value, Endian.little);
  }
  return resampled;
}

/// Encodes raw PCM16 mono 24 kHz as WAV (AIN TTS streaming output format).
Uint8List aiinPcm24kToWav(Uint8List pcm) => encodeWavPcm16(
  pcm,
  format: const VoiceAudioFormat(
    sampleRate: 24000,
    channels: 1,
    bitsPerSample: 16,
  ),
);

Uri _aiinWsUri({
  required String baseUrl,
  required String path,
  required String apiKey,
  Map<String, String>? query,
}) {
  final raw = baseUrl.trim();
  final parsed =
      Uri.tryParse(raw.isEmpty ? 'https://api.aiin.by/v1' : raw) ??
      Uri.parse('https://api.aiin.by/v1');
  final basePath = parsed.path.replaceAll(RegExp(r'/+$'), '');
  final fullPath = basePath.endsWith('/v1')
      ? '$basePath$path'
      : basePath.isEmpty
      ? '/v1$path'
      : '$basePath/v1$path';
  final params = <String, String>{...?query};
  if (apiKey.isNotEmpty) params['token'] = apiKey;
  return parsed.replace(
    scheme: parsed.scheme == 'http' ? 'ws' : 'wss',
    path: fullPath,
    queryParameters: params,
  );
}

Map<String, String> _aiinAuthHeaders(String apiKey) => {
  if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
  if (apiKey.isNotEmpty) 'xi-api-key': apiKey,
};

String _eventType(Map<String, dynamic> json) =>
    (json['type'] ?? json['message_type'] ?? json['event'] ?? '').toString();

String? _eventText(Map<String, dynamic> json) {
  for (final key in const ['text', 'transcript', 'delta']) {
    final value = json[key];
    if (value is String && value.trim().isNotEmpty) return value;
  }
  return null;
}

String? _eventError(Map<String, dynamic> json) {
  final error = json['error'];
  if (error is String && error.isNotEmpty) return error;
  if (error is Map) return jsonEncode(error);
  final detail = json['detail'] ?? json['message'];
  return detail?.toString();
}

/// Transcribes one WAV take over AIIN's realtime streaming STT WebSocket.
///
/// The recorded PCM16 is resampled to 16 kHz mono and streamed as
/// `input_audio_chunk` frames (`commit_strategy=manual`); the final
/// committed transcript is returned.
Future<String> aiinTranscribeStream({
  required Uint8List wav,
  required String baseUrl,
  required String apiKey,
  String? modelId,
  String? language,
  AiinWsConnector? connector,
  Duration timeout = const Duration(seconds: 45),
}) async {
  final pcm = wavPcm16To16kMono(wav);
  if (pcm == null) {
    throw const AiinUnsupportedAudioException(
      'AIIN streaming STT needs PCM16 WAV audio',
    );
  }
  final lang = (language ?? '').trim();
  final uri = _aiinWsUri(
    baseUrl: baseUrl,
    path: aiinSttRealtimePath,
    apiKey: apiKey,
    query: {
      'audio_format': 'pcm_16000',
      'commit_strategy': 'manual',
      if (lang.isNotEmpty) 'language_code': lang,
    },
  );
  final watch = Stopwatch()..start();
  debugPrint(
    '[voice] AIIN STT ws connect host=${uri.host} path=${uri.path} '
    'configured_model=${modelId ?? '-'} pcm_bytes=${pcm.length} '
    'lang=${lang.isEmpty ? 'auto' : lang} auth=${apiKey.isEmpty ? 'none' : 'key'}',
  );
  final connection = await (connector ?? ws.connectAiinWs)(
    uri,
    headers: _aiinAuthHeaders(apiKey),
  );
  debugPrint('[voice] AIIN STT ws connected host=${uri.host}');
  final done = Completer<String>();
  var partial = '';
  late StreamSubscription<dynamic> sub;
  sub = connection.stream.listen(
    (frame) {
      if (done.isCompleted) return;
      if (frame is! String) return;
      Object? decoded;
      try {
        decoded = jsonDecode(frame);
      } on Object {
        return;
      }
      if (decoded is! Map) return;
      final json = Map<String, dynamic>.from(decoded);
      final type = _eventType(json);
      final text = _eventText(json);
      debugPrint(
        '[voice] AIIN STT ws event type=$type '
        'text_chars=${text?.length ?? 0} raw_chars=${frame.length}',
      );
      if (type == 'partial_transcript' ||
          type == 'transcript.delta' ||
          type == 'response.audio_transcript.delta') {
        if (text != null) partial = text;
        return;
      }
      if (type == 'committed_transcript' ||
          type == 'committed_transcript_with_timestamps' ||
          type == 'final_transcript' ||
          type == 'transcript.completed' ||
          type == 'conversation.item.input_audio_transcription.completed' ||
          type == 'response.audio_transcript.done') {
        done.complete(text ?? partial);
        return;
      }
      if (type == 'error' ||
          type == 'session_error' ||
          type == 'invalid_request_error' ||
          json['error'] != null) {
        final message = _eventError(json) ?? frame;
        debugPrint('[voice] AIIN STT ws error event type=$type $message');
        done.completeError(StateError('AIIN STT error: $message'));
      }
    },
    onError: (Object error, StackTrace stack) {
      debugPrint('[voice] AIIN STT ws socket error $error');
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
      debugPrint(
        '[voice] AIIN STT ws socket closed committed=${done.isCompleted}',
      );
      if (done.isCompleted) return;
      if (partial.trim().isNotEmpty) {
        done.complete(partial);
      } else {
        done.completeError(
          StateError('AIIN STT stream closed before committed transcript'),
        );
      }
    },
  );
  try {
    const chunkSize = 4096;
    var sentChunks = 0;
    if (pcm.isEmpty) {
      connection.add(
        jsonEncode({
          'message_type': 'input_audio_chunk',
          'audio_base_64': '',
          'commit': true,
          'sample_rate': voicePcmSampleRate,
        }),
      );
      sentChunks = 1;
    } else {
      for (var offset = 0; offset < pcm.length; offset += chunkSize) {
        final end = math.min(offset + chunkSize, pcm.length);
        final isLast = end >= pcm.length;
        connection.add(
          jsonEncode({
            'message_type': 'input_audio_chunk',
            'audio_base_64': base64Encode(pcm.sublist(offset, end)),
            'commit': isLast,
            'sample_rate': voicePcmSampleRate,
          }),
        );
        sentChunks++;
      }
    }
    debugPrint(
      '[voice] AIIN STT ws sent chunks=$sentChunks bytes=${pcm.length} '
      'commit_strategy=manual',
    );
    final text = await done.future.timeout(
      timeout,
      onTimeout: () =>
          throw TimeoutException('AIIN STT stream timed out', timeout),
    );
    debugPrint(
      '[voice] AIIN STT done ms=${watch.elapsedMilliseconds} '
      'chars=${text.length}',
    );
    return text;
  } finally {
    await sub.cancel();
    await connection.close();
    debugPrint('[voice] AIIN STT ws closed ms=${watch.elapsedMilliseconds}');
  }
}

/// Live realtime STT session kept open while the microphone is recording.
///
/// Unlike [aiinTranscribeStream] (which sends one finished WAV), the caller
/// feeds PCM16 16 kHz chunks as they arrive; the server streams partial
/// transcripts and [finish] commits the last chunk and waits for the
/// committed transcript.
final class AiinRealtimeStSession {
  AiinRealtimeStSession._(
    this._connection,
    this._timeout,
    this._watch,
    this._onPartial,
  );

  /// Number of live realtime STT sockets currently open in this process.
  /// The AIN model allows one active stream; callers use this to avoid
  /// opening a replay stream on top of a recording's monitor stream.
  static int _activeStreams = 0;
  static int get activeStreams => _activeStreams;
  bool _counted = false;
  bool _failed = false;

  /// Whether the server rejected this stream (model busy / slots busy /
  /// service unavailable) or the socket failed before commit.
  bool get isFailed => _failed;

  final AiinWsConnection _connection;
  final Duration _timeout;
  final Stopwatch _watch;
  final void Function(String partial)? _onPartial;
  late final StreamSubscription<dynamic> _sub;
  final Completer<String> _done = Completer<String>();
  final List<int> _pending = <int>[];
  String _partial = '';
  var _chunksSent = 0;
  var _bytesSent = 0;
  var _finished = false;
  var _closed = false;

  /// Opens the ElevenLabs-compatible realtime STT WebSocket.
  static Future<AiinRealtimeStSession> connect({
    required String baseUrl,
    required String apiKey,
    String? language,
    String? modelId,
    AiinWsConnector? connector,
    Duration timeout = const Duration(seconds: 45),
    void Function(String partial)? onPartial,
  }) async {
    final lang = (language ?? '').trim();
    final uri = _aiinWsUri(
      baseUrl: baseUrl,
      path: aiinSttRealtimePath,
      apiKey: apiKey,
      query: {
        'audio_format': 'pcm_16000',
        'commit_strategy': 'manual',
        if (lang.isNotEmpty) 'language_code': lang,
      },
    );
    final watch = Stopwatch()..start();
    debugPrint(
      '[voice] AIIN STT live connect host=${uri.host} path=${uri.path} '
      'configured_model=${modelId ?? '-'} lang=${lang.isEmpty ? 'auto' : lang} '
      'auth=${apiKey.isEmpty ? 'none' : 'key'}',
    );
    final connection = await (connector ?? ws.connectAiinWs)(
      uri,
      headers: _aiinAuthHeaders(apiKey),
    );
    debugPrint('[voice] AIIN STT live connected host=${uri.host}');
    final session = AiinRealtimeStSession._(
      connection,
      timeout,
      watch,
      onPartial,
    );
    session._counted = true;
    _activeStreams++;
    // A protocol error can arrive before `finish()` attaches its awaiter
    // (e.g. the server rejects the second concurrent stream with model
    // busy). Mark the future handled now so Dart never reports it as an
    // unhandled async error; `finish()` still awaits the same error.
    unawaited(session._done.future.then<void>((_) {}, onError: (Object _) {}));
    session._sub = connection.stream.listen(
      session._onFrame,
      onError: (Object error, StackTrace stack) {
        session._failed = true;
        debugPrint('[voice] AIIN STT live socket error $error');
        if (!session._done.isCompleted) {
          session._done.completeError(error, stack);
        }
      },
      onDone: () {
        debugPrint(
          '[voice] AIIN STT live socket closed '
          'committed=${session._done.isCompleted}',
        );
        if (session._done.isCompleted) return;
        if (session._partial.trim().isNotEmpty) {
          session._done.complete(session._partial);
        } else {
          session._failed = true;
          session._done.completeError(
            StateError(
              'AIIN STT live stream closed before committed transcript',
            ),
          );
        }
      },
    );
    return session;
  }

  void _onFrame(dynamic frame) {
    if (_done.isCompleted) return;
    if (frame is! String) return;
    Object? decoded;
    try {
      decoded = jsonDecode(frame);
    } on Object {
      return;
    }
    if (decoded is! Map) return;
    final json = Map<String, dynamic>.from(decoded);
    final type = _eventType(json);
    final text = _eventText(json);
    debugPrint(
      '[voice] AIIN STT live event type=$type '
      'text_chars=${text?.length ?? 0} raw_chars=${frame.length}',
    );
    if (type == 'partial_transcript' ||
        type == 'transcript.delta' ||
        type == 'response.audio_transcript.delta') {
      if (text != null) {
        _partial = text;
        debugPrint('[voice] AIIN STT live partial chars=${text.length}');
        _onPartial?.call(text);
      }
      return;
    }
    if (type == 'committed_transcript' ||
        type == 'committed_transcript_with_timestamps' ||
        type == 'final_transcript' ||
        type == 'transcript.completed' ||
        type == 'conversation.item.input_audio_transcription.completed' ||
        type == 'response.audio_transcript.done') {
      _done.complete(text ?? _partial);
      return;
    }
    if (type == 'error' ||
        type == 'session_error' ||
        type == 'invalid_request_error' ||
        json['error'] != null) {
      final message = _eventError(json) ?? frame;
      _failed = true;
      debugPrint('[voice] AIIN STT live error event type=$type $message');
      _done.completeError(StateError('AIIN STT error: $message'));
    }
  }

  void _send(List<int> bytes, {required bool commit}) {
    if (_closed) return;
    _chunksSent++;
    _bytesSent += bytes.length;
    _connection.add(
      jsonEncode({
        'message_type': 'input_audio_chunk',
        'audio_base_64': base64Encode(bytes),
        'commit': commit,
        'sample_rate': voicePcmSampleRate,
      }),
    );
    if (_chunksSent == 1 || commit || _chunksSent % 100 == 0) {
      debugPrint(
        '[voice] AIIN STT live send #$_chunksSent bytes=${bytes.length} '
        'commit=$commit at_ms=${_watch.elapsedMilliseconds}',
      );
    }
  }

  /// Wire chunk size: 1024 bytes = 512 PCM16 samples = 32 ms at 16 kHz.
  /// Matches Handy's Silero VAD frame (512 samples; Earshot uses 16 ms) and
  /// keeps the server's partial transcripts fresh without a frame per poll.
  static const int chunkBytes = 1024;

  /// Feeds another PCM16 16 kHz mono chunk captured from the microphone.
  void addPcm(Uint8List pcm) {
    if (_finished || _closed || pcm.isEmpty) return;
    _pending.addAll(pcm);
    while (_pending.length >= chunkBytes) {
      final chunk = _pending.sublist(0, chunkBytes);
      _pending.removeRange(0, chunkBytes);
      _send(chunk, commit: false);
    }
  }

  /// Commits the last chunk and resolves with the committed transcript.
  Future<String> finish() async {
    if (_finished) {
      throw StateError('AIIN STT live session already finished');
    }
    _finished = true;
    final remainder = List<int>.from(_pending);
    _pending.clear();
    _send(remainder, commit: true);
    try {
      final text = await _done.future.timeout(
        _timeout,
        onTimeout: () =>
            throw TimeoutException('AIIN STT live stream timed out', _timeout),
      );
      debugPrint(
        '[voice] AIIN STT live done ms=${_watch.elapsedMilliseconds} '
        'chunks=$_chunksSent bytes=$_bytesSent chars=${text.length}',
      );
      return text;
    } finally {
      await _close();
    }
  }

  /// Aborts the session without committing (barge-in / teardown).
  Future<void> cancel() async {
    _finished = true;
    _pending.clear();
    if (!_done.isCompleted) {
      _done.completeError(StateError('AIIN STT live cancelled'));
    }
    await _close();
  }

  Future<void> _close() async {
    if (_closed) return;
    _closed = true;
    if (_counted) {
      _counted = false;
      _activeStreams = _activeStreams <= 0 ? 0 : _activeStreams - 1;
    }
    await _sub.cancel();
    try {
      await _connection.close();
    } on Object {
      // Best effort.
    }
    debugPrint('[voice] AIIN STT live closed ms=${_watch.elapsedMilliseconds}');
  }
}

/// Reusable AIIN TTS WebSocket session.
///
/// The AIIN streaming protocol keeps one WebSocket alive across phrases:
/// `session.update` (once per voice) → `text.delta` + `text.done` →
/// binary PCM frames → `audio.done`, then the next phrase may reuse the
/// same socket. This class serializes [synthesize] calls (one phrase at a
/// time), reconnects lazily after an error/close/cancel, and keeps the
/// handshake (0.5–0.8 s to `api.aiin.by`) out of subsequent replies.
final class AiinTtsSession {
  /// Creates a reusable session for one endpoint/model/voice family.
  AiinTtsSession({
    required this.baseUrl,
    required this.apiKey,
    required this.modelId,
    this.connector,
    this.timeout = const Duration(seconds: 45),
    this.idleReconnectAfter = const Duration(seconds: 55),
  });

  /// AIIN gateway base URL (`https://api.aiin.by/v1`).
  final String baseUrl;

  /// Bearer key sent in the auth headers and `?token=`.
  final String apiKey;

  /// Configured model id (`ain/ain_tts`, `aiin/aiin_speech`, …).
  final String modelId;

  /// Test/production WebSocket connector override.
  final AiinWsConnector? connector;

  /// Per-phrase timeout waiting for `audio.done`.
  final Duration timeout;

  /// Reconnect a reused socket that has been idle longer than this before
  /// sending the next phrase: AIIN closes idle TTS websockets server-side
  /// (a long spoken reply can outlive the socket), and writing to the stale
  /// socket then fails with `stream closed before audio.done`.
  final Duration idleReconnectAfter;

  DateTime? _lastActivityAt;
  AiinWsConnection? _connection;
  Future<AiinWsConnection>? _connecting;
  StreamSubscription<dynamic>? _subscription;
  int _generation = 0;
  String? _sessionVoice;
  Future<void> _queue = Future<void>.value();
  _AiinTtsRequest? _current;
  bool _closed = false;
  int _pending = 0;

  /// True when no phrase is queued or streaming on this session.
  bool get isIdle => _pending == 0 && !_closed;

  /// Streams PCM16 24 kHz mono chunks for [text].
  ///
  /// Multiple calls are queued and processed in order on the same socket;
  /// a cancelled/interrupted phrase closes the socket so the next call
  /// starts from a clean protocol state.
  Stream<Uint8List> synthesize(String text, {String? voice}) {
    final trimmed = text.trim();
    final request = _AiinTtsRequest();
    if (trimmed.isEmpty) {
      request.controller.addError(StateError('text is required'));
      request.controller.close();
      return request.controller.stream;
    }
    if (_closed) {
      request.controller.addError(StateError('AIIN TTS session is closed'));
      request.controller.close();
      return request.controller.stream;
    }
    _pending++;
    request.controller.onListen = () =>
        unawaited(_enqueue(request, trimmed, voice));
    request.controller.onCancel = () => _cancel(request);
    return request.controller.stream;
  }

  /// Starts one live assistant turn on the persistent socket: [turn] buffers
  /// text deltas until the connection is ready, forwards them as
  /// `text.delta` messages and finishes with `text.done`; the server starts
  /// emitting audio frames as soon as the first clause is ready.
  AiinLiveTurn startLive({String? voice}) {
    final turn = AiinLiveTurn._(this, voice);
    _pending++;
    unawaited(_enqueueLive(turn));
    return turn;
  }

  Future<void> _enqueueLive(AiinLiveTurn turn) async {
    final previous = _queue;
    final gate = Completer<void>();
    _queue = gate.future;
    try {
      await previous;
      if (turn._cancelled) return;
      if (_closed) {
        _failRequest(turn._request, StateError('AIIN TTS session is closed'));
        return;
      }
      final connection = await _ensureConnection();
      if (turn._cancelled) return;
      final usedVoice = aiinVoiceName(turn._voice);
      if (_sessionVoice != usedVoice) {
        _sendSessionUpdate(connection, usedVoice);
        _sessionVoice = usedVoice;
      }
      final request = turn._request;
      request.watch.start();
      _current = request;
      turn._activate(connection);
      debugPrint(
        '[voice] AIIN TTS live turn chars=${turn._bufferedChars} '
        'voice=$usedVoice',
      );
      await _waitTtsDone(request);
    } on Object catch (error, stack) {
      _failRequest(turn._request, error, stack);
      await _dropConnection();
    } finally {
      if (identical(_current, turn._request)) _current = null;
      _releaseRequest(turn._request);
      gate.complete();
      turn._close();
    }
  }

  /// Waits for `audio.done` with an INACTIVITY watchdog: every audio frame
  /// resets the timer, so a long answer streams to completion while a
  /// genuinely stalled socket still fails after [timeout].
  Future<void> _waitTtsDone(_AiinTtsRequest request) async {
    Timer? timer;
    void arm() {
      timer?.cancel();
      timer = Timer(timeout, () {
        if (request.done.isCompleted) return;
        _failRequest(
          request,
          TimeoutException('AIIN TTS stream timed out', timeout),
          StackTrace.current,
        );
        unawaited(_dropConnection());
      });
    }

    request.onActivity = arm;
    arm();
    try {
      await request.done.future;
    } finally {
      timer?.cancel();
      request.onActivity = null;
    }
  }

  void _cancelLiveTurn(AiinLiveTurn turn) {
    final request = turn._request;
    request.cancelled = true;
    _releaseRequest(request);
    if (!request.done.isCompleted) request.done.complete();
    if (identical(_current, request)) {
      _current = null;
      unawaited(_dropConnection());
    }
  }

  void _sendTextDelta(AiinWsConnection connection, String text) {
    _lastActivityAt = DateTime.now();
    connection.add(
      jsonEncode({'type': 'text.delta', 'text': text, 'delta': text}),
    );
  }

  void _sendTextDone(AiinWsConnection connection) {
    _lastActivityAt = DateTime.now();
    connection.add(jsonEncode({'type': 'text.done'}));
  }

  Future<void> _enqueue(
    _AiinTtsRequest request,
    String text,
    String? voice,
  ) async {
    final previous = _queue;
    final gate = Completer<void>();
    _queue = gate.future;
    try {
      await previous;
      if (request.cancelled) {
        if (!request.controller.isClosed) await request.controller.close();
        return;
      }
      await _runRequest(request, text, voice);
    } finally {
      _releaseRequest(request);
      gate.complete();
    }
  }

  void _releaseRequest(_AiinTtsRequest request) {
    if (request.released) return;
    request.released = true;
    if (_pending > 0) _pending--;
  }

  Future<void> _runRequest(
    _AiinTtsRequest request,
    String text,
    String? voice,
  ) async {
    try {
      final connection = await _ensureConnection();
      if (request.cancelled) return;
      final usedVoice = aiinVoiceName(voice);
      if (_sessionVoice != usedVoice) {
        _sendSessionUpdate(connection, usedVoice);
        _sessionVoice = usedVoice;
      }
      request.watch.start();
      _current = request;
      debugPrint(
        '[voice] AIIN TTS session phrase chars=${text.length} '
        'voice=$usedVoice',
      );
      connection.add(
        jsonEncode({'type': 'text.delta', 'text': text, 'delta': text}),
      );
      connection.add(jsonEncode({'type': 'text.done'}));
      await _waitTtsDone(request);
      if (request.error != null && !request.controller.isClosed) {
        // Errors raised by the socket listener were already added there;
        // errors from the timeout/ensure path are added in the catch below.
      }
    } on Object catch (error, stack) {
      _failRequest(request, error, stack);
      await _dropConnection();
    } finally {
      if (identical(_current, request)) _current = null;
      _releaseRequest(request);
      if (!request.controller.isClosed) await request.controller.close();
    }
  }

  /// Opens the WebSocket and configures the session voice ahead of the
  /// first reply (called when a voice call starts so the TLS/WS handshake
  /// overlaps the user's first utterance). Best effort: a failed prewarm
  /// leaves the session lazy — the first [synthesize] reconnects.
  Future<void> prewarm({String? voice}) async {
    if (_closed || _connection != null) return;
    try {
      final connection = await _ensureConnection();
      final usedVoice = aiinVoiceName(voice);
      if (_sessionVoice != usedVoice) {
        _sendSessionUpdate(connection, usedVoice);
        _sessionVoice = usedVoice;
      }
    } on Object catch (error) {
      debugPrint('[voice] AIIN TTS prewarm failed ($error)');
    }
  }

  Future<AiinWsConnection> _ensureConnection() {
    if (_closed) {
      return Future<AiinWsConnection>.error(
        StateError('AIIN TTS session is closed'),
      );
    }
    final existing = _connection;
    if (existing != null) {
      final last = _lastActivityAt;
      if (last != null &&
          DateTime.now().difference(last) > idleReconnectAfter) {
        final inFlight = _connecting;
        if (inFlight != null) return inFlight;
        final future = _reconnectIdle(existing);
        _connecting = future;
        return future.whenComplete(() {
          if (identical(_connecting, future)) _connecting = null;
        });
      }
      return Future<AiinWsConnection>.value(existing);
    }
    final inFlight = _connecting;
    if (inFlight != null) return inFlight;
    final future = _openConnection();
    _connecting = future;
    return future.whenComplete(() {
      if (identical(_connecting, future)) _connecting = null;
    });
  }

  Future<AiinWsConnection> _reconnectIdle(AiinWsConnection stale) async {
    final last = _lastActivityAt;
    debugPrint(
      '[voice] AIIN TTS session idle '
      '${last == null ? '?' : DateTime.now().difference(last).inMilliseconds}ms '
      '— reconnecting before next phrase',
    );
    if (identical(_connection, stale)) await _dropConnection();
    return _openConnection();
  }

  Future<AiinWsConnection> _openConnection() async {
    if (_closed) throw StateError('AIIN TTS session is closed');
    final uri = _aiinWsUri(
      baseUrl: baseUrl,
      path: aiinTtsStreamPath,
      apiKey: apiKey,
    );
    final watch = Stopwatch()..start();
    final connection = await (connector ?? ws.connectAiinWs)(
      uri,
      headers: _aiinAuthHeaders(apiKey),
    );
    if (_closed) {
      await connection.close();
      throw StateError('AIIN TTS session is closed');
    }
    final generation = ++_generation;
    _connection = connection;
    _lastActivityAt = DateTime.now();
    _sessionVoice = null;
    debugPrint(
      '[voice] AIIN TTS session connected host=${uri.host} '
      'ms=${watch.elapsedMilliseconds}',
    );
    _subscription = connection.stream.listen(
      (frame) => _onFrame(generation, frame),
      onError: (Object error, StackTrace stack) =>
          _onSocketError(generation, error, stack),
      onDone: () => _onSocketDone(generation),
    );
    return connection;
  }

  void _sendSessionUpdate(AiinWsConnection connection, String usedVoice) {
    final model = aiinTtsModelFor(modelId);
    final session = <String, Object?>{
      'model': model,
      'voice': usedVoice,
      'response_format': 'pcm',
      'output_format': 'pcm',
      'audio_format': 'pcm_24000',
      'sample_rate': 24000,
      'stress_mode': aiinBlueTtsStressMode,
    };
    connection.add(
      jsonEncode({'type': 'session.update', ...session, 'session': session}),
    );
    debugPrint(
      '[voice] AIIN TTS ws sent session.update '
      '($model/$usedVoice/pcm24k)',
    );
  }

  void _onFrame(int generation, dynamic frame) {
    if (generation != _generation) return;
    _lastActivityAt = DateTime.now();
    final request = _current;
    if (frame is List<int>) {
      if (request == null || frame.isEmpty || request.cancelled) return;
      request.frames++;
      request.bytes += frame.length;
      request.onActivity?.call();
      if (request.frames <= 2 || request.frames % 25 == 0) {
        debugPrint(
          '[voice] AIIN TTS ws frame #${request.frames} '
          'bytes=${frame.length} at_ms=${request.watch.elapsedMilliseconds}',
        );
      }
      if (!request.controller.isClosed) {
        request.controller.add(Uint8List.fromList(frame));
      }
      return;
    }
    if (frame is! String) return;
    Object? decoded;
    try {
      decoded = jsonDecode(frame);
    } on Object {
      return;
    }
    if (decoded is! Map) return;
    final json = Map<String, dynamic>.from(decoded);
    final type = _eventType(json);
    if (type == 'error' ||
        type == 'session_error' ||
        type == 'invalid_request_error') {
      final message = _eventError(json) ?? frame;
      debugPrint('[voice] AIIN TTS ws error event type=$type $message');
      if (request != null) {
        _failRequest(request, StateError('AIIN TTS error: $message'));
      }
      unawaited(_dropConnection());
      return;
    }
    if (type == 'audio.done' ||
        type == 'response.audio.done' ||
        type == 'text.audio.done' ||
        type == 'done') {
      if (request == null) return;
      debugPrint(
        '[voice] AIIN TTS done ms=${request.watch.elapsedMilliseconds} '
        'frames=${request.frames} bytes=${request.bytes}',
      );
      request.completedNormally = true;
      if (!request.done.isCompleted) request.done.complete();
    }
  }

  void _onSocketError(int generation, Object error, StackTrace stack) {
    if (generation != _generation) return;
    final request = _current;
    if (request != null) _failRequest(request, error, stack);
    _connection = null;
    _subscription = null;
    _sessionVoice = null;
  }

  void _onSocketDone(int generation) {
    if (generation != _generation) return;
    final request = _current;
    _connection = null;
    _subscription = null;
    _sessionVoice = null;
    if (request != null && !request.done.isCompleted) {
      _failRequest(
        request,
        StateError('AIIN TTS stream closed before audio.done'),
      );
    }
  }

  void _failRequest(
    _AiinTtsRequest request,
    Object error, [
    StackTrace? stack,
  ]) {
    if (request.done.isCompleted) return;
    request.error = error;
    request.stack = stack;
    if (!request.cancelled && !request.controller.isClosed) {
      request.controller.addError(error, stack);
    }
    request.done.complete();
  }

  void _cancel(_AiinTtsRequest request) {
    if (request.completedNormally || request.cancelled) return;
    request.cancelled = true;
    _releaseRequest(request);
    if (!request.done.isCompleted) request.done.complete();
    if (identical(_current, request)) {
      _current = null;
      unawaited(_dropConnection());
    }
  }

  Future<void> _dropConnection() async {
    final subscription = _subscription;
    final connection = _connection;
    _subscription = null;
    _connection = null;
    _sessionVoice = null;
    _generation++;
    try {
      await subscription?.cancel();
    } on Object {
      // Best effort.
    }
    try {
      await connection?.close();
    } on Object {
      // Best effort.
    }
  }

  /// Closes the persistent socket; a later [synthesize] on a closed session
  /// fails rather than reconnecting.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final request = _current;
    _current = null;
    if (request != null && !request.done.isCompleted) {
      request.done.complete();
    }
    await _dropConnection();
  }
}

/// Live text turn over [AiinTtsSession]'s persistent WebSocket.
final class AiinLiveTurn implements VoiceTtsTurnStream {
  AiinLiveTurn._(this._session, this._voice) {
    _request.controller.onCancel = () {
      if (!_cancelled && !_finished) unawaited(cancel());
    };
  }

  final AiinTtsSession _session;
  final String? _voice;
  final _AiinTtsRequest _request = _AiinTtsRequest();
  final List<String> _buffered = [];
  AiinWsConnection? _connection;
  bool _finished = false;
  bool _cancelled = false;
  bool _closed = false;

  int get _bufferedChars =>
      _buffered.fold<int>(0, (sum, text) => sum + text.length);

  @override
  Stream<Uint8List> get audio => _request.controller.stream;

  @override
  void addText(String text) {
    if (_cancelled || _finished || text.isEmpty) return;
    final connection = _connection;
    if (connection != null) {
      _session._sendTextDelta(connection, text);
    } else {
      _buffered.add(text);
    }
  }

  @override
  void finish() {
    if (_cancelled || _finished) return;
    _finished = true;
    final connection = _connection;
    if (connection != null) _session._sendTextDone(connection);
  }

  void _activate(AiinWsConnection connection) {
    _connection = connection;
    for (final text in _buffered) {
      _session._sendTextDelta(connection, text);
    }
    _buffered.clear();
    if (_finished) _session._sendTextDone(connection);
  }

  @override
  Future<void> cancel() async {
    if (_cancelled) return;
    _cancelled = true;
    _buffered.clear();
    _session._cancelLiveTurn(this);
    _close();
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    if (!_request.controller.isClosed) {
      unawaited(_request.controller.close());
    }
  }
}

final class _AiinTtsRequest {
  final StreamController<Uint8List> controller = StreamController<Uint8List>();
  final Completer<void> done = Completer<void>();
  final Stopwatch watch = Stopwatch();
  Object? error;
  StackTrace? stack;
  int frames = 0;
  int bytes = 0;
  bool cancelled = false;
  bool completedNormally = false;
  bool released = false;

  /// Called on every audio frame so the per-request watchdog measures
  /// INACTIVITY, not total synthesis time (a long multi-sentence reply can
  /// legitimately stream audio for more than the old fixed 45 s window).
  void Function()? onActivity;
}

/// Streams raw PCM16 24 kHz mono chunks from AIIN's TTS WebSocket
/// (`session.update` → `text.delta` → `text.done`; binary frames and
/// `audio.done`). Callers wrap the chunks in WAV for playback.
Stream<Uint8List> aiinSynthesizeStream({
  required String text,
  required String baseUrl,
  required String apiKey,
  String? modelId,
  String? voice,
  AiinWsConnector? connector,
  Duration timeout = const Duration(seconds: 45),
}) async* {
  final trimmed = text.trim();
  if (trimmed.isEmpty) throw StateError('text is required');
  final usedModel = aiinTtsModelFor(modelId);
  final usedVoice = aiinVoiceName(voice);
  final uri = _aiinWsUri(
    baseUrl: baseUrl,
    path: aiinTtsStreamPath,
    apiKey: apiKey,
  );
  final watch = Stopwatch()..start();
  debugPrint(
    '[voice] AIIN TTS ws connect host=${uri.host} path=${uri.path} '
    'configured_model=${modelId ?? '-'} stream_model=$usedModel '
    'chars=${trimmed.length} voice=$usedVoice',
  );
  final connection = await (connector ?? ws.connectAiinWs)(
    uri,
    headers: _aiinAuthHeaders(apiKey),
  );
  debugPrint('[voice] AIIN TTS ws connected host=${uri.host}');
  var frameCount = 0;
  var byteCount = 0;
  try {
    final session = <String, Object?>{
      'model': usedModel,
      'voice': usedVoice,
      'response_format': 'pcm',
      'output_format': 'pcm',
      'audio_format': 'pcm_24000',
      'sample_rate': 24000,
      'stress_mode': aiinBlueTtsStressMode,
    };
    connection.add(
      jsonEncode({'type': 'session.update', ...session, 'session': session}),
    );
    connection.add(
      jsonEncode({'type': 'text.delta', 'text': trimmed, 'delta': trimmed}),
    );
    connection.add(jsonEncode({'type': 'text.done'}));
    debugPrint(
      '[voice] AIIN TTS ws sent session.update ($usedModel/$usedVoice/pcm24k) '
      'text.delta chars=${trimmed.length} text.done',
    );
    var gotAudio = false;
    await for (final frame in connection.stream.timeout(timeout)) {
      if (frame is List<int>) {
        if (frame.isNotEmpty) {
          gotAudio = true;
          frameCount++;
          byteCount += frame.length;
          debugPrint(
            '[voice] AIIN TTS ws frame #$frameCount bytes=${frame.length} '
            'at_ms=${watch.elapsedMilliseconds}',
          );
          yield Uint8List.fromList(frame);
        }
        continue;
      }
      if (frame is! String) continue;
      Object? decoded;
      try {
        decoded = jsonDecode(frame);
      } on Object {
        continue;
      }
      if (decoded is! Map) continue;
      final json = Map<String, dynamic>.from(decoded);
      final type = _eventType(json);
      debugPrint('[voice] AIIN TTS ws event type=$type');
      if (type == 'error' ||
          type == 'session_error' ||
          type == 'invalid_request_error') {
        final message = _eventError(json) ?? frame;
        debugPrint('[voice] AIIN TTS ws error event type=$type $message');
        throw StateError('AIIN TTS error: $message');
      }
      if (type == 'audio.done' ||
          type == 'response.audio.done' ||
          type == 'text.audio.done' ||
          type == 'done') {
        debugPrint(
          '[voice] AIIN TTS done ms=${watch.elapsedMilliseconds} '
          'frames=$frameCount bytes=$byteCount',
        );
        return;
      }
      // Some servers deliver base64 audio deltas as JSON instead of binary.
      if (type == 'audio.delta' || type == 'response.audio.delta') {
        final data = (json['audio'] ?? json['delta'] ?? json['data']);
        if (data is String && data.isNotEmpty) {
          try {
            final bytes = base64Decode(data);
            if (bytes.isNotEmpty) {
              gotAudio = true;
              yield bytes;
            }
          } on Object {
            // Not base64 audio — ignore the heterogeneous delta.
          }
        }
      }
    }
    if (!gotAudio) {
      throw StateError('AIIN TTS stream ended without audio');
    }
  } finally {
    await connection.close();
    debugPrint(
      '[voice] AIIN TTS ws closed ms=${watch.elapsedMilliseconds} '
      'frames=$frameCount bytes=$byteCount',
    );
  }
}
