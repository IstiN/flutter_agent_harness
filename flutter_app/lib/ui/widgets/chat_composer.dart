// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/clipboard_uploads.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/web_camera_capture.dart';
import 'package:fa/services/upload_picker_stub.dart'
    if (dart.library.io) 'package:fa/services/upload_picker_io.dart'
    if (dart.library.html) 'package:fa/services/upload_picker_web.dart';
import 'package:fa/ui/screens/asr_settings_navigation.dart';

/// The chat composer: attachment chips + staging into the sandbox `uploads/`
/// folder, the streaming/queued-steer indicators, the text field, the
/// voice-input mic button, and the gradient send/stop button.
///
/// The implementation lives in the `fa_ui` package; this adapter keeps the
/// app's original constructor surface (AgentService + the injectable
/// picker/ASR fakes the tests use) and bridges them to the shared widget's
/// host hooks.
class ChatComposer extends StatelessWidget {
  const ChatComposer({
    super.key,
    required this.service,
    this.draftKey,
    this.draftStore,
    this.uploadPicker,
    this.imagePickerFactory,
    this.webCameraSessionFactory,
    this.asr,
    this.asrTranscriber,
    this.clipboardReader = readClipboardUploads,
    this.dropBridge,
    this.leadingBuilder,
    this.hideMicWhenNotEmpty = false,
    this.onSent,
    this.onSubmit,
    this.onOpenAsrSettings,
    this.onFocusChanged,
    this.onVoiceChat,
    this.voiceChatActive = false,
    this.autofocus = true,
  });

  /// The session this composer sends to.
  final AgentService service;

  /// Stable conversation id owning the unsent draft; null uses [service].
  final Object? draftKey;

  /// Optional isolated draft store; null uses the process-lifetime default.
  final fa_ui.ChatComposerDraftStore? draftStore;

  /// File chooser behind the attach sheet's "Attach file" entry.
  /// Defaults to the platform picker (`null` off the web → the entry is
  /// hidden); tests inject a fake.
  final UploadPicker? uploadPicker;

  /// ImagePicker constructor for Gallery and native Camera. Web Camera never
  /// calls this factory; tests inject a throwing fake to prove that boundary.
  final ImagePicker Function()? imagePickerFactory;

  /// Opens the package:web camera session. Null uses getUserMedia; tests
  /// inject a fake stream/session with observable track cleanup.
  final FaWebCameraSessionFactory? webCameraSessionFactory;

  /// Microphone backend for the voice-input button; `null` uses the
  /// platform service ([createAsrService]). Tests inject a fake.
  final AsrApi? asr;

  /// Transcriber for voice input; `null` derives one from the session's
  /// provider config at stop time (an OpenAI-compatible endpoint). Tests
  /// inject a fake.
  final AsrTranscriber? asrTranscriber;

  /// Clipboard file reader for smart paste (files / audio / video /
  /// images — issue #1979). Defaults to the native-readers-backed
  /// [readClipboardUploads]; tests inject a fake or null.
  final fa_ui.FaClipboardReader? clipboardReader;

  /// OS drag-and-drop over the chat surface (issue #465): the screen's
  /// [fa_ui.FaChatDropBridge] lands here so dropped files stage as the
  /// same chips. Tests pass null (the default surface wires its own).
  final fa_ui.FaChatDropBridge? dropBridge;

  /// Replaces the built-in attach button in the leading slot (the session
  /// chat bar's sessions-drawer toggle). Null keeps the attach button.
  final Widget Function(BuildContext context)? leadingBuilder;

  /// iMessage-style trailing slot: exactly one action (mic / stop / send),
  /// swapped with a scale+fade as the field content changes.
  final bool hideMicWhenNotEmpty;

  /// Fired after a message was sent successfully.
  final VoidCallback? onSent;

  /// Host-owned submit interception (DAP enrollment in the full chat).
  final fa_ui.FaChatSubmitInterceptor? onSubmit;

  /// Opens transcription settings after the missing-endpoint dialog. Null
  /// uses the shared [openAsrTranscriptionSettings] navigation helper.
  final Future<void> Function()? onOpenAsrSettings;

  /// Fired when the input field's focus changes (the session chat sheet
  /// opens its panel on focus).
  final ValueChanged<bool>? onFocusChanged;

  /// Starts/stops the live voice chat from the composer's waveform button.
  final VoidCallback? onVoiceChat;

  /// Whether the live voice chat is currently active.
  final bool voiceChatActive;

  /// Whether the field grabs focus on mount/session switch. The always-
  /// visible launcher bar passes false so the keyboard stays down until
  /// the user actually taps the field.
  final bool autofocus;

  @override
  Widget build(BuildContext context) {
    final picker = uploadPicker ?? createUploadPicker();
    return fa_ui.ChatComposer(
      service: service,
      draftKey: draftKey,
      draftStore: draftStore,
      uploadPicker: picker == null
          ? null
          : () async => [
              for (final file in await picker.pick())
                (
                  name: file.name,
                  bytes: file.bytes,
                  mimeType: mimeTypeForUploadName(file.name),
                ),
            ],
      galleryPicker: () => _pickImage(ImageSource.gallery),
      // Web Camera is a real getUserMedia preview/capture flow. Gallery and
      // File keep their existing pickers; native Camera keeps ImagePicker.
      // macOS has no ImagePicker camera delegate, so its entry stays hidden.
      cameraPicker: kIsWeb
          ? () => showWebCameraCapture(
              context,
              sessionFactory: webCameraSessionFactory,
            )
          : defaultTargetPlatform == TargetPlatform.macOS
          ? null
          : () => _pickImage(ImageSource.camera),
      voiceInput: _AsrVoiceInput(
        service: service,
        asr: asr,
        transcriber: asrTranscriber,
      ),
      clipboardReader: clipboardReader,
      dropBridge: dropBridge,
      leadingBuilder: leadingBuilder,
      hideMicWhenNotEmpty: hideMicWhenNotEmpty,
      onSent: onSent,
      onSubmit: onSubmit,
      onVoiceInputSettings: () {
        final openSettings = onOpenAsrSettings;
        if (openSettings != null) return openSettings();
        return openAsrTranscriptionSettings(context, service: service);
      },
      onFocusChanged: onFocusChanged,
      onVoiceChat: onVoiceChat,
      voiceChatActive: voiceChatActive,
      autofocus: autofocus,
    );
  }

  /// The picker for gallery/camera images stays [ImagePicker] (existing
  /// REG surface — issue #1979 AC6); arbitrary files ride the native
  /// [UploadPicker] above.
  Future<List<fa_ui.FaChatUploadFile>> _pickImage(ImageSource source) async {
    final picker = imagePickerFactory ?? ImagePicker.new;
    final picked = await picker().pickImage(source: source);
    if (picked == null) return const [];
    final bytes = await picked.readAsBytes();
    return [
      (
        name: picked.name,
        bytes: bytes,
        mimeType: mimeTypeForUploadName(picked.name),
      ),
    ];
  }
}

/// [fa_ui.FaChatVoiceInput] over the app's [AsrApi] + [AsrTranscriber]
/// stack: the mic capture is platform code, the transcriber is resolved
/// lazily per take through the session's media gateway (the
/// media_models.json `transcription` slot, falling back to the active
/// provider) so slot edits and provider switches are picked up.
final class _AsrVoiceInput
    implements fa_ui.FaChatVoiceInput, fa_ui.FaChatVoiceInputConfiguration {
  _AsrVoiceInput({required this.service, AsrApi? asr, this.transcriber})
    : _asr = asr ?? createAsrService(),
      _injectedAsr = asr != null;

  final AgentService service;
  final AsrApi _asr;
  final AsrTranscriber? transcriber;

  /// Whether the host passed its own [AsrApi] (tests, embedders). An
  /// injected backend IS the availability statement — gating it on
  /// [asrPlatformSupported] would hide the mic on hosts where the injected
  /// backend works (and made widget tests with a fake [AsrApi] fail
  /// everywhere but macOS/iOS — issue #184).
  final bool _injectedAsr;

  @override
  bool get isAvailable => _injectedAsr || asrPlatformSupported;

  @override
  String? get unavailableReason => kIsWeb
      ? 'Microphone access is unavailable. Use HTTPS and allow microphone '
            'access for this site in the browser, then try again.'
      : null;

  @override
  Future<bool> get isConfigured async =>
      transcriber != null || await _resolveTranscriber() != null;

  @override
  Future<bool> start() async {
    if (!await _asr.requestAccess()) return false;
    await _asr.startRecording();
    return true;
  }

  @override
  Future<String?> stopAndTranscribe() async {
    final recording = await _asr.stopRecording();
    final transcriber = this.transcriber ?? await _resolveTranscriber();
    if (transcriber == null) throw StateError(asrNoEndpointMessage);
    final bytes = await _asr.readRecording(recording.path);
    final filename = recording.path.split(RegExp(r'[/\\]')).last;
    final transcript = await transcriber.transcribe(
      bytes: bytes,
      filename: filename,
    );
    return transcript.isEmpty ? null : transcript;
  }

  @override
  Future<void> cancel() async {
    try {
      await _asr.stopRecording();
    } on Object {
      // Best effort: a recording nobody reads is harmless.
    }
  }

  /// The transcriber for a finished take: the injected one, or one resolved
  /// through the session's media gateway, falling back to the active
  /// provider's endpoint directly (services built around a pre-constructed
  /// agent — tests — have no gateway). Null means no ASR-capable endpoint
  /// is configured.
  Future<AsrTranscriber?> _resolveTranscriber() async {
    final gateway = service.mediaGateway;
    if (gateway != null) return whisperTranscriberForGateway(gateway);
    final config = service.configForClone;
    return whisperTranscriberFor(
      providerKind: service.providerKind,
      baseUrl: config?.baseUrl ?? '',
      apiKey: config?.apiKey ?? '',
    );
  }
}
