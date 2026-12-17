// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa_ui/fa_ui.dart' show FaChatHost, FaChatSpeech;

/// Synthesizes [text] through the configured TTS slot and plays it through
/// the shared speech player. The file is cached under `generated/tts/`.
Future<void> speakWithGateway(MediaGateway gateway, String text) async {
  final file = await gateway.speakCached(text: text);
  await FaChatHost.playSpeech(file.bytes);
}

/// [FaChatSpeech] bound to the active chat service's [MediaGateway].
final class ServiceChatSpeech implements FaChatSpeech {
  ServiceChatSpeech(this._serviceOf);

  final AgentService? Function() _serviceOf;

  @override
  Future<Uint8List> synthesize(String text) async {
    final gateway = _serviceOf()?.mediaGateway;
    if (gateway == null) {
      throw StateError('No TTS model is configured for this chat.');
    }
    final file = await gateway.speakCached(text: text);
    return file.bytes;
  }
}

/// A file-preview «speak» callback bound to [service]'s TTS slot; null when
/// the service has no media gateway (tests / on-device backends).
Future<void> Function(String text)? fileSpeechFor(AgentService? service) {
  final gateway = service?.mediaGateway;
  if (gateway == null) return null;
  return (text) => speakWithGateway(gateway, text);
}
