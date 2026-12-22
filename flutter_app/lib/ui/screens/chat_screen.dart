// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:typed_data';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show FaProductPanelDock, imageRegistryConfig, imageSurfaceLines;
import 'package:url_launcher/url_launcher.dart' as url_launcher;

import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/dynamic_messages.dart';
import 'package:fa/apps/dynamic_messages_sheet.dart';
import 'package:fa/apps/dynamic_widget_tile.dart';
import 'package:fa/apps/dynamic_widget_graduation.dart';
import 'package:fa/apps/js_app_navigation.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/boot/host_connection_resolver.dart';
import 'package:fa/services/agent_network_transport.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/drive/drive_file_saver.dart';
import 'package:fa/services/codemie_sso_flow.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/dap_enrollment_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/image_preview_store.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/project_mount_flow.dart' show visibleFolderRoot;
import 'package:fa/services/provider_registry.dart';
import 'package:fa/services/speech_service.dart';
import 'package:fa/services/trajectory_settings_store.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/ui/screens/asr_settings_navigation.dart';
import 'package:fa/ui/screens/settings.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa/ui/apps/files_presentation_panel.dart';
import 'package:fa/ui/widgets/chat_composer.dart';
import 'package:fa/ui/widgets/fah_wallpaper.dart';
import 'package:fa/ui/widgets/image_drop_notice_chip.dart';
import 'package:fa/ui/widgets/media_player.dart';

// The screen itself lives in the fa_ui package; these symbols stay
// re-exported so existing imports of this path keep working.
export 'package:fa_ui/fa_ui.dart' show kWideLayoutBreakpoint;

/// Test seam for the UI interception without standing up a real hub.
@visibleForTesting
bool interceptDapEnrollmentSubmit(
  BuildContext context,
  String text, {
  required bool supported,
  required DapEnrollmentJoin join,
  DapEnrollmentStorageProbe? plaintextStorage,
}) {
  final enrollment = DapEnrollmentService(
    supported: supported,
    join: join,
    plaintextStorage: plaintextStorage,
  ).startPaste(text);
  if (enrollment == null) return false;
  unawaited(
    enrollment.result.then((result) {
      if (!context.mounted) return;
      final l10n = context.l10n;
      switch (result.status) {
        case DapEnrollmentStatus.joined:
          if (!result.plaintextStorage) {
            fa_ui.showFahSnack(
              context,
              l10n.dapEnrollmentJoined(result.channel),
            );
          } else {
            fa_ui.showFahSnack(
              context,
              l10n.dapEnrollmentJoinedPlaintext(result.channel),
              duration: const Duration(seconds: 8),
            );
          }
        case DapEnrollmentStatus.failed:
          fa_ui.showFahErrorSnack(
            context,
            l10n.dapEnrollmentFailed(result.channel),
          );
        case DapEnrollmentStatus.unsupported:
          fa_ui.showFahSnack(context, l10n.dapEnrollmentUnsupported);
      }
    }),
  );
  // fa_ui clears the composer and any smart-pasted attachment now, before
  // the join future completes. No message_sent analytics are emitted.
  return true;
}

/// A chat UI backed by [FlutterSessionManager], built on top of
/// `flutter_chat_ui`.
///
/// The implementation lives in the `fa_ui` package ([fa_ui.FaChatScreen]);
/// this adapter keeps the app's multi-session surface: it owns the
/// [FlutterSessionManager] subscription (session switch → the shared screen
/// gets the new active service; closing the last session clones a fresh
/// one), wires the fa-specific affordances (settings route, file browser,
/// JS-app launcher, the composer's picker/ASR fakes) and translates them
/// into the package's host hooks.
class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.manager,
    this.sessionTitle,
    this.uploadPicker,
    this.draftStore,
    this.registry,
    this.lastConnectionStore,
    this.asr,
    this.asrTranscriber,
    this.onOpenAsrSettings,
    this.audioControllerFactory,
    this.videoControllerFactory,
    this.onAppsToggle,
    this.projectIcon,
    this.projectIconColor,
    this.projectLabel,
    this.onProjectTap,
    this.modelChip,
    this.onModelChipTap,
    this.chipMenuLabel,
    this.inputHeader,
    this.voiceLive,
  });

  /// The multi-session manager owning the active [AgentService].
  final FlutterSessionManager manager;

  /// The selected session's display name in the centered header. Null keeps
  /// the application-title fallback for embedders without session metadata.
  final String? sessionTitle;

  /// The active session's widget.service. Convenience accessor so the rest of
  /// the screen does not need to know about the manager indirection.
  AgentService get service => manager.active!.service;

  /// The config used to clone a fresh session when the active one is closed
  /// and none remain. Falls back to the most recent session's config.
  AgentConfig get _configForNewSession {
    final config =
        manager.active?.service.configForClone ??
        manager.sessions.last.service.configForClone;
    if (config == null) {
      throw StateError('No session config available to clone from');
    }
    return config;
  }

  /// File chooser behind the attach sheet's "Attach file" entry.
  /// Defaults to the platform picker (`null` off the web → the entry is
  /// hidden); tests inject a fake.
  final UploadPicker? uploadPicker;

  /// Process-lifetime unsent drafts, keyed by [FlutterSessionManager.activeId].
  /// Null uses the shared store; tests may inject an isolated instance.
  final fa_ui.ChatComposerDraftStore? draftStore;

  /// The custom-provider registry shared with the settings dialog;
  /// `null` falls back to an in-memory one inside the form (tests).
  final ProviderRegistry? registry;

  /// The last-connection store handed to the settings dialog: its
  /// applies update it (see [LastConnectionStore]); `null` skips prefill and
  /// persistence (tests).
  final LastConnectionStore? lastConnectionStore;

  /// Microphone backend for the composer's voice-input button; `null` uses
  /// the platform service ([createAsrService]). Tests inject a fake.
  final AsrApi? asr;

  /// Transcriber for voice input; `null` derives one from the active
  /// session's provider config at stop time (an OpenAI-compatible
  /// endpoint). Tests inject a fake.
  final AsrTranscriber? asrTranscriber;

  /// Host navigation override for the missing-transcription dialog's
  /// Settings action. Null opens the existing Transcription media-slot
  /// editor (or Providers & Models when no media store is mounted).
  final Future<void> Function()? onOpenAsrSettings;

  /// Playback engine factory for inline audio players (sandbox-generated
  /// `speak`/`generate_music`/`.mp3…` media); null uses the real
  /// `audioplayers`-backed controller. Tests/goldens inject fakes.
  final SandboxAudioControllerFactory? audioControllerFactory;

  /// Playback engine factory for inline video players (`.mp4`/`.mov`/
  /// `.webm` sandbox media); null uses the real `video_player`-backed
  /// controller. Tests/goldens inject fakes.
  final SandboxVideoControllerFactory? videoControllerFactory;

  /// Invoked by the bar's Apps toggle (issue #224) right before popping:
  /// on the narrow full-chat route the tap must land on the apps grid, so
  /// the hosting sheet collapses itself underneath the popped route. The
  /// wide shell passes null (the button is narrow-only anyway).
  final VoidCallback? onAppsToggle;

  /// The adaptive header's project slot (issue #225): the hosting layout
  /// renders the project identity inline in the chat bar instead of a
  /// separate project row above the chat. Null renders no project slot.
  final IconData? projectIcon;

  /// The project icon color (indigo when the session has a folder).
  final Color? projectIconColor;

  /// The project identity label ("Personal" or the folder basename).
  final String? projectLabel;

  /// Invoked on the project pill's tap (the wide shell's session info).
  final VoidCallback? onProjectTap;

  /// The inline quick-model chip in the merged header (host-built).
  final Widget? modelChip;

  /// Invoked when the demoted model chip is picked from the header ⋮
  /// menu (issue #225 AC3 — model switching at narrow widths).
  final VoidCallback? onModelChipTap;

  /// The ⋮-menu row label for the demoted model chip (the model id).
  final String? chipMenuLabel;

  /// A host widget docked between the transcript and the composer input —
  /// the subagent switcher chips (subagent sessions owner pass). Null
  /// docks nothing.
  final Widget? inputHeader;

  /// Test/golden override for the live voice controller; null builds the
  /// real one over the active session and [asr].
  final VoiceLiveService? voiceLive;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  late final fa_ui.FaChatSpeech _chatSpeech;
  late VoiceLiveService _voiceLive;
  String? _voiceBoundSessionId;
  List<fa_ui.FaVoicePreset> _voicePresets = const [];
  String? _voicePresetsKey;
  String? _voicePresetsPendingKey;

  @override
  void initState() {
    super.initState();
    _voiceLive =
        widget.voiceLive ??
        VoiceLiveService(service: widget.service, asr: widget.asr);
    _voiceBoundSessionId = widget.manager.activeId;
    widget.manager.addListener(_onManagerChanged);
    widget.service.chatImageNotice.addListener(_onImageNoticeChanged);
    widget.service.mediaModelsStore?.addListener(_onMediaModelsChanged);
    _syncVoicePresets();
    _installAppLauncher();
    _installDynamicHosts();
    _installSpeech();
  }

  void _installSpeech() {
    _chatSpeech = ServiceChatSpeech(() => widget.manager.active?.service);
    fa_ui.FaChatHost.speech = _chatSpeech;
    fa_ui.FaChatHost.mediaDownloader = saveChatMediaFile;
  }

  void _uninstallSpeech() {
    if (identical(fa_ui.FaChatHost.mediaDownloader, saveChatMediaFile)) {
      fa_ui.FaChatHost.mediaDownloader = null;
    }
    if (identical(fa_ui.FaChatHost.speech, _chatSpeech)) {
      fa_ui.FaChatHost.speech = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final store = TrajectorySettingsScope.maybeOf(context);
    if (store != null) widget.service.attachTrajectorySettingsStore(store);
  }

  @override
  void dispose() {
    widget.manager.removeListener(_onManagerChanged);
    widget.service.chatImageNotice.removeListener(_onImageNoticeChanged);
    widget.service.mediaModelsStore?.removeListener(_onMediaModelsChanged);
    _uninstallAppLauncher();
    _uninstallDynamicHosts();
    _uninstallSpeech();
    if (widget.voiceLive == null) _voiceLive.dispose();
    super.dispose();
  }

  // The aggregated image-drop chip (issue #1889 R5): the latch updates
  // per meaningful change; the chip docks the latest notice until the
  // user dismisses it.
  void _onImageNoticeChanged() {
    if (mounted) setState(() {});
  }

  void _onMediaModelsChanged() {
    _syncVoicePresets();
    if (mounted) setState(() {});
  }

  /// Loads the global TTS slot's voice catalog for the per-session overlay
  /// controls (local presets synchronously; AIIN catalog asynchronously).
  void _syncVoicePresets() {
    final slot = widget.service.mediaModelsStore?.overrideFor(
      fa_ui.MediaSlot.audioTts,
    );
    if (slot == null || slot.useMainConnection || slot.unsupported) {
      _voicePresetsKey = null;
      _voicePresets = const [];
      return;
    }
    final baseUrl = slot.baseUrl.isEmpty
        ? widget.service.activeBaseUrl
        : slot.baseUrl;
    final key = '$baseUrl|${slot.modelId}';
    if (_voicePresetsKey == key) return;
    _voicePresetsKey = key;
    final local = fa_ui.faVoicePresetsFor(
      baseUrl: baseUrl,
      modelId: slot.modelId,
    );
    if (local.isNotEmpty) {
      _voicePresets = local;
      return;
    }
    _voicePresets = const [];
    if (!fa_ui.isAiinSpeechModelId(slot.modelId)) return;
    _voicePresetsPendingKey = key;
    unawaited(
      fa_ui
          .faFetchAiinVoicePresets(baseUrl: baseUrl, modelId: slot.modelId)
          .then((presets) {
            if (!mounted || _voicePresetsPendingKey != key) return;
            _voicePresetsPendingKey = null;
            setState(() => _voicePresets = presets);
          }),
    );
  }

  /// The docked image-drop chip for the CURRENT notice, or null.
  Widget? get _imageNoticeBanner {
    final notice = widget.service.chatImageNotice.value;
    if (notice == null) return null;
    return ImageDropNoticeChip(
      notice: notice,
      onTap: () => showImageDropPanel(
        context,
        lines: imageSurfaceLines(
          lastReport: widget.service.imageDropUx.lastReport,
          config: imageRegistryConfig,
          modelId: widget.service.modelId,
        ),
      ),
      onDismiss: () => widget.service.chatImageNotice.value = null,
    );
  }

  void _onManagerChanged() {
    final active = widget.manager.active;
    if (active == null) {
      // The active session was closed and none remain: create a fresh one so
      // the chat never points at a removed session.
      widget.manager.ensureActiveSession(
        config: widget._configForNewSession,
        serviceFactory: () async => widget.service.clone(),
      );
      return;
    }
    // Only a real session switch may tear down live voice. The manager also
    // notifies for lazy title/preview fills and listing refreshes during a
    // run — those arrive while the agent is answering and must not cancel
    // TTS or close the overlay.
    if (active.id == _voiceBoundSessionId) return;
    _voiceBoundSessionId = active.id;
    // Shell-owned controllers are per session: the shell keeps each
    // session's live voice running in the background and this screen is
    // replaced by the new active session's screen. Only the local fallback
    // (no shell controller injected) tears the old call down here.
    if (widget.voiceLive != null) return;
    // Session switch: stop a voice session bound to the old service and
    // rebuild the controller over the new active one.
    unawaited(_voiceLive.stop());
    _voiceLive.dispose();
    _voiceLive = VoiceLiveService(service: widget.service, asr: widget.asr);
    // Session switch: the rebuild below hands the shared screen the new
    // active service; it re-subscribes and re-syncs in place.
    _installAppLauncher();
    fa_ui.FaChatHost.speech ??= _chatSpeech;
    if (mounted) setState(() {});
  }

  /// The open_app tool's launcher lives on the active [AgentService] (its
  /// [AppLauncher] type is fa-specific, so the shared screen cannot install
  /// it). Setting a non-null launcher registers the tool.
  void _installAppLauncher() {
    widget.service.appLauncher = _launchApp;
  }

  void _uninstallAppLauncher() {
    final active = widget.manager.active;
    if (active != null && active.service.appLauncher == _launchApp) {
      active.service.appLauncher = null;
    }
  }

  /// The dynamic-message host hooks are package-level statics resolved at
  /// render time against [ChatScreen.service] — always the active
  /// session's service, so session switches need no re-install. (The
  /// inline widget tile itself is passed to [fa_ui.FaChatScreen] in
  /// [build] — per surface, not process-wide: issue #336.)
  void _installDynamicHosts() {
    // The ✦ affordance (issue #102) as an adaptive-header action
    // (issue #225): the host-styled button stays the inline bar widget,
    // and its label/handler feed the ⋮ menu when the action demotes on
    // tight widths.
    fa_ui.FaChatHost.dynamicMessagesButtonBuilder = (context, chatService) {
      if (widget.service.dynamicMessages.widgets.isEmpty) return null;
      final service = chatService as AgentService;
      return fa_ui.FaChatHeaderAction(
        widget: DynamicMessagesButton(
          service: service,
          onSaveAsApp: _graduateWidget,
        ),
        label: context.l10n.dynamicMessagesButtonTooltip,
        onPressed: () => unawaited(
          showDynamicMessagesSheet(
            context,
            service: service,
            onSaveAsApp: _graduateWidget,
          ),
        ),
      );
    };
    // The shell opts in only when Duo has running apps. The callback is read
    // at build time so minimizing/closing the last app updates the rail
    // without remounting the chat or leaving a stale global host action.
    fa_ui.FaChatHost.appsToggleButtonBuilder = (context, chatService) {
      final onPressed = widget.onAppsToggle;
      if (onPressed == null) return null;
      return fa_ui.FaChatHeaderAction(
        widget: IconButton(
          key: const ValueKey('chatQuickApps'),
          tooltip: context.l10n.appsQuickOpen,
          onPressed: onPressed,
          icon: const Icon(Icons.apps_outlined),
        ),
        label: context.l10n.appsQuickOpen,
        onPressed: onPressed,
      );
    };
  }

  void _uninstallDynamicHosts() {
    fa_ui.FaChatHost.dynamicMessagesButtonBuilder = null;
    fa_ui.FaChatHost.appsToggleButtonBuilder = null;
  }

  /// One-tap "save as app": the shared graduation (issue #457 AC3 —
  /// every construction path wires the same helper).
  Future<void> _graduateWidget(DynamicMessageDefinition definition) =>
      graduateDynamicWidget(context, widget.service, definition);

  /// Opens a JS app for the user (the agent's `open_app` tool): the same
  /// navigation the launcher's app tiles perform, pushed on this screen's
  /// Navigator — the visible transition is the confirmation affordance.
  /// A host-installed [fa_ui.FaChatHost.appLauncher] wins when set.
  ///
  /// Fire-and-forget: [pushJsApp] awaits the pushed route, which completes
  /// only when the user LEAVES the app — awaiting it here would block the
  /// agent's tool call (and its result to the model) until then.
  Future<void> _launchApp(JsAppInfo app, {FaProductPanelDock? dock}) async {
    if (!mounted) return;
    final launcher = fa_ui.FaChatHost.appLauncher;
    if (launcher != null) {
      launcher(context, app.id);
      return;
    }
    // gh-2620: the open_app `dock` arg — a panel-capable wide shell
    // docks the app beside the chat; anything else keeps the center push.
    if (dock != null) {
      final dockPresenter = jsAppDockPresenter;
      if (dockPresenter != null &&
          await dockPresenter(context: context, app: app, dock: dock)) {
        return;
      }
    }
    if (!mounted) return;
    unawaited(
      pushJsApp(
        context,
        manager: widget.manager,
        app: app,
        source: 'tool',
      ).catchError((Object e) {
        debugPrint('open_app navigation failed: $e');
      }),
    );
  }

  /// The live dynamic-message tile for this surface's transcript
  /// (issue #336): resolved per render against this screen's service.
  Widget? _buildDynamicTile(BuildContext context, fa_ui.FaChatMessage message) {
    return DynamicWidgetTile(
      service: widget.service.dynamicMessages,
      message: message,
      onSaveAsApp: _graduateWidget,
    );
  }

  /// The ✦ chip ephemeral open (issue #379): mirrors the tile menu's
  /// 'Open as app without saving'. Returning false — unknown or broken
  /// widget id — lets fa_ui fall back to scroll-to-widget.
  Future<bool> _openWidgetAsApp(fa_ui.FaChatMessage message) async {
    final id = message.data?.toString();
    final definition = id == null
        ? null
        : widget.service.dynamicMessages.byId(id);
    if (definition == null || !mounted) return false;
    await pushEphemeralDynamicApp(
      context,
      widget.service.dynamicMessages,
      definition,
    );
    return true;
  }

  /// UI-layer interception covers native AND relay-backed AgentServices:
  /// the credential-bearing paste never reaches any sendText override.
  /// The network probes stay lazy: the interceptor runs on EVERY send,
  /// and an AgentService whose agent network was never initialized
  /// (widget tests, minimal hosts) must not throw mid-`send` —
  /// `agentNetwork` is only touched once an enrollment paste is
  /// actually recognized (gh-1895 review / CI red on file_browser).
  bool _interceptDapSubmit(BuildContext context, String text) =>
      interceptDapEnrollmentSubmit(
        context,
        text,
        supported: agentNetworkSupported,
        join: (bundle) => widget.service.agentNetwork.joinEnrollment(bundle),
        plaintextStorage: () =>
            widget.service.agentNetwork.enrollmentUsesPlaintextStorage(),
      );

  Future<void> _openVoiceSlotSettings(String slot) async {
    await openMediaSlotSettings(
      context,
      service: widget.service,
      slot: slot,
      registry: widget.registry,
      lastConnectionStore: widget.lastConnectionStore,
    );
    if (!mounted) return;
    _syncVoicePresets();
    setState(() {});
    await _voiceLive.refreshModelSetup();
  }

  Future<void> _openVoiceModelsSettings() async {
    await fa_ui.pushFaPage<void>(
      context,
      SettingsScreen(
        service: widget.service,
        env: widget.service.env,
        registry: widget.registry,
        lastConnectionStore: widget.lastConnectionStore,
        categorized: true,
        category: SettingsCategory.providersModels,
      ),
      dialogMaxWidth: 840,
    );
    if (!mounted) return;
    _syncVoicePresets();
    setState(() {});
    await _voiceLive.refreshModelSetup();
  }

  /// The live overlay with THIS session's voice controls: the voice picker
  /// and speed slider write `VoiceSessionSettings` for the session directly
  /// (session overrides apply live; global TTS settings stay the defaults).
  Widget _buildVoiceLiveOverlay() {
    final service = widget.service;
    final store = service.mediaModelsStore;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListenableBuilder(
            listenable: store ?? _voiceLive,
            builder: (context, _) {
              final sessionId = service.sessionId;
              final ttsSlot = store?.overrideFor(fa_ui.MediaSlot.audioTts);
              final sessionSettings = store?.voiceSessionSettings(sessionId);
              final sessionVoice = sessionSettings?.voice;
              final effectiveVoice =
                  (sessionVoice != null && sessionVoice.isNotEmpty)
                  ? sessionVoice
                  : ttsSlot?.voice;
              final effectiveSpeed =
                  sessionSettings?.voiceSpeed ?? ttsSlot?.voiceSpeed ?? 1.0;
              final sessionLanguage = sessionSettings?.voiceLanguage;
              final globalLanguage = ttsSlot?.voiceLanguage;
              final effectiveLanguage =
                  (sessionLanguage != null && sessionLanguage.isNotEmpty)
                  ? sessionLanguage
                  : (globalLanguage != null && globalLanguage.isNotEmpty)
                  ? globalLanguage
                  : 'auto';
              final editable = store != null && sessionId != null;
              return fa_ui.FaVoiceLiveOverlay(
                state: _voiceLive.state,
                transcript: _voiceLive.transcript,
                assistantText: _voiceLive.assistantText,
                error: _voiceLive.error,
                muted: _voiceLive.muted,
                meterLevel: _voiceLive.meterLevel,
                wavePhase: _voiceLive.wavePhase,
                elapsed: _voiceLive.callElapsed,
                needsAsrModel: _voiceLive.needsAsrModel,
                needsTtsModel: _voiceLive.needsTtsModel,
                onClose: () => unawaited(_voiceLive.stop()),
                onMicTap: () => unawaited(_voiceLive.onMicTap()),
                onMute: _voiceLive.toggleMute,
                onChooseAsrModel: () => unawaited(
                  _openVoiceSlotSettings(fa_ui.MediaSlot.transcription),
                ),
                onChooseTtsModel: () =>
                    unawaited(_openVoiceSlotSettings(fa_ui.MediaSlot.audioTts)),
                onChooseModels: () => unawaited(_openVoiceModelsSettings()),
                voicePresets: _voicePresets,
                voice: effectiveVoice,
                voiceSpeed: effectiveSpeed,
                voiceLanguage: effectiveLanguage,
                onVoiceChanged: editable && _voicePresets.isNotEmpty
                    ? (voice) {
                        final current =
                            store.voiceSessionSettings(sessionId) ??
                            const fa_ui.VoiceSessionSettings();
                        unawaited(
                          store.setVoiceSessionSettings(
                            sessionId,
                            current.copyWith(voice: voice),
                          ),
                        );
                      }
                    : null,
                onVoiceSpeedChanged: editable
                    ? (speed) {
                        final current =
                            store.voiceSessionSettings(sessionId) ??
                            const fa_ui.VoiceSessionSettings();
                        unawaited(
                          store.setVoiceSessionSettings(
                            sessionId,
                            current.copyWith(voiceSpeed: speed),
                          ),
                        );
                      }
                    : null,
                onVoiceLanguageChanged: editable
                    ? (language) {
                        final current =
                            store.voiceSessionSettings(sessionId) ??
                            const fa_ui.VoiceSessionSettings();
                        unawaited(
                          store.setVoiceSessionSettings(
                            sessionId,
                            current.copyWith(voiceLanguage: language),
                          ),
                        );
                      }
                    : null,
                onResetVoiceSettings: editable && sessionSettings != null
                    ? () => unawaited(
                        store.setVoiceSessionSettings(sessionId, null),
                      )
                    : null,
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final service = widget.service;
    final trajectoryEnabled =
        TrajectorySettingsScope.maybeOf(context)?.enabled ??
        service.trajectoryEnabled;
    return ListenableBuilder(
      listenable: _voiceLive,
      builder: (context, _) => Stack(
        children: [
          fa_ui.FaChatScreen(
            service: service,
            features: fa_ui.FaChatFeatures(trajectory: trajectoryEnabled),
            title: widget.sessionTitle ?? context.l10n.appTitle,
            noticeBanner: _imageNoticeBanner,
            dynamicWidgetTileBuilder: _buildDynamicTile,
            onOpenWidgetAsApp: _openWidgetAsApp,
            // Issue #207: "High-quality image previews" — the scope notifies on
            // toggle, so the open transcript re-decodes live. Null = full
            // resolution; the default keeps the downscaled 600px previews.
            imagePreviewCacheWidth:
                ImagePreviewScope.maybeOf(context)?.highQuality ?? false
                ? null
                : fa_ui.kDefaultImagePreviewCacheWidth,
            projectIcon: widget.projectIcon,
            projectIconColor: widget.projectIconColor,
            projectLabel: widget.projectLabel,
            onProjectTap: widget.onProjectTap,
            modelChip: widget.modelChip,
            onModelChipTap: widget.onModelChipTap,
            chipMenuLabel: widget.chipMenuLabel,
            inputHeader: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.inputHeader != null) widget.inputHeader!,
                if (_voiceLive.isActive) _buildVoiceLiveOverlay(),
              ],
            ),
            settingsBuilder: (_) => SettingsScreen(
              service: service,
              env: service.env,
              registry: widget.registry,
              lastConnectionStore: widget.lastConnectionStore,
            ),
            fileBrowserBuilder: (context) => FilesAppPanel(
              presentation: FilesAppPresentation(
                env: service.env,
                // gh-2631 R1/R3: the Files = Drive controller (null = stock Fa)
                // drives the sync band, per-file badges and conflict/quota UI.
                driveSyncController: DriveSyncScope.maybeOf(
                  context,
                )?.controller,
                drivePathMapper: (envPath) =>
                    DriveSyncScope.drivePathOf(context, envPath),
                // The listing opens in the SESSION's folder — but only when the
                // env can actually open it ([visibleFolderRoot]): a host path
                // outside the sandbox/mount roots would list as "could not open
                // folder". Null keeps the env cwd, which for a mounted session
                // already is the session's folder.
                initialPath: visibleFolderRoot(
                  service.env,
                  service.currentSessionCwd,
                ),
                // The session's own folder rides along: when it is NOT the
                // visible root the browser shows the access gate (allow-access
                // flow switches the mount) instead of silently listing the
                // active mount — a session in folder X must never pose as a
                // listing of folder Y.
                sessionFolder: service.currentSessionCwd,
                fsRevision: service.fsRevision,
                onProjectMountChanged: service.refreshProjectMountPrompt,
                speak: fileSpeechFor(service),
              ),
              // The wide docked panel previews inline; the narrow end drawer
              // pushes the preview route.
              // The docked pane sits beside the chat header: its band X rides
              // the header's shared action centerline (the collapse toggle).
              topCenterline:
                  MediaQuery.sizeOf(context).width >=
                  fa_ui.kWideLayoutBreakpoint,
            ),
            composerBuilder: (context, chatService, drop) => ChatComposer(
              service: chatService as AgentService,
              draftKey: widget.manager.activeId,
              draftStore: widget.draftStore,
              uploadPicker: widget.uploadPicker,
              asr: widget.asr,
              asrTranscriber: widget.asrTranscriber,
              onOpenAsrSettings:
                  widget.onOpenAsrSettings ??
                  () => openAsrTranscriptionSettings(
                    context,
                    service: service,
                    registry: widget.registry,
                    lastConnectionStore: widget.lastConnectionStore,
                  ),
              dropBridge: drop,
              onSubmit: _interceptDapSubmit,
              onVoiceChat: () => unawaited(_voiceLive.toggle()),
              voiceChatActive: _voiceLive.isActive,
            ),
            onPermissionAction: (permission, action) {
              if (action == 'openSettings') {
                _openSystemSettings(permission);
              } else if (action == 'tryAgain') {
                unawaited(
                  service.sendText(
                    'Please try again — I just granted access.',
                  ), // l10n:ignore — agent-facing text
                );
              }
            },
            onAuthRecovery: (providerId) async {
              // The host session (gh-2391) owns its own recovery path — kept
              // out of this build method (the CRAP ratchet: build is at the
              // ratchet's edge; the branch-heavy recovery lives in
              // [_handleHostAuthRecovery]).
              if (providerId == 'host') {
                unawaited(_handleHostAuthRecovery(context));
                return;
              }
              if (providerId != 'codemie') return;
              final ok = await runCodemieSsoFlow(
                context: context,
                registry: widget.registry ?? ProviderRegistry.inMemory(),
                service: service,
                lastConnectionStore:
                    widget.lastConnectionStore ??
                    LastConnectionStore.inMemory(),
              );
              if (!context.mounted) return;
              ok
                  ? fa_ui.showFahSnack(
                      context,
                      'Authorization successful — try sending your message again.',
                    )
                  : fa_ui.showFahErrorSnack(
                      context,
                      'Authorization cancelled.',
                    );
            },
            audioControllerFactory: widget.audioControllerFactory,
            wallpaperBuilder: (_) => const FahWallpaper(),
            videoControllerFactory: widget.videoControllerFactory,
          ),
        ],
      ),
    );
  }

  /// The host session's auth-expired recovery (gh-2391): one silent
  /// bridge re-read first — the host page may have re-published a fresh
  /// scoped key since the failure. Restored → invite a retry; still gone →
  /// the providers screen (the host entry reads "not configured" there;
  /// the stock connect flows remain reachable). Local session data is
  /// never touched, and never a manual key dialog.
  Future<void> _handleHostAuthRecovery(BuildContext context) async {
    final service = widget.service;
    final restored = HostSessionHandle.instance.reResolveKey();
    if (!context.mounted) return;
    if (restored) {
      fa_ui.showFahSnack(context, context.l10n.hostSessionRestored);
    } else {
      unawaited(
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => SettingsScreen(
              service: service,
              env: service.env,
              registry: widget.registry,
              lastConnectionStore: widget.lastConnectionStore,
            ),
          ),
        ),
      );
    }
  }
}

/// Maps a [permission] name to the macOS Privacy & Security pane anchor.
///
/// `null` means the permission lives in the dedicated Notifications pane
/// (no `com.apple.preference.security?` anchor exists for it). Unknown
/// names fall back to the Calendars pane — any Privacy pane lands the
/// user one click from the right toggle.
@visibleForTesting
String? macOsPrivacyPaneForPermission(String permission) {
  return switch (permission.toLowerCase()) {
    'notification' || 'notifications' => null,
    'contacts' => 'Privacy_Contacts',
    'home' || 'homekit' => 'Privacy_HomeKit',
    'microphone' => 'Privacy_Microphone',
    _ => 'Privacy_Calendars', // 'calendar' + fallback
  };
}

/// Resolves the system-settings deep link for [permission].
///
/// macOS uses `x-apple.systempreferences:` deep links to the specific
/// Privacy & Security pane (or the dedicated Notifications pane when
/// [macOsPrivacyPaneForPermission] returns null); every other platform
/// (iOS) opens the app's own settings page — the user navigates to the
/// permission from there.
@visibleForTesting
String systemSettingsUrlForPermission(
  String permission, {
  required bool isMacOS,
}) {
  if (!isMacOS) return 'app-settings:';
  final pane = macOsPrivacyPaneForPermission(permission);
  return pane != null
      ? 'x-apple.systempreferences:com.apple.preference.security?$pane'
      : 'x-apple.systempreferences:com.apple.preference.notifications';
}

/// Opens the system settings page for the given [permission] (calendar,
/// contacts, home, health, microphone, notifications).
void _openSystemSettings(String permission) {
  // No system privacy panes exist on the web (and dart:io Platform throws
  // there) — nothing to open.
  if (kIsWeb) return;
  final url = systemSettingsUrlForPermission(
    permission,
    isMacOS: Platform.isMacOS,
  );
  unawaited(
    url_launcher.launchUrl(
      Uri.parse(url),
      mode: url_launcher.LaunchMode.externalApplication,
    ),
  );
}

/// Saves a chat media asset through the browser/app save flow.
Future<bool> saveChatMediaFile(String name, Uint8List bytes) =>
    saveDriveFile(name, bytes);
