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
import 'package:fa/services/media_models_store.dart';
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
  if (!model.contains('transcribe_stream') &&
      !model.contains('ain_transcribe')) {
    return false;
  }
  return isAiinVoiceHost(baseUrl) || model.startsWith('ain/');
}

/// True when an `audioTts` endpoint speaks AIIN's streaming TTS protocol.
bool isAiinTtsStreamEndpoint(MediaEndpoint endpoint) {
  final model = endpoint.modelId.trim().toLowerCase();
  if (!model.contains('ain_tts')) return false;
  return isAiinVoiceHost(endpoint.baseUrl) || model.startsWith('ain/');
}

/// Maps a configured TTS voice to AIIN's `auto|ru|en` voice names.
String aiinVoiceName(String? voice) {
  final v = (voice ?? '').trim().toLowerCase();
  if (v == 'auto' || v == 'ru' || v == 'en') return v;
  if (v.startsWith('ru')) return 'ru';
  if (v.startsWith('en')) return 'en';
  return 'auto';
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
    (json['type'] ?? json['event'] ?? '').toString();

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
      if (modelId != null && modelId.trim().isNotEmpty)
        'model_id': modelId.trim(),
    },
  );
  final watch = Stopwatch()..start();
  debugPrint(
    '[voice] AIIN STT ws path=${uri.path} pcm_bytes=${pcm.length} '
    'lang=${lang.isEmpty ? 'auto' : lang}',
  );
  final connection = await (connector ?? ws.connectAiinWs)(
    uri,
    headers: _aiinAuthHeaders(apiKey),
  );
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
          type == 'invalid_request_error') {
        done.completeError(
          StateError('AIIN STT error: ${_eventError(json) ?? frame}'),
        );
      }
    },
    onError: (Object error, StackTrace stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: () {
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
    if (pcm.isEmpty) {
      connection.add(
        jsonEncode({
          'type': 'input_audio_chunk',
          'audio_base_64': '',
          'commit': true,
          'sample_rate': voicePcmSampleRate,
        }),
      );
    } else {
      for (var offset = 0; offset < pcm.length; offset += chunkSize) {
        final end = math.min(offset + chunkSize, pcm.length);
        final isLast = end >= pcm.length;
        connection.add(
          jsonEncode({
            'type': 'input_audio_chunk',
            'audio_base_64': base64Encode(pcm.sublist(offset, end)),
            'commit': isLast,
            'sample_rate': voicePcmSampleRate,
          }),
        );
      }
    }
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
  }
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
  final usedModel = (modelId == null || modelId.trim().isEmpty)
      ? 'ain/ain_tts'
      : modelId.trim();
  final usedVoice = aiinVoiceName(voice);
  final uri = _aiinWsUri(
    baseUrl: baseUrl,
    path: aiinTtsStreamPath,
    apiKey: apiKey,
  );
  final watch = Stopwatch()..start();
  debugPrint(
    '[voice] AIIN TTS ws path=${uri.path} chars=${trimmed.length} '
    'voice=$usedVoice',
  );
  final connection = await (connector ?? ws.connectAiinWs)(
    uri,
    headers: _aiinAuthHeaders(apiKey),
  );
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
    };
    connection.add(
      jsonEncode({'type': 'session.update', ...session, 'session': session}),
    );
    connection.add(
      jsonEncode({'type': 'text.delta', 'text': trimmed, 'delta': trimmed}),
    );
    connection.add(jsonEncode({'type': 'text.done'}));
    var gotAudio = false;
    await for (final frame in connection.stream.timeout(timeout)) {
      if (frame is List<int>) {
        if (frame.isNotEmpty) {
          gotAudio = true;
          frameCount++;
          byteCount += frame.length;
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
      if (type == 'error' ||
          type == 'session_error' ||
          type == 'invalid_request_error') {
        throw StateError('AIIN TTS error: ${_eventError(json) ?? frame}');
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
  }
}
