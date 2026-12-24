/// OpenRouter-compatible speech-to-text and streaming text-to-speech wire.
///
/// The adapters are pure Dart (no `dart:io`): they use `package:http`, accept
/// an injectable client for deterministic tests, and never log credentials.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Endpoint and credential settings for the OpenRouter audio adapters.
final class OpenRouterAudioConfig {
  /// Creates audio configuration; [apiKey] is required.
  OpenRouterAudioConfig({
    required this.apiKey,
    String baseUrl = 'https://openrouter.ai/api/v1',
    this.referer = 'https://fa1.dev',
    this.appTitle = 'flutter_agent_harness',
    this.sttModel = 'google/gemini-2.5-flash-lite',
    this.ttsModel = 'openai/gpt-audio-mini',
    this.voice = 'alloy',
  }) : baseUrl = baseUrl.replaceAll(RegExp(r'/+$'), ''),
       assert(apiKey.isNotEmpty);

  /// Provider API key (resolved by the host; never persisted/logged here).
  final String apiKey;

  /// API root, e.g. `https://openrouter.ai/api/v1`.
  final String baseUrl;

  /// Optional `HTTP-Referer` identification header.
  final String referer;

  /// Optional `X-Title` identification header.
  final String appTitle;

  /// Default STT model id.
  final String sttModel;

  /// Default TTS model id.
  final String ttsModel;

  /// Default TTS voice id.
  final String voice;

  /// Chat-completions endpoint URL.
  Uri get chatCompletionsUri => Uri.parse('$baseUrl/chat/completions');

  /// Request headers (no credentials are ever logged by these adapters).
  Map<String, String> get headers => {
    'Content-Type': 'application/json',
    'Authorization': 'Bearer $apiKey',
    'HTTP-Referer': referer,
    'X-Title': appTitle,
  };
}

/// Typed audio-wire failure (HTTP or malformed payload).
final class OpenRouterAudioException implements Exception {
  /// Creates an exception.
  const OpenRouterAudioException(this.message, {this.statusCode});

  /// Human-readable diagnostic without credentials.
  final String message;

  /// HTTP status when available.
  final int? statusCode;

  @override
  String toString() =>
      'OpenRouterAudioException(statusCode: $statusCode, $message)';
}

/// One decoded streaming TTS delta.
final class OpenRouterAudioDelta {
  /// Creates a delta.
  const OpenRouterAudioDelta({this.text, this.audio});

  /// Text delta accompanying the audio (may be null).
  final String? text;

  /// PCM16 audio chunk (may be null).
  final Uint8List? audio;
}

/// Speech-to-text over OpenRouter/OpenAI-compatible chat completions.
final class OpenRouterSttClient {
  /// Creates a client with [config] and an optional injectable [client].
  OpenRouterSttClient(this.config, {http.Client? client})
    : _client = client ?? http.Client();

  /// Connection settings.
  final OpenRouterAudioConfig config;
  final http.Client _client;

  /// Transcribes [wavBytes] (or any OpenAI-supported audio format) to text.
  Future<String> transcribe(
    Uint8List wavBytes, {
    String? model,
    String? language,
    String? prompt,
  }) async {
    final instruction =
        prompt ??
        (language == null || language.isEmpty
            ? 'Transcribe the speech verbatim. Output only text.'
            : 'Transcribe the $language speech verbatim. Output only text.');
    final body = jsonEncode({
      'model': model ?? config.sttModel,
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': instruction},
            {
              'type': 'input_audio',
              'input_audio': {'data': base64Encode(wavBytes), 'format': 'wav'},
            },
          ],
        },
      ],
    });
    final response = await _post(body);
    final decoded = _decodeJson(response, 'STT');
    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const OpenRouterAudioException('STT response has no choices');
    }
    final message = (choices.first as Map)['message'];
    if (message is! Map) {
      throw const OpenRouterAudioException('STT response has no message');
    }
    final content = message['content'];
    if (content is String) return content.trim();
    if (content is List) {
      final parts = <String>[];
      for (final item in content) {
        if (item is Map && item['text'] is String) {
          parts.add(item['text'] as String);
        }
      }
      return parts.join().trim();
    }
    throw const OpenRouterAudioException('STT response has no text content');
  }

  Future<String> _post(String body) async {
    final request = http.Request('POST', config.chatCompletionsUri)
      ..headers.addAll(config.headers)
      ..body = body;
    final response = await _client.send(request);
    final text = await response.stream.bytesToString();
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw OpenRouterAudioException(
        'STT request failed: $text',
        statusCode: response.statusCode,
      );
    }
    return text;
  }
}

/// Streaming text-to-speech over OpenRouter/OpenAI-compatible audio output.
final class OpenRouterTtsClient {
  /// Creates a client with [config] and an optional injectable [client].
  OpenRouterTtsClient(this.config, {http.Client? client})
    : _client = client ?? http.Client();

  /// Connection settings.
  final OpenRouterAudioConfig config;
  final http.Client _client;

  /// Streams PCM16 chunks and optional text deltas for [text].
  Stream<OpenRouterAudioDelta> synthesize(
    String text, {
    String? model,
    String? voice,
    String? format,
  }) async* {
    final body = jsonEncode({
      'model': model ?? config.ttsModel,
      'messages': [
        {'role': 'user', 'content': text},
      ],
      'modalities': ['text', 'audio'],
      'audio': {'voice': voice ?? config.voice, 'format': format ?? 'pcm16'},
      'stream': true,
    });
    final request = http.Request('POST', config.chatCompletionsUri)
      ..headers.addAll(config.headers)
      ..body = body;
    final response = await _client.send(request);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final errorBody = await response.stream.bytesToString();
      throw OpenRouterAudioException(
        'TTS request failed: $errorBody',
        statusCode: response.statusCode,
      );
    }
    await for (final line
        in response.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith(':')) continue;
      if (!trimmed.startsWith('data:')) continue;
      final payload = trimmed.substring(5).trim();
      if (payload == '[DONE]') break;
      final delta = _decodeDelta(payload);
      if (delta != null) yield delta;
    }
  }

  OpenRouterAudioDelta? _decodeDelta(String payload) {
    late final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } on FormatException catch (error) {
      throw OpenRouterAudioException('invalid TTS SSE payload: $error');
    }
    if (decoded is! Map) {
      throw const OpenRouterAudioException('TTS SSE payload is not an object');
    }
    final choices = decoded['choices'];
    if (choices is! List) return null;
    String? text;
    Uint8List? audio;
    for (final choice in choices) {
      if (choice is! Map) continue;
      final delta = choice['delta'];
      if (delta is! Map) continue;
      final content = delta['content'];
      if (content is String && content.isNotEmpty) {
        text = (text ?? '') + content;
      }
      final audioDelta = delta['audio'];
      if (audioDelta is Map) {
        final data = audioDelta['data'];
        if (data is String && data.isNotEmpty) {
          audio = _decodeBase64(data);
        }
      } else if (audioDelta is String && audioDelta.isNotEmpty) {
        audio = _decodeBase64(audioDelta);
      }
    }
    if (text == null && audio == null) return null;
    return OpenRouterAudioDelta(text: text, audio: audio);
  }

  Uint8List _decodeBase64(String data) {
    try {
      return base64Decode(data);
    } on FormatException catch (error) {
      throw OpenRouterAudioException('invalid TTS audio base64: $error');
    }
  }
}

Map<String, Object?> _decodeJson(String body, String what) {
  late final Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException catch (error) {
    throw OpenRouterAudioException('$what response is not JSON: $error');
  }
  if (decoded is! Map<String, Object?>) {
    throw OpenRouterAudioException('$what response is not an object');
  }
  return decoded;
}
