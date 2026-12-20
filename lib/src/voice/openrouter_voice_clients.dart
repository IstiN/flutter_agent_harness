/// Adapters from the `fa_llm` OpenRouter audio wire to the `fa_voice`
/// session contracts.
library;

// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:typed_data';

import 'package:fa_llm/fa_llm.dart';
import 'package:fa_voice/fa_voice.dart';
import 'package:http/http.dart' as http;

/// STT adapter: `fa_voice.VoiceSttClient` → `fa_llm.OpenRouterSttClient`.
final class OpenRouterVoiceSttAdapter implements VoiceSttClient {
  /// Creates an adapter over [config], optionally injecting an HTTP [client].
  OpenRouterVoiceSttAdapter(
    OpenRouterAudioConfig config, {
    http.Client? client,
    String? model,
    String? prompt,
  }) : _client = OpenRouterSttClient(config, client: client),
       _model = model,
       _prompt = prompt;

  final OpenRouterSttClient _client;
  final String? _model;
  final String? _prompt;

  @override
  Future<String> transcribe(
    Uint8List wav, {
    String? language,
    String? filename,
  }) => _client.transcribe(
    wav,
    model: _model,
    prompt: _prompt,
    language: language,
  );
}

/// TTS adapter: `fa_voice.VoiceTtsClient` → `fa_llm.OpenRouterTtsClient`.
final class OpenRouterVoiceTtsAdapter implements VoiceTtsClient {
  /// Creates an adapter over [config], optionally injecting an HTTP [client].
  OpenRouterVoiceTtsAdapter(
    OpenRouterAudioConfig config, {
    http.Client? client,
    String? model,
    String? format,
  }) : _client = OpenRouterTtsClient(config, client: client),
       _model = model,
       _format = format;

  final OpenRouterTtsClient _client;
  final String? _model;
  final String? _format;

  @override
  Stream<Uint8List> synthesize(String text, {String? voice}) => _client
      .synthesize(text, model: _model, voice: voice, format: _format)
      .where((delta) => delta.audio != null)
      .map((delta) => delta.audio!);
}
