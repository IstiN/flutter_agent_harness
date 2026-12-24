// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/widgets.dart';

import 'fa_chat_service.dart';
import 'fa_chat_transcript_synchronizer.dart';
import 'speech_playback.dart';

/// A file picked by the host for attachment (already read into memory).
typedef FaChatUploadFile = ({String name, Uint8List bytes, String mimeType});

/// Picks files to attach (host's file/image picker). Returns an empty list
/// when the user cancels.
typedef FaChatUploadPicker = Future<List<FaChatUploadFile>> Function();

/// Reads storable files off the system clipboard for smart paste (host
/// capability — fa backs it with super_clipboard). Type-aware per issue
/// #1979: copied file references (Finder/Explorer/Files) first, then
/// audio/video/pdf flavors, then images — the composer stages whatever
/// comes back as `uploads/` chips and still pastes text alongside.
/// Returns an empty list when the clipboard holds no storable file (paste
/// falls back to text); throws [FaClipboardUnsupportedException] when the
/// clipboard holds rich flavors the platform cannot stage. Null hook =
/// paste falls back to text.
typedef FaClipboardReader = Future<List<FaChatUploadFile>> Function();

/// The clipboard holds flavors a [FaClipboardReader] recognized but could
/// not stage (e.g. bare HTML, or an image flavor that failed to extract).
/// The composer surfaces it as a hint toast — never silence (AC3) — and
/// still applies the text-paste rules.
class FaClipboardUnsupportedException implements Exception {
  const FaClipboardUnsupportedException();

  @override
  String toString() => 'FaClipboardUnsupportedException';
}

/// Analytics sink for chat events (`message_sent`, `approval_mode_changed`,
/// `voice_input_used`, ...). Optional; events are dropped when unset.
typedef FaChatAnalytics =
    void Function(String event, [Map<String, Object> params]);

/// Voice input surface for the composer mic button. Implemented by the host
/// (fa wraps its AsrApi + Whisper transcriber); when null, the mic button
/// is hidden regardless of [FaChatFeatures.voiceInput].
abstract interface class FaChatVoiceInput {
  /// Whether this platform exposes a usable microphone backend.
  ///
  /// Endpoint configuration is checked separately through
  /// [FaChatVoiceInputConfiguration], immediately before recording starts.
  bool get isAvailable;

  /// A human-readable reason voice is unavailable (shown as a snackbar);
  /// null when [isAvailable] is true.
  String? get unavailableReason;

  /// Starts recording; false when mic permission is denied.
  Future<bool> start();

  /// Stops recording and returns the transcribed text (null when the
  /// recording was empty or transcription failed). Implementations may
  /// throw — the composer surfaces the error as a snackbar.
  Future<String?> stopAndTranscribe();

  /// Aborts an in-flight recording without transcribing (the composer was
  /// disposed mid-take). Best effort: never leaves the native recorder
  /// running.
  Future<void> cancel();
}

/// Optional voice-input preflight for hosts whose transcription endpoint can
/// be absent or change while settings are edited.
///
/// The composer awaits [isConfigured] before calling
/// [FaChatVoiceInput.start], so an unconfigured backend never triggers the
/// microphone permission prompt or captures audio. Implementations that do
/// not support this optional interface retain the legacy behavior and are
/// assumed to be configured.
abstract interface class FaChatVoiceInputConfiguration {
  /// Whether a transcription model/endpoint is currently configured.
  Future<bool> get isConfigured;
}

/// Text-to-speech backend behind the message «speak» action. Implementations
/// synthesize from the connected TTS media slot and return the audio bytes;
/// the UI plays them through [FaSpeechPlayer] (or the default player).
abstract interface class FaChatSpeech {
  /// Synthesizes [text] and returns the audio bytes. Implementations should
  /// cache by content so repeating the same utterance reuses the stored file.
  Future<Uint8List> synthesize(String text);
}

/// Optional streaming extension of [FaChatSpeech]: yields audio chunks in
/// playback order so the first one can start before the whole utterance is
/// synthesized (the pipeline pulls the next chunk while the current plays).
abstract interface class FaChatStreamingSpeech implements FaChatSpeech {
  /// Synthesizes [text] as a sequence of playable audio chunks.
  Stream<Uint8List> synthesizeChunks(String text);
}

/// Plays synthesized speech bytes. Null uses [FaSpeechPlayback.playBytes].
typedef FaSpeechPlayer =
    Future<void> Function(Uint8List bytes, {Object? owner});

/// Plays a stream of synthesized speech chunks. Null uses
/// [FaSpeechPlayback.playStream].
typedef FaSpeechStreamPlayer =
    Future<void> Function(Stream<Uint8List> chunks, {Object? owner});

/// Stops the currently playing speech (tests inject a no-plugin stub).
typedef FaSpeechStopper = Future<void> Function();

/// Playback override that waits for speech completion (voice2voice/tests).
typedef FaChatSpeechPlayer =
    Future<void> Function(Uint8List bytes, {Object? owner});

/// Launches a js mini-app referenced by a tool result (fa-only feature).
typedef FaChatAppLauncher = void Function(BuildContext context, String appId);

/// Opens a subagent's chat by its id/display name (the picker's row flow).
/// Null hides the "open subagent" chips on task tool tiles.
typedef FaChatSubagentOpener =
    Future<void> Function(BuildContext context, String subagentId);

/// One OS drop delivered to the chat surface (issue #465). [files] are
/// filesystem paths or in-memory items to stage as attachments; [rawText]
/// carries the drag's text payload when the platform exposes one (Linux
/// URI lists — text drops arrive with an empty [files]).
typedef FaChatDropHandler =
    Future<void> Function(List<XFile> files, String? rawText);

/// Bridges OS drag-and-drop from the host surface to the composer. The
/// chat screen owns the [DropTarget] over the transcript + composer area
/// and forwards drops through the bridge; the composer state registers its
/// handler on mount (it is the only owner of the staged chips). Hosts
/// building a custom composer thread the same bridge through
/// [FaChatComposerBuilder]; a bridge with no handler swallows drops.
class FaChatDropBridge {
  /// The mounted composer's drop consumer; null when no composer (or no
  /// interested custom composer) is mounted.
  FaChatDropHandler? handler;
}

/// Renders a live dynamic-message widget for a `widget`-role chat message
/// (the host owns the JS engine); a null return renders the stock system
/// tile instead. Owned per surface, not process-wide: every transcript
/// host wires its own (issue #336 — the launcher sheet/overlay never
/// mounted a [ChatScreen] to install a global builder).
typedef FaDynamicWidgetTileBuilder =
    Widget? Function(BuildContext context, FaChatMessage message);

/// A host-contributed adaptive-header action (issues #224/#225): the
/// host-styled [widget] is the inline bar button, while [label] and
/// [onPressed] feed the header's overflow (⋮) menu when the action demotes
/// on tight widths. [key] lands on the bar widget for tests.
class FaChatHeaderAction {
  const FaChatHeaderAction({
    this.key,
    required this.widget,
    required this.label,
    required this.onPressed,
  });

  /// The key for the inline bar widget (lookup in widget tests).
  final Key? key;

  /// The inline bar button, styled by the host (rendered as-is).
  final Widget widget;

  /// The overflow-menu label (and accessible description of the action).
  final String label;

  /// Invoked when the action is triggered from the overflow menu (the
  /// inline [widget] keeps its own handler).
  final VoidCallback onPressed;
}

/// Process-wide host hooks for the chat widgets, mirroring [FaUiHost]:
/// set once at startup, everything optional with documented fallbacks.
abstract final class FaChatHost {
  /// Analytics sink; events are dropped when unset.
  static FaChatAnalytics? analytics;

  /// Incremental-transcript diagnostics (gh-2668 AC1/AC9): content-free
  /// [FaChatDeltaDiagnostic] events (operation type, revision, row id,
  /// row counts, timing) emitted by the [FaChatTranscriptSynchronizer] on
  /// the delta path. Null = no instrumentation. The events never carry
  /// message text, attachment bytes, tool arguments/results, or provider
  /// responses — a diagnostic scan must be safe to log.
  static void Function(FaChatDeltaDiagnostic event)? onDeltaDiagnostic;

  /// Reports [event] to the [analytics] sink when one is installed.
  static void track(String event, [Map<String, Object> params = const {}]) {
    analytics?.call(event, params);
  }

  /// File picker for the composer attachment button. When null, the
  /// attachment row is hidden regardless of [FaChatFeatures.attachments].
  static FaChatUploadPicker? uploadPicker;

  /// Gallery-image picker for the composer attach sheet; null hides the
  /// "Gallery" entry.
  static FaChatUploadPicker? galleryPicker;

  /// Camera picker for the composer attach sheet; null hides the "Camera"
  /// entry.
  static FaChatUploadPicker? cameraPicker;

  /// Clipboard file reader for the composer's smart paste (Cmd/Ctrl+V);
  /// type-aware (files / audio / video / images). Null skips the probe and
  /// pastes text only.
  static FaClipboardReader? clipboardReader;

  /// Voice input for the composer mic button; null hides the mic.
  static FaChatVoiceInput? voiceInput;

  /// Text-to-speech backend for the message «speak» action; null hides the
  /// speaker button next to Copy.
  static FaChatSpeech? speech;

  /// Opens a persisted chat session by id through the host's normal
  /// session-open path (used by voice-call history cards to open their
  /// child session like any subagent session). Null keeps the in-card
  /// fallback detail page.
  static Future<void> Function(String sessionId)? openSession;

  /// Saves a chat media asset (image/video) bytes under [name]; null hides
  /// the download icon in the message action row.
  static Future<bool> Function(String name, Uint8List bytes)? mediaDownloader;

  /// Playback override for synthesized speech bytes (tests/goldens); null
  /// uses the built-in audioplayers-backed [FaSpeechPlayback.playBytes].
  static FaSpeechPlayer? speechPlayer;

  /// Playback override for streaming speech chunks (tests/goldens); null
  /// uses the built-in audioplayers-backed [FaSpeechPlayback.playStream].
  static FaSpeechStreamPlayer? speechStreamPlayer;

  /// Stop override for tests/goldens; null uses [FaSpeechPlayback.stop].
  static FaSpeechStopper? speechStopper;

  /// Playing-and-waiting override for voice2voice/tests; null uses
  /// [FaSpeechPlayback.playBytesAndWait].
  static FaChatSpeechPlayer? speechPlayerAndWait;

  /// Plays [bytes] through the installed speech player (or the default),
  /// publishing [owner] as the speaking action for the pause/stop icon.
  static Future<void> playSpeech(Uint8List bytes, {Object? owner}) async {
    final player = speechPlayer;
    if (player != null) {
      FaSpeechPlayback.activeOwner.value = owner;
      await player(bytes, owner: owner);
      return;
    }
    await FaSpeechPlayback.playBytes(bytes, owner: owner);
  }

  /// Plays a stream of speech chunks through the installed stream player
  /// (or the default), publishing [owner] as the speaking action.
  static Future<void> playSpeechStream(
    Stream<Uint8List> chunks, {
    Object? owner,
  }) async {
    final player = speechStreamPlayer;
    if (player != null) {
      FaSpeechPlayback.activeOwner.value = owner;
      await player(chunks, owner: owner);
      return;
    }
    await FaSpeechPlayback.playStream(chunks, owner: owner);
  }

  /// Stops the current speech playback and resets the speaking icon.
  /// Plays [bytes] and waits for completion (voice2voice sentence queue).
  static Future<void> playSpeechAndWait(
    Uint8List bytes, {
    Object? owner,
    double speed = 1.0,
  }) async {
    final player = speechPlayerAndWait;
    if (player != null) {
      FaSpeechPlayback.activeOwner.value = owner;
      await player(bytes, owner: owner);
      return;
    }
    await FaSpeechPlayback.playBytesAndWait(bytes, owner: owner, speed: speed);
  }

  static Future<void> stopSpeech() async {
    final stopper = speechStopper;
    if (stopper != null) {
      await stopper();
    } else {
      await FaSpeechPlayback.stop();
    }
    FaSpeechPlayback.activeOwner.value = null;
  }

  /// Mini-app launcher for js-app tool results; null hides the affordance.
  static FaChatAppLauncher? appLauncher;

  /// Subagent chat opener for `task*` tool results: the tile renders one
  /// jump chip per subagent id it finds (`agent://<id>`, `id: <id>`, the
  /// batch headings, `child "<id>"`); null hides the chips.
  static FaChatSubagentOpener? subagentOpener;

  /// The Navigator key of the Apps section on wide screens. Set by the
  /// host's wide layout shell and cleared on dispose. `pushJsApp` reveals
  /// that section and then uses this key so agent-launched apps stay inside
  /// the shell instead of pushing a full-screen route over it.
  static GlobalKey<NavigatorState>? jsAppNavigatorKey;

  /// The chat's docked files panel toggled on a wide surface (true when it
  /// opened, false when it closed or the screen went away with it open).
  /// The wide shell gives the panel the same presentation run as presented
  /// apps — collapse the chats list for the run, restore on close. Null on
  /// hosts without shell chrome.
  static ValueChanged<bool>? onFilesPanelChanged;

  /// Reveals the wide shell's Apps section before [jsAppNavigatorKey] is
  /// used. Null on surfaces without an embedded Apps section.
  static Future<void> Function()? revealJsApps;

  /// Leaves an embedded app and reveals its active/app-bound full chat.
  /// The host owns section and route changes; null keeps the local pop fallback.
  static Future<void> Function()? revealActiveChat;

  /// Builder of the files side panel shown by the toolbar's files button;
  /// null hides the button regardless of [FaChatFeatures.fileBrowser].
  static WidgetBuilder? fileBrowserBuilder;

  /// Builds the top-bar affordance for the session's dynamic messages (the
  /// ✦ button opening the host's list sheet); null/unset or a null return
  /// hides the button. Consulted when the app bar builds, so the host
  /// widget decides its own visibility (e.g. hidden while the session has
  /// no dynamic messages). The returned action's [FaChatHeaderAction.widget]
  /// is the inline bar button; its label/handler feed the adaptive overflow
  /// menu when the action demotes on tight widths (issue #225).
  static FaChatHeaderAction? Function(
    BuildContext context,
    FaChatService service,
  )?
  dynamicMessagesButtonBuilder;

  /// Builds the apps-collapse toggle for the top bar (issue #224: the Apps
  /// icon that fully expands/collapses the apps surface). Same contract as
  /// [dynamicMessagesButtonBuilder]: null/unset or a null return hides the
  /// button, and the host widget decides its own visibility — hosts that
  /// don't wire the slot render the bar exactly as before.
  static FaChatHeaderAction? Function(
    BuildContext context,
    FaChatService service,
  )?
  appsToggleButtonBuilder;
}
