// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/media_models_store.dart';
import 'package:fa/services/media_tools.dart';
import 'package:fa/services/video_tool.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_service.dart';
import 'agent_service_connection_guard.dart';
import 'package:fa/analytics/product_analytics_bridge.dart';

import 'app_log.dart';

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

  /// Resolves the CURRENT vision slot into the harness's vision config.
  /// `MediaModelsStore` already rejects unusable credentials and unsupported
  /// providers; the explicit OpenAI-compatible check also excludes media-
  /// only kinds (for example MiniMax) that have no inspect_image adapter.
  /// The returned config is short-lived: the live tool calls this again for
  /// every execution, so a rotated host-session key is never frozen.
  Future<InspectImageConfig?> resolveInspectImageConfig() async {
    final gateway = mediaGatewayValue;
    if (gateway == null || AgentService.isOnDeviceKind(providerKindValue)) {
      return null;
    }
    final endpoint = await gateway.endpointFor(MediaSlot.vision);
    if (endpoint == null || endpoint.providerKind != 'openai-completions') {
      return null;
    }
    return InspectImageConfig(
      modelId: endpoint.modelId,
      apiKey: endpoint.apiKey,
      baseUrl: endpoint.baseUrl,
      providerKind: endpoint.providerKind,
      httpClient: gateway.httpClient,
    );
  }

  /// Aligns inspect_image's late registration with the live vision slot.
  /// The availability gate owns user toggles/deferred loading; this method
  /// only changes the capability floor. A generation guard prevents a slow
  /// stale slot read from resurrecting a tool after a newer removal.
  Future<void> syncInspectImageTool() async {
    final generation = ++inspectImageToolGeneration;
    InspectImageConfig? config;
    try {
      config = await resolveInspectImageConfig();
    } on Object {
      // A broken slot read is not a usable capability. The next store/key/
      // provider notification retries; direct read auto-inspection keeps its
      // own existing degradation behavior.
      config = null;
    }
    if (disposed || generation != inspectImageToolGeneration) return;
    final present = toolsAvailability.hasLateFamily('inspect_image');
    if (config == null) {
      if (toolsAvailability.unregisterLateTool('inspect_image')) notify();
      return;
    }
    if (present) return;
    final tool = inspectImageToolValue ??= inspectImageToolWithResolver(
      coreToolEnvValue ?? env,
      resolveInspectImageConfig,
    );
    toolsAvailability.registerLateTools([tool]);
    notify();
  }

  /// Video reader behind the `read_video` tool, exposed for the
  /// `jsr.fa.media.readVideo` bridge. `null` for services constructed
  /// around a pre-constructed [Agent] (tests).
  VideoReader? get videoReader => videoReaderValue;

  /// Derives the ASR transcriber for jsr bridges (the media_models.json
  /// `transcription` slot, falling back to the active provider); null when
  /// no ASR-capable (OpenAI-compatible) endpoint is configured — the bridge
  /// then answers with an actionable error. Shared by the app view and the
  /// dynamic-message widgets (issue #102 AC6).
  /// Whether the `transcription` media slot is explicitly opted into the
  /// main connection ("Same as main connection" in settings). In that mode
  /// voice input bypasses local STT and sends the recorded audio directly
  /// to the main audio-capable chat model.
  bool get transcriptionUsesMainConnection =>
      mediaModelsStore
          ?.overrideFor(MediaSlot.transcription)
          ?.useMainConnection ==
      true;

  /// Sends a recorded voice turn as an audio message to the active chat
  /// session (no separate transcription call). The audio block rides the
  /// OpenAI-compatible `input_audio` wire (OpenRouter/AIIN Gemini route) and
  /// is ignored defensively by providers without audio input.
  Future<void> sendVoiceAudio({
    required Uint8List bytes,
    required String filename,
    String text = '',
  }) async {
    if (bytes.isEmpty) return;
    clearError();
    final rowProblem = liveConnectionRowProblem();
    if (rowProblem != null) {
      error = rowProblem;
      notify();
      return;
    }
    final caption = text.trim().isEmpty ? '[voice message]' : text.trim();
    final message = UserMessage(
      content: [
        TextContent(text: '$caption\n$voiceLiveControlInstruction'),
        AudioContent(
          data: base64Encode(bytes),
          mimeType: _audioMimeTypeForFilename(filename),
        ),
      ],
      timestamp: DateTime.now(),
    );
    if (agent.state.isStreaming) {
      agent.steer(message);
      pendingSteerTexts.add(caption);
      notify();
      return;
    }
    runWithTimeout(() => agent.promptMessage(message));
  }

  static String _audioMimeTypeForFilename(String filename) {
    final lower = filename.toLowerCase();
    if (lower.endsWith('.wav')) return 'audio/wav';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.webm')) return 'audio/webm';
    if (lower.endsWith('.ogg')) return 'audio/ogg';
    if (lower.endsWith('.aac')) return 'audio/aac';
    if (lower.endsWith('.flac')) return 'audio/flac';
    return 'audio/mp4';
  }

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
}

extension AgentServiceMediaOps on AgentService {
  /// F4 + issue #1889: cap drops are never silent — the app's debug log
  /// (logs/app.log) keeps every per-image drop event of every request,
  /// while the CHAT surface gets one latched, aggregated notice per
  /// meaningful drop-situation change ([chatImageNotice]; the chip + the
  /// details panel render it). Armed from every constructor (public,
  /// `withEnv`, relay base delegates here).
  void wireImageDropNotice() {
    // The global seam is process-wide; the closure self-identifies so
    // dispose can disarm it ONLY when it is still ours — a later
    // service's arming never gets clobbered by an earlier dispose, and
    // a disposed service never keeps reporting into a dead notifier
    // (review round 1, PR #1891).
    armedImageDropReporter = (report) {
      for (final drop in report.drops) {
        AppLog.i(
          'images',
          'dropping [Image ${drop.index}] (${drop.keyPreview}…) '
              '${drop.fromCurrentMessage ? '(current message) ' : ''}'
              '— per-request cap reached',
        );
      }
      final view = imageDropUx.observe(report);
      // Silence (same situation) keeps the previous notice displayed;
      // null never clears the chip — only the user's dismiss does.
      if (view != null) chatImageNotice.value = view;
    };
    imageDropReportNotice = armedImageDropReporter;
  }

  /// Fires the product analytics bridge's first-turn event once (gh-2391
  /// addendum): the model id only — no text, no PII. No-op when the host
  /// hook is absent (stock, VM).
  void trackProductFirstTurn() {
    if (productFirstTurnTracked) return;
    productFirstTurnTracked = true;
    ProductAnalyticsBridge.instance.track('agent_chat_message_sent', {
      'model': agent.state.model.id,
    });
  }

  FutureOr<bool> confirmWriterForSend() {
    final ensure = ensureWriteOwnership;
    if (ensure == null) {
      debugPrint('[fah][send] no ownership hook wired — local writer');
      return true;
    }
    final result = ensure();
    if (result is bool) {
      _recordOwnershipResult(result);
      return result;
    }
    return result.then((ok) {
      _recordOwnershipResult(ok);
      return ok;
    });
  }

  void _recordOwnershipResult(bool ok) {
    debugPrint(
      '[fah][send] ensure ownership -> writer=$ok '
      'runningAgentInput=${runningAgentInput != null} '
      'session=$currentSessionId',
    );
    if (!ok && runningAgentInput == null) {
      error = 'Could not take ownership of this session — try again.';
      notifyListeners();
    }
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
    if (ensureWriteOwnership != null) {
      final ownership = confirmWriterForSend();
      if (ownership is bool ? !ownership : !await ownership) {
        final forward = runningAgentInput;
        if (forward != null) {
          try {
            await forward.send(
              currentSessionId!,
              text.isEmpty ? '[image]' : '<image attached> $text',
            );
          } on Object catch (sendError) {
            error = 'Could not send to the running agent: $sendError';
            notify();
          }
        }
        return;
      }
    }
    final content = <ContentBlock>[
      if (text.isNotEmpty) TextContent(text: text),
      ImageContent(data: base64Encode(bytes), mimeType: mimeType),
    ];
    final message = UserMessage(content: content, timestamp: DateTime.now());
    if (agent.state.isStreaming) {
      agent.steer(message);
      pendingSteerTexts.add(text.isEmpty ? '[image]' : text);
      notify();
      return;
    }
    trackProductFirstTurn();
    runWithTimeout(() => agent.promptMessage(message));
  }
}
