// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/video_tool.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_service.dart';
import 'agent_service_connection_guard.dart';

/// Media surface of [AgentService]: the gateway/video-reader accessors
/// behind the `jsr.fa.media.*` bridges, the ASR transcriber
/// resolution, and the plain-image send path. The [FaChatService]
/// attachment overrides and the private gateway fields stay on the
/// class; notifications route through `notify()` (`notifyListeners`
/// is @protected, callable only inside the class).
extension AgentServiceMedia on AgentService {
  /// Whether the active provider accepts inline image content: hosted
  /// providers do; the on-device text-only backends (WebLLM,
  /// transformers.js) get file paths only, never [ImageContent].
  bool get inlinesImageAttachments =>
      !AgentService.isOnDeviceKind(providerKind);

  /// Media generation gateway shared by the `generate_image` / `speak` /
  /// `generate_music` / `generate_video` tools and exposed for the
  /// `jsr.fa.media.*` bridge.
  /// `null` for services constructed around a pre-constructed [Agent]
  /// (tests).
  MediaGateway? get mediaGateway => mediaGatewayValue;

  /// Video reader behind the `read_video` tool, exposed for the
  /// `jsr.fa.media.readVideo` bridge. `null` for services constructed
  /// around a pre-constructed [Agent] (tests).
  VideoReader? get videoReader => videoReaderValue;

  /// Derives the ASR transcriber for jsr bridges (the media_models.json
  /// `transcription` slot, falling back to the active provider); null when
  /// no ASR-capable (OpenAI-compatible) endpoint is configured — the bridge
  /// then answers with an actionable error. Shared by the app view and the
  /// dynamic-message widgets (issue #102 AC6).
  Future<AsrTranscriber?> resolveAsrTranscriber() async {
    final gateway = mediaGatewayValue;
    if (gateway != null) return whisperTranscriberForGateway(gateway);
    final config = this.config;
    return whisperTranscriberFor(
      providerKind: providerKindValue,
      baseUrl: config?.baseUrl ?? '',
      apiKey: config?.apiKey ?? '',
    );
  }

  /// Sends a user message with an attached image.
  Future<void> sendImage({
    required Uint8List bytes,
    required String mimeType,
    String text = '',
  }) async {
    clearError();
    final rowProblem = liveConnectionRowProblem();
    if (rowProblem != null) {
      error = rowProblem;
      notify();
      return;
    }
    final message = UserMessage(
      content: _imageMessageContent(text, bytes, mimeType),
      timestamp: DateTime.now(),
    );
    if (agent.state.isStreaming) {
      _steerImageMessage(message, text);
      return;
    }
    runWithTimeout(() => agent.promptMessage(message));
  }

  /// The message blocks: the optional caption then the image.
  List<ContentBlock> _imageMessageContent(
    String text,
    Uint8List bytes,
    String mimeType,
  ) => [
    if (text.isNotEmpty) TextContent(text: text),
    ImageContent(data: base64Encode(bytes), mimeType: mimeType),
  ];

  /// The streaming-time path: steer the running prompt with the image
  /// message and record a placeholder steering label.
  void _steerImageMessage(UserMessage message, String text) {
    agent.steer(message);
    pendingSteerTexts.add(text.isEmpty ? '[image]' : text);
    notify();
  }
}
