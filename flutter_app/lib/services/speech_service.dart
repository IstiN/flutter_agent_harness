// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/speech_chunks.dart';
import 'package:fa_ui/fa_ui.dart'
    show FaChatHost, FaChatSpeech, FaChatStreamingSpeech;

/// Synthesizes [text] through the configured TTS slot and plays it through
/// the shared speech player. Long texts are split into sentences and played
/// as a pipeline: the first sentence starts as soon as it is synthesized
/// while the rest are synthesized behind it. Every chunk is cached under
/// `generated/tts/`.
Future<void> speakWithGateway(
  MediaGateway gateway,
  String text, {
  Object? owner,
}) async {
  final chunks = splitSpeechChunks(text);
  if (chunks.length <= 1) {
    final file = await gateway.speakCached(text: text);
    await FaChatHost.playSpeech(file.bytes, owner: owner);
    return;
  }
  await FaChatHost.playSpeechStream(
    _chunkStream(gateway, chunks),
    owner: owner,
  );
}

/// Lazily synthesizes [chunks] one at a time: the player pulls the next
/// chunk only after the previous one finished playing, so synthesis runs
/// while the current audio plays.
Stream<Uint8List> _chunkStream(
  MediaGateway gateway,
  List<String> chunks,
) async* {
  for (final chunk in chunks) {
    final file = await gateway.speakCached(text: chunk);
    yield file.bytes;
  }
}

/// File-preview speak callback: synthesize + play [text], tagging the
/// calling action with [owner] so it can flip to a stop icon.
typedef FileSpeechAction = Future<void> Function(String text, {Object? owner});

/// [FaChatSpeech] bound to the active chat service's [MediaGateway].
final class ServiceChatSpeech implements FaChatStreamingSpeech {
  ServiceChatSpeech(this._serviceOf);

  final AgentService? Function() _serviceOf;

  MediaGateway _gateway() {
    final gateway = _serviceOf()?.mediaGateway;
    if (gateway == null) {
      throw StateError('No TTS model is configured for this chat.');
    }
    return gateway;
  }

  @override
  Future<Uint8List> synthesize(String text) async {
    final file = await _gateway().speakCached(text: text);
    return file.bytes;
  }

  @override
  Stream<Uint8List> synthesizeChunks(String text) async* {
    final gateway = _gateway();
    yield* _chunkStream(gateway, splitSpeechChunks(text));
  }
}

/// A file-preview «speak» callback bound to [service]'s TTS slot; null when
/// the service has no media gateway (tests / on-device backends).
FileSpeechAction? fileSpeechFor(AgentService? service) {
  final gateway = service?.mediaGateway;
  if (gateway == null) return null;
  return (text, {Object? owner}) =>
      speakWithGateway(gateway, text, owner: owner);
}
