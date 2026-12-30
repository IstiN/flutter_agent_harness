// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cross_file/cross_file.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/app_theme.dart';
import '../theme/fa2_tokens.dart';
import '../widgets/fa2_controls.dart';
import 'chat_strings.dart';
import 'fa_chat_features.dart';
import 'fa_chat_host.dart';
import 'fa_chat_service.dart';
import 'fa_duo_control_rail.dart';
import 'fa_duo_layout.dart';
import 'system_notice_tile.dart';
import 'fa_glyphs.dart';
import 'upload_utils.dart';
import '../widgets/snackbars.dart';
import 'asr_transcript.dart';
import 'chat_composer_draft.dart';

/// The chat composer: attachment chips + staging into the sandbox `uploads/`
/// folder, the queued-steer chips, the text field, the voice-input mic
/// button, and the gradient send/stop button. The streaming indicator is
/// NOT here — it is the single transient status row ([FaRunStatusRow],
/// issues #459, #1042), mounted by hosts as the transcript's last entry.
///
/// Synchronous submit interception for host-owned commands/enrollments.
/// Return true to consume the draft without calling [FaChatService.sendText]
/// or analytics. The composer clears the consumed text and attachments.
typedef FaChatSubmitInterceptor =
    bool Function(BuildContext context, String text);

/// One roster/contact suggestion for the shared composer's `@` completion.
final class FaChatMentionOption {
  const FaChatMentionOption({
    required this.id,
    required this.label,
    this.icon = Icons.person_outline,
    this.online = false,
  });

  final String id;
  final String label;
  final IconData icon;
  final bool online;
}

/// Builds suggestions for the unfinished `@prefix` at the collapsed caret.
typedef FaChatMentionOptionsBuilder =
    List<FaChatMentionOption> Function(String query);

/// The pill-shaped multiline input decoration shared by every chat
/// composer (the channel composer included): 16×8 inner air, borderless
/// 24-radius capsule, filled.
InputDecoration faComposerFieldDecoration(String hintText) {
  return InputDecoration(
    hintText: hintText,
    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    border: const OutlineInputBorder(
      borderRadius: BorderRadius.all(Radius.circular(24)),
      borderSide: BorderSide.none,
    ),
    enabledBorder: const OutlineInputBorder(
      borderRadius: BorderRadius.all(Radius.circular(24)),
      borderSide: BorderSide.none,
    ),
    focusedBorder: const OutlineInputBorder(
      borderRadius: BorderRadius.all(Radius.circular(24)),
      borderSide: BorderSide.none,
    ),
    filled: true,
  );
}

/// The circular send/stop shell: light theme a solid indigo circle, dark
/// theme the brand gradient. [child] is the button itself.
Widget faSendBubbleShell(
  BuildContext context,
  FahColors palette,
  Widget child,
) {
  return Container(
    decoration: BoxDecoration(
      color: Theme.of(context).brightness == Brightness.light
          ? palette.indigo
          : null,
      gradient: Theme.of(context).brightness == Brightness.dark
          ? palette.brandGradient
          : null,
      shape: BoxShape.circle,
    ),
    child: child,
  );
}

/// Backend-agnostic: sends through [FaChatService], picks files/images
/// through [FaChatHost] hooks (or the constructor overrides, which tests
/// inject), and reports analytics through [FaChatHost.track]. All strings
/// come from [FaChatStrings], all colors from the ambient theme.
class ChatComposer extends StatefulWidget {
  const ChatComposer({
    super.key,
    required this.service,
    this.draftKey,
    this.draftStore,
    this.features = const FaChatFeatures(),
    this.uploadPicker,
    this.galleryPicker,
    this.cameraPicker,
    this.voiceInput,
    this.clipboardReader,
    this.dropBridge,
    this.leadingBuilder,
    this.hideMicWhenNotEmpty = false,
    this.onVoiceChat,
    this.voiceChatActive = false,
    this.onSent,
    this.onSubmit,
    this.onVoiceInputSettings,
    this.mentionOptionsBuilder,
    this.onFocusChanged,
    this.autofocus = true,
  });

  /// The session this composer sends to.
  final FaChatService service;

  /// Stable identity of the conversation owning this composer's draft.
  ///
  /// Hosts should pass a session/conversation id. Null falls back to the
  /// [service] object, preserving the existing constructor contract while
  /// still isolating drafts between service instances.
  final Object? draftKey;

  /// Draft storage override for embedding and isolated tests. Null uses the
  /// process-lifetime [ChatComposerDraftStore.shared] store.
  final ChatComposerDraftStore? draftStore;

  /// Capability flags; the defaults turn everything on and let the host
  /// hooks decide what is actually reachable.
  final FaChatFeatures features;

  /// Arbitrary-file picker behind the attach sheet's "Attach file" entry;
  /// overrides [FaChatHost.uploadPicker]. Null (with no host hook) hides
  /// the entry.
  final FaChatUploadPicker? uploadPicker;

  /// Gallery picker behind the attach sheet's "Gallery" entry; overrides
  /// [FaChatHost.galleryPicker]. Null (with no host hook) hides the entry.
  final FaChatUploadPicker? galleryPicker;

  /// Camera picker behind the attach sheet's "Camera" entry; overrides
  /// [FaChatHost.cameraPicker]. Null (with no host hook) hides the entry.
  final FaChatUploadPicker? cameraPicker;

  /// Voice-input backend for the mic button; overrides
  /// [FaChatHost.voiceInput]. Null (with no host hook) hides the mic.
  final FaChatVoiceInput? voiceInput;

  /// Clipboard file reader for smart paste (files / audio / video /
  /// images); overrides [FaChatHost.clipboardReader]. Null (with no host
  /// hook) pastes text only.
  final FaClipboardReader? clipboardReader;

  /// OS drag-and-drop consumer (issue #465): the chat surface owns the
  /// [DropTarget] over the transcript + composer and forwards drops here;
  /// the composer state registers its handler so dropped files stage as
  /// the same pending chips the pickers produce. Null ignores drops.
  final FaChatDropBridge? dropBridge;

  /// Replaces the built-in attach button in the leading slot (e.g. the
  /// launcher's sessions-drawer toggle). Null keeps the default attach
  /// button (shown when a picker is wired).
  final Widget Function(BuildContext context)? leadingBuilder;

  /// iMessage-style trailing slot with exactly ONE action: the mic while
  /// the field is empty and idle, stop while streaming with an empty field,
  /// send as soon as the field has text (the swap runs through an
  /// [AnimatedSwitcher] — a quick scale+fade). Default false keeps the mic
  /// and the send/stop button both always visible (full chat screen
  /// behavior).
  final bool hideMicWhenNotEmpty;

  /// Starts/stops the live voice chat from the composer's circular waveform
  /// button. Null (default) hides the button (hosts without live voice).
  final VoidCallback? onVoiceChat;

  /// Whether the live voice chat is currently active (accent button state).
  final bool voiceChatActive;

  /// Fired after a message was sent successfully (the launcher's bar uses
  /// it to open the session panel).
  final VoidCallback? onSent;

  /// Host-owned submit path (for example a credential-bearing enrollment
  /// block). Runs before clearing/analytics/sendText; true consumes it.
  final FaChatSubmitInterceptor? onSubmit;

  /// Opens the host's transcription/media-model settings when voice input
  /// has no configured endpoint. The shared composer has no navigation
  /// policy; hosts must supply this to show the dialog's Settings action.
  final Future<void> Function()? onVoiceInputSettings;

  /// Optional roster/contact completion inside the SAME composer chrome.
  /// Selection inserts the literal `@label`; the service remains responsible
  /// for resolving that label to a provider-specific mention id on send.
  final FaChatMentionOptionsBuilder? mentionOptionsBuilder;

  /// Fired when the input field's focus changes (the launcher's bar opens
  /// the session panel the moment the user starts typing).
  final ValueChanged<bool>? onFocusChanged;

  /// Whether the field grabs focus on mount and on session switch (the
  /// full chat screen wants that; the launcher's always-visible bar must
  /// NOT pop the keyboard at app start). Default true.
  final bool autofocus;

  @override
  ChatComposerState createState() => ChatComposerState();
}

/// Type-aware chip icon for non-raster attachments (issue #1979 AC8):
/// audio and video get their own marks; everything else stays the generic
/// file icon (raster images render thumbnails instead).
IconData chipIconForMimeType(String mimeType) {
  if (mimeType.startsWith('audio/')) return Icons.audiotrack;
  if (mimeType.startsWith('video/')) return Icons.movie_outlined;
  return Icons.insert_drive_file_outlined;
}

/// Public so the chat surface can hand OS drops to a default composer
/// through a [GlobalKey] and tests can stage files directly.
class ChatComposerState extends State<ChatComposer>
    with SingleTickerProviderStateMixin {
  final _textController = TextEditingController();
  final _focusNode = FocusNode();
  late ChatComposerDraftStore _draftStore;
  late Object _draftKey;
  var _restoringDraft = false;
  var _mentionHighlight = 0;
  var _mentionMenuDismissed = false;

  /// Files attached in the composer but not sent yet. They are staged into
  /// the sandbox `uploads/` folder at PICK time (see
  /// [FaChatService.stageAttachment]) — attaching never sends anything by
  /// itself; on send the message references the staged [path]s plus the
  /// typed text.
  final List<ChatComposerDraftAttachment> _pendingAttachments = [];

  bool _isStreaming = false;

  /// Pickers resolved once (constructor override, else the host hook), in
  /// the order the attach sheet lists them.
  late final FaChatUploadPicker? _galleryPicker =
      widget.galleryPicker ?? FaChatHost.galleryPicker;
  late final FaChatUploadPicker? _cameraPicker =
      widget.cameraPicker ?? FaChatHost.cameraPicker;
  late final FaChatUploadPicker? _uploadPicker =
      widget.uploadPicker ?? FaChatHost.uploadPicker;

  /// Voice-input backend for the composer's mic button.
  late final FaChatVoiceInput? _voiceInput =
      widget.voiceInput ?? FaChatHost.voiceInput;

  /// Clipboard file reader for smart paste (Cmd/Ctrl+V).
  late final FaClipboardReader? _clipboardReader =
      widget.clipboardReader ?? FaChatHost.clipboardReader;

  /// Voice-input state: idle → recording → transcribing → idle. Starting is
  /// tracked separately while the asynchronous endpoint preflight runs.
  bool _micStarting = false;
  bool _micRecording = false;
  bool _micTranscribing = false;

  /// Drives the red pulse of the recording-state mic button; runs only
  /// while recording (a repeating animation would keep `pumpAndSettle`
  /// from ever settling if left running). Created in [initState] — a
  /// `late` field touched first in [dispose] would create a ticker while
  /// the element is deactivating.
  late final AnimationController _micPulse;

  @override
  void initState() {
    super.initState();
    _micPulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _isStreaming = widget.service.isStreaming;
    _draftStore = widget.draftStore ?? ChatComposerDraftStore.shared;
    _draftKey = widget.draftKey ?? widget.service;
    _restoreDraft();
    widget.service.addListener(_onServiceChanged);
    // The send/stop button's look depends on the field being non-empty.
    _textController.addListener(_onTextChanged);
    _focusNode.addListener(_onFocusChange);
    // OS drops over the chat surface land here (issue #465).
    widget.dropBridge?.handler = _handleSurfaceDrop;
    // Auto-focus the input when a session opens (first mount or switch).
    if (widget.autofocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusNode.requestFocus();
      });
    }
  }

  @override
  void didUpdateWidget(covariant ChatComposer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dropBridge != widget.dropBridge) {
      oldWidget.dropBridge?.handler = null;
      widget.dropBridge?.handler = _handleSurfaceDrop;
    }
    final newDraftStore = widget.draftStore ?? ChatComposerDraftStore.shared;
    final newDraftKey = widget.draftKey ?? widget.service;
    if (!identical(_draftStore, newDraftStore) || _draftKey != newDraftKey) {
      _draftStore = newDraftStore;
      _draftKey = newDraftKey;
      _restoreDraft();
    }
    if (oldWidget.service != widget.service) {
      oldWidget.service.removeListener(_onServiceChanged);
      _isStreaming = widget.service.isStreaming;
      widget.service.addListener(_onServiceChanged);
      // Session switched — focus the input so the user can type immediately.
      if (widget.autofocus) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusNode.requestFocus();
        });
      }
    }
  }

  @override
  void dispose() {
    widget.dropBridge?.handler = null;
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    widget.service.removeListener(_onServiceChanged);
    _textController.removeListener(_onTextChanged);
    _micPulse.dispose();
    if (_micRecording) {
      // Best effort: never leave the native recorder running.
      _voiceInput?.cancel().ignore();
    }
    _textController.dispose();
    super.dispose();
  }

  /// Streaming flag + queued-steer rows live on the service; rebuild on any
  /// change (the composer subtree is small).
  void _onServiceChanged() {
    if (!mounted) return;
    setState(() => _isStreaming = widget.service.isStreaming);
  }

  void _onTextChanged() {
    if (_restoringDraft) return;
    _mentionHighlight = 0;
    _mentionMenuDismissed = false;
    _persistDraft();
    if (mounted) setState(() {});
  }

  void _restoreDraft() {
    final draft = _draftStore.draftFor(_draftKey);
    _restoringDraft = true;
    _textController.value = TextEditingValue(
      text: draft.text,
      selection: TextSelection.collapsed(offset: draft.text.length),
    );
    _pendingAttachments
      ..clear()
      ..addAll(draft.attachments);
    _restoringDraft = false;
  }

  void _persistDraft() {
    _draftStore.save(
      _draftKey,
      ChatComposerDraft(
        text: _textController.text,
        attachments: _pendingAttachments,
      ),
    );
  }

  void _onFocusChange() {
    _mentionHighlight = 0;
    _mentionMenuDismissed = false;
    widget.onFocusChanged?.call(_focusNode.hasFocus);
    if (mounted) setState(() {});
  }

  /// Mic button tap: idle verifies the transcription endpoint, then starts
  /// a recording after the OS permission prompt. Recording stops and
  /// transcribes the take into the input field on the second tap.
  Future<void> _toggleMic() async {
    final voiceInput = _voiceInput;
    if (voiceInput == null || _micStarting || _micTranscribing) return;
    if (_micRecording) {
      await _stopMic(voiceInput);
      return;
    }
    final strings = FaChatStrings.of(context);
    _micStarting = true;
    try {
      final FaChatVoiceInputConfiguration? configuration =
          voiceInput is FaChatVoiceInputConfiguration
          ? voiceInput as FaChatVoiceInputConfiguration
          : null;
      if (configuration != null && !await configuration.isConfigured) {
        if (mounted) await _showVoiceInputConfigurationDialog();
        return;
      }
      if (!mounted) return;
      final started = await voiceInput.start();
      if (!started) {
        if (mounted) {
          _showSnack(voiceInput.unavailableReason ?? strings.chatMicDenied);
        }
        return;
      }
      if (!mounted) return;
      setState(() => _micRecording = true);
      _micPulse.repeat(reverse: true);
    } on Object catch (e) {
      if (mounted) _showSnack(strings.chatMicError(e.toString()));
    } finally {
      _micStarting = false;
    }
  }

  Future<void> _showVoiceInputConfigurationDialog() async {
    final strings = FaChatStrings.of(context);
    final openSettings = widget.onVoiceInputSettings;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final tokens = FaDesignTokens.of(dialogContext);
        return AlertDialog(
          key: const ValueKey('faChatAsrConfigurationDialog'),
          backgroundColor: tokens.surface1,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(tokens.radiusLg),
            side: BorderSide(color: tokens.hairline),
          ),
          title: Text(
            strings.chatMicNotConfiguredTitle,
            style: TextStyle(color: tokens.ink1),
          ),
          content: Text(
            strings.chatMicNotConfiguredBody,
            style: TextStyle(color: tokens.ink2, height: 1.4),
          ),
          actions: [
            FaButton(
              key: const ValueKey('faChatAsrCancelAction'),
              label: MaterialLocalizations.of(dialogContext).cancelButtonLabel,
              variant: FaButtonVariant.ghost,
              onPressed: () => Navigator.of(dialogContext).pop(),
            ),
            if (openSettings != null)
              FaButton(
                key: const ValueKey('faChatAsrSettingsAction'),
                label: strings.chatMicSettingsAction,
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  unawaited(openSettings());
                },
              ),
          ],
        );
      },
    );
  }

  Future<void> _stopMic(FaChatVoiceInput voiceInput) async {
    _micPulse.stop();
    if (!mounted) return;
    setState(() {
      _micRecording = false;
      _micTranscribing = true;
    });
    try {
      final rawTranscript = await voiceInput.stopAndTranscribe();
      if (!mounted || rawTranscript == null || rawTranscript.isEmpty) return;
      final transcript = formatAsrTranscript(
        rawTranscript,
        speakerLabel: FaChatStrings.of(context).chatAsrSpeaker,
      );
      if (transcript.isEmpty) return;
      final current = _textController.text;
      final spacer = current.isNotEmpty && !current.endsWith(' ') ? ' ' : '';
      _textController.text = '$current$spacer$transcript';
      _textController.selection = TextSelection.collapsed(
        offset: _textController.text.length,
      );
      FaChatHost.track('voice_input_used');
    } on Object catch (e) {
      if (mounted) {
        _showSnack(
          FaChatStrings.of(
            context,
          ).chatMicError(e is StateError ? e.message : e.toString()),
        );
      }
    } finally {
      if (mounted) setState(() => _micTranscribing = false);
    }
  }

  /// Stages a batch of files as pending chips — the shared tail of the
  /// picker, paste, and drop paths (issue #465). The batch size cap is
  /// checked before anything stages (an oversized batch never lands
  /// partially); beyond [kMaxPendingAttachments] the extra files are
  /// skipped with a notice (E2).
  Future<void> stageDroppedFiles(List<FaChatUploadFile> files) async {
    final strings = FaChatStrings.of(context);
    final sizeError = uploadBatchSizeError([
      for (final file in files) (name: file.name, bytes: file.bytes),
    ], message: (total, max) => strings.uploadTooLarge(max, total));
    if (sizeError != null) {
      _showSnack(sizeError);
      return;
    }
    final room = kMaxPendingAttachments - _pendingAttachments.length;
    if (files.length > room) {
      _showSnack(strings.chatAttachmentCap(files.length - room));
    }
    for (final file in files.take(room.clamp(0, files.length))) {
      await _stagePending(file.name, file.bytes);
    }
  }

  /// OS drop delivered by the chat surface ([FaChatDropBridge]): files
  /// stage as chips, a text-only drop inserts at the cursor. Directories
  /// (iOS Files / Finder folder drags) are rejected with a hint instead
  /// of ghosting (E4); unreadable files surface the attach-error notice.
  Future<void> _handleSurfaceDrop(List<XFile> files, String? rawText) async {
    final staged = <FaChatUploadFile>[];
    for (final file in files) {
      if (file.path.isNotEmpty && Directory(file.path).existsSync()) {
        if (!mounted) return;
        _showSnack(FaChatStrings.of(context).chatDropFolderRejected(file.name));
        continue;
      }
      final Uint8List bytes;
      try {
        bytes = await file.readAsBytes();
      } on Object catch (e) {
        if (!mounted) return;
        _showSnack(
          FaChatStrings.of(context).chatAttachError(e.toString(), file.name),
        );
        continue;
      }
      staged.add((
        name: file.name,
        bytes: bytes,
        mimeType: mimeTypeForUploadName(file.name),
      ));
    }
    if (staged.isNotEmpty) {
      await stageDroppedFiles(staged);
      return;
    }
    // Text drags (desktop_drop exposes the payload as raw text on Linux).
    final text = rawText?.trim();
    if (text != null && text.isNotEmpty) insertDroppedText(text);
  }

  /// Inserts dropped/pasted text at the cursor (text drags fall back to
  /// insertion per the issue contract).
  void insertDroppedText(String text) => _insertTextAtSelection(text);

  /// Stages one picked file into `uploads/` right away and adds a pending
  /// chip for it. Failures surface as a snackbar — nothing is staged and
  /// nothing is sent.
  Future<void> _stagePending(String name, Uint8List bytes) async {
    final strings = FaChatStrings.of(context);
    final clean = sanitizeUploadName(name).split('/').last;
    if (clean.isEmpty) {
      _showSnack(strings.chatAttachNoName(name));
      return;
    }
    final service = widget.service;
    final draftStore = _draftStore;
    final draftKey = _draftKey;
    try {
      final path = await service.stageAttachment(name: clean, bytes: bytes);
      final attachment = (
        name: clean,
        path: path,
        bytes: bytes,
        mimeType: mimeTypeForUploadName(clean),
      );
      if (mounted &&
          identical(_draftStore, draftStore) &&
          _draftKey == draftKey) {
        setState(() => _pendingAttachments.add(attachment));
        _persistDraft();
      } else {
        // Staging can finish after a route unmount or session switch. Keep
        // the result with the conversation that initiated it, never the
        // conversation that happens to be visible when the future resumes.
        final draft = draftStore.draftFor(draftKey);
        draftStore.save(
          draftKey,
          ChatComposerDraft(
            text: draft.text,
            attachments: [...draft.attachments, attachment],
          ),
        );
      }
      FaChatHost.track('upload_added', {'count': 1});
    } on Object catch (e) {
      if (mounted) {
        _showSnack(strings.chatAttachError(e.toString(), clean));
      }
    }
  }

  void _removePendingAttachment(int index) {
    final removed = _pendingAttachments[index];
    setState(() => _pendingAttachments.removeAt(index));
    _persistDraft();
    // The file was staged at pick time; removing the chip drops it again
    // (best effort — a leftover in uploads/ is harmless).
    unawaited(widget.service.discardStagedAttachment(removed.path));
  }

  List<FaChatMentionOption> get _mentionOptions {
    final builder = widget.mentionOptionsBuilder;
    if (builder == null || _mentionMenuDismissed || !_focusNode.hasFocus) {
      return const [];
    }
    final mention = _activeMention(_textController.value);
    return mention == null ? const [] : builder(mention.query);
  }

  static ({int start, int end, String query})? _activeMention(
    TextEditingValue value,
  ) {
    final selection = value.selection;
    if (!selection.isValid || !selection.isCollapsed) return null;
    final caret = selection.extentOffset;
    if (caret <= 0 || caret > value.text.length) return null;
    final beforeCaret = value.text.substring(0, caret);
    final start = beforeCaret.lastIndexOf('@');
    if (start < 0) return null;
    if (start > 0) {
      final previous = value.text.substring(start - 1, start);
      if (previous.trim().isNotEmpty && !'([{<'.contains(previous)) {
        return null;
      }
    }
    final query = value.text.substring(start + 1, caret);
    if (query.trim().length != query.length || query.contains(RegExp(r'\s'))) {
      return null;
    }
    return (start: start, end: caret, query: query);
  }

  void _moveMentionHighlight(int delta, int optionCount) {
    if (optionCount == 0) return;
    setState(() {
      _mentionHighlight = (_mentionHighlight + delta) % optionCount;
      if (_mentionHighlight < 0) _mentionHighlight += optionCount;
    });
  }

  void _insertMention(FaChatMentionOption option) {
    final value = _textController.value;
    final mention = _activeMention(value);
    if (mention == null) return;
    final inserted = '@${option.label} ';
    _textController.value = TextEditingValue(
      text: value.text.replaceRange(mention.start, mention.end, inserted),
      selection: TextSelection.collapsed(
        offset: mention.start + inserted.length,
      ),
    );
    setState(() {
      _mentionHighlight = 0;
      _mentionMenuDismissed = true;
    });
    _focusNode.requestFocus();
  }

  KeyEventResult _handleMentionKey(
    KeyEvent event,
    List<FaChatMentionOption> options,
  ) {
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveMentionHighlight(1, options.length);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveMentionHighlight(-1, options.length);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      setState(() {
        _mentionHighlight = 0;
        _mentionMenuDismissed = true;
      });
      return KeyEventResult.handled;
    }
    final isEnter =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter;
    if (key == LogicalKeyboardKey.tab ||
        (isEnter && !HardwareKeyboard.instance.isShiftPressed)) {
      final index = _mentionHighlight.clamp(0, options.length - 1);
      _insertMention(options[index]);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Enter sends; Shift+Enter inserts a newline (issue #973). The key
  /// event is handled here (a Focus ancestor) so plain Enter never reaches
  /// the IME — with the field's `TextInputAction.newline` the IME would
  /// turn it into a line break. Shift+Enter falls through untouched: the
  /// IME inserts the break itself, which keeps an in-flight composing run
  /// (e.g. Cyrillic autocorrect) intact — Shift alone means newline;
  /// Cmd/Ctrl+Enter sends with or without Shift (the pre-fix precedence).
  /// Touch keyboards deliver the return key through the IME as a text
  /// delta under that same `newline` action — no hardware key event
  /// reaches this handler, so the mobile newline behavior is unchanged.
  ///
  /// Cmd/Ctrl+V is smart paste (the YoLoIT pattern): a clipboard image is
  /// staged as an upload chip, long or multi-line text becomes a staged
  /// `.txt` chip, and only short single-line text is pasted inline.
  KeyEventResult _handleComposerKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final mentionOptions = _mentionOptions;
    if (mentionOptions.isNotEmpty) {
      final result = _handleMentionKey(event, mentionOptions);
      if (result != KeyEventResult.ignored) return result;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (isEnter &&
        (!keyboard.isShiftPressed ||
            keyboard.isMetaPressed ||
            keyboard.isControlPressed)) {
      unawaited(_send(_textController.text));
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.keyV &&
        (keyboard.isMetaPressed || keyboard.isControlPressed)) {
      unawaited(_handleSmartPaste());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Smart paste: clipboard files (file refs, audio, video, images) →
  /// staged upload chips through the same [stageDroppedFiles] tail the
  /// pickers and drops use; long/multi-line text → staged `.txt` chip;
  /// short single-line text → inserted inline at the cursor. A MIXED
  /// clipboard (files + text) lands both — the chips AND the inline text;
  /// the user keeps what they want (issue #465 AC2). An unsupported rich
  /// flavor surfaces the hint toast, never silence (issue #1979 AC3).
  Future<void> _handleSmartPaste() async {
    final reader = _clipboardReader;
    if (reader != null) {
      try {
        final files = await reader();
        if (files.isNotEmpty) {
          if (mounted) await stageDroppedFiles(files);
          if (mounted) await _pasteClipboardText();
          return;
        }
      } on FaClipboardUnsupportedException {
        if (mounted) {
          _showSnack(FaChatStrings.of(context).chatClipboardUnsupported);
        }
        // Still fall through: text may be stageable/insertable alongside.
      } on Object {
        // Clipboard probing is best effort — fall through to text.
      }
    }
    if (!mounted) return;
    await _pasteClipboardText();
  }

  /// Reads text/plain off the clipboard (silently nothing when the
  /// platform denies or holds no text — the platform-honesty fallback,
  /// AC4) and applies the smart-paste rules.
  Future<void> _pasteClipboardText() async {
    String? text;
    try {
      text = (await Clipboard.getData('text/plain'))?.text;
    } on Object {
      // No clipboard access (web denial) — nothing to paste.
    }
    if (text == null || text.isEmpty || !mounted) return;
    if (_isSafeInlinePaste(text) || _looksLikeUrl(text)) {
      _insertTextAtSelection(text);
    } else {
      await _stagePending(
        'pasted-${DateTime.now().millisecondsSinceEpoch}.txt',
        Uint8List.fromList(utf8.encode(text)),
      );
    }
  }

  /// Short, single-line, control-character-free text pastes inline;
  /// anything longer or multi-line becomes a staged file chip.
  static bool _isSafeInlinePaste(String text) {
    if (text.length > 1000) return false;
    if (text.contains('\n') || text.contains('\r')) return false;
    for (final codeUnit in text.codeUnits) {
      if (codeUnit < 32 && codeUnit != 9) return false;
    }
    return true;
  }

  /// Single-line URLs paste inline, never as a file chip.
  static bool _looksLikeUrl(String text) {
    final trimmed = text.trim();
    if (trimmed.contains('\n') || trimmed.contains('\r')) return false;
    final lower = trimmed.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('file://');
  }

  void _insertTextAtSelection(String insert) {
    final value = _textController.value;
    final selection = value.selection;
    final start = selection.isValid ? selection.start : value.text.length;
    final end = selection.isValid ? selection.end : value.text.length;
    _textController.value = TextEditingValue(
      text: value.text.replaceRange(start, end, insert),
      selection: TextSelection.collapsed(offset: start + insert.length),
    );
  }

  Future<void> _send(String text) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty && _pendingAttachments.isEmpty) return;
    final interceptor = widget.onSubmit;
    if (interceptor != null) {
      var candidate = trimmed;
      // Smart paste stages a multi-line block as one .txt chip. Inspect
      // that exact payload too, so an enrollment secret cannot reach the
      // model through sendAttachments instead of sendText.
      if (candidate.isEmpty && _pendingAttachments.length == 1) {
        try {
          candidate = utf8.decode(_pendingAttachments.single.bytes);
        } on Object {
          // Binary attachments are never enrollment text.
        }
      }
      if (candidate.isNotEmpty && interceptor(context, candidate)) {
        final consumed = List.of(_pendingAttachments);
        setState(() => _pendingAttachments.clear());
        _textController.clear();
        _persistDraft();
        for (final attachment in consumed) {
          unawaited(widget.service.discardStagedAttachment(attachment.path));
        }
        return;
      }
    }
    // The IME's send action UNFOCUSES the field (EditableText finalizes
    // editing with shouldUnfocus for send/done/go/search). A chat composer
    // keeps the keyboard up instead — the follow-up message must not need a
    // re-tap. Defer past performAction's own unfocus (end of this frame).
    _scheduleFocusRestore();
    final service = widget.service;
    final draftStore = _draftStore;
    final draftKey = _draftKey;
    final pending = _consumeComposedForSend(trimmed);
    await _dispatchSend(
      trimmed,
      pending,
      service: service,
      draftStore: draftStore,
      draftKey: draftKey,
    );
  }

  /// Defers a focus restore to the end of the frame when the field holds
  /// focus right now (the IME's send action is about to steal it).
  void _scheduleFocusRestore() {
    if (!_focusNode.hasFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusNode.requestFocus();
    });
  }

  /// Clears the composer for the send: the pending chips leave the list
  /// (their metadata rides the outgoing message), the field resets, and the
  /// send telemetry fires — metadata only (never the text, never the files).
  List<ChatComposerDraftAttachment> _consumeComposedForSend(String trimmed) {
    final pending = List.of(_pendingAttachments);
    setState(() => _pendingAttachments.clear());
    _textController.clear();
    _persistDraft();
    FaChatHost.track('message_sent', {
      'has_attachments': pending.isNotEmpty,
      'text_length': trimmed.length,
    });
    return pending;
  }

  Future<void> _dispatchSend(
    String trimmed,
    List<ChatComposerDraftAttachment> pending, {
    required FaChatService service,
    required ChatComposerDraftStore draftStore,
    required Object draftKey,
  }) async {
    // Mid-run sends ride the agent's steering queue. The core interrupts at
    // the safe provider/tool boundary and injects the message; an explicit
    // service.abort() here cancelled the current run/tool and could leave the
    // follow-up unprocessed ("Operation aborted" dead-end).
    try {
      await _submitComposed(trimmed, pending, service);
      widget.onSent?.call();
    } on Object catch (e) {
      // The send itself failed before the run started: hand the chips and
      // the typed text back so nothing the user composed is lost.
      _restoreFailedSend(
        trimmed,
        pending,
        e,
        draftStore: draftStore,
        draftKey: draftKey,
      );
    }
  }

  /// The two send arms: plain text when nothing is attached, otherwise the
  /// staged-chip send. Attachments were staged into `<cwd>/uploads/` at pick
  /// time; the outgoing message references the sandbox paths so the agent
  /// reads the files with its tools (see FaChatService.sendAttachments).
  Future<void> _submitComposed(
    String trimmed,
    List<ChatComposerDraftAttachment> pending,
    FaChatService service,
  ) {
    if (pending.isEmpty) return service.sendText(trimmed);
    return service.sendAttachments(
      attachments: [
        for (final attachment in pending)
          (
            path: attachment.path,
            bytes: attachment.bytes,
            mimeType: attachment.mimeType,
          ),
      ],
      text: trimmed,
    );
  }

  /// Hands the chips and the typed text back after a failed send so nothing
  /// the user composed is lost, plus the failure notice.
  void _restoreFailedSend(
    String trimmed,
    List<ChatComposerDraftAttachment> pending,
    Object error, {
    required ChatComposerDraftStore draftStore,
    required Object draftKey,
  }) {
    if (mounted &&
        identical(_draftStore, draftStore) &&
        _draftKey == draftKey) {
      setState(() => _pendingAttachments.addAll(pending));
      _textController.text = trimmed;
      _persistDraft();
      _showSnack(FaChatStrings.of(context).chatSendError(error.toString()));
      return;
    }
    // A switch/unmount during the send must not resurrect A's failed draft
    // inside B. Restore it directly to its original keyed snapshot instead.
    final draft = draftStore.draftFor(draftKey);
    draftStore.save(
      draftKey,
      ChatComposerDraft(
        text: draft.text.isEmpty ? trimmed : draft.text,
        attachments: [...draft.attachments, ...pending],
      ),
    );
  }

  /// Picks arbitrary files and stages them as pending attachments. Staging
  /// happens immediately — the chips wait in the composer until the user
  /// sends (see [_send]). The batch flows through [stageDroppedFiles], the
  /// same size-cap/attachment-cap tail the paste and drop paths use.
  Future<void> _attachFiles(FaChatUploadPicker picker) async {
    final List<FaChatUploadFile> picked;
    try {
      picked = await picker();
    } on Object catch (e) {
      if (mounted) {
        _showSnack(FaChatStrings.of(context).chatUploadFailed(e.toString()));
      }
      return;
    }
    if (picked.isEmpty || !mounted) return;
    await stageDroppedFiles(picked);
  }

  void _showSnack(String message) {
    // Every composer snack is a failure/limit notice — all carry the copy
    // affordance (issue #869).
    showFahErrorSnack(
      context,
      message,
      duration: const Duration(seconds: 3),
      hideCurrent: true,
    );
  }

  void _showAttachmentSheet() {
    final strings = FaChatStrings.of(context);
    final galleryPicker = _galleryPicker;
    final cameraPicker = _cameraPicker;
    final uploadPicker = _uploadPicker;

    // Skip the sheet when there's only one option — go straight to the
    // picker (e.g. on macOS the camera is hidden, leaving gallery +
    // file; if only one is wired up there's no choice to make).
    final available = <(IconData, String, FaChatUploadPicker)>[
      if (galleryPicker != null)
        (Icons.photo_library, strings.chatGallery, galleryPicker),
      if (cameraPicker != null)
        (Icons.camera_alt, strings.chatCamera, cameraPicker),
      if (uploadPicker != null)
        (Icons.upload_file, strings.chatAttachFile, uploadPicker),
    ];
    if (available.length == 1) {
      _attachFiles(available.single.$3);
      return;
    }

    showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (icon, label, picker) in available)
              ListTile(
                leading: Icon(icon),
                title: Text(label),
                onTap: () {
                  Navigator.of(context).pop();
                  _attachFiles(picker);
                },
              ),
          ],
        ),
      ),
    );
  }

  /// One pending attachment in the composer: a thumbnail for decodable
  /// raster images, an icon + name + size chip otherwise (SVG previews stay
  /// generic — see [isInlineImageMimeType]), each with a remove affordance.
  Widget _buildPendingAttachmentChip(int index) {
    final attachment = _pendingAttachments[index];
    final isImage = isInlineImageMimeType(attachment.mimeType);
    final palette = fahChatColorsOf(context);
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: palette.panel,
        border: Border.all(color: palette.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (isImage)
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.memory(
                attachment.bytes,
                height: 48,
                width: 48,
                fit: BoxFit.cover,
                errorBuilder: (context, error, stackTrace) =>
                    const Icon(Icons.broken_image_outlined, size: 24),
              ),
            )
          else ...[
            Icon(chipIconForMimeType(attachment.mimeType), size: 18),
            const SizedBox(width: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 200),
              child: Text(
                '${attachment.name.split('/').last} · '
                '${formatFileSize(attachment.bytes.length)}',
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            tooltip: FaChatStrings.of(context).chatRemoveAttachment,
            onPressed: () => _removePendingAttachment(index),
          ),
        ],
      ),
    );
  }

  /// Whether any picker backend is wired (constructor override or host
  /// hook) — the order the attach sheet lists them in.
  bool get _hasAnyPicker =>
      _galleryPicker != null || _cameraPicker != null || _uploadPicker != null;

  /// The attach button renders only when attachments are on AND at least
  /// one picker is reachable.
  bool get _showAttach => widget.features.attachments && _hasAnyPicker;

  /// The mic renders only when the feature is on and the backend reports
  /// itself available.
  bool get _showMic =>
      widget.features.voiceInput &&
      _voiceInput != null &&
      _voiceInput.isAvailable;

  bool get _hasComposedText => _textController.text.trim().isNotEmpty;

  /// A recording/transcribing take never disappears mid-flight.
  bool get _micBusy => _micRecording || _micTranscribing;

  /// The one-action slot swaps to send/stop while idle with no mic wired,
  /// or while a run streams with an empty field (the stop arm).
  bool get _slotForcesSendStop => !_micBusy && (_isStreaming || !_showMic);

  /// iMessage-style trailing slot: exactly one action — the mic while the
  /// field is empty and idle, stop while streaming with an empty field,
  /// send as soon as the field has text. Default mode (no slot) keeps the
  /// send/stop button always visible.
  bool get _slotShowsSendStop =>
      !widget.hideMicWhenNotEmpty || _hasComposedText || _slotForcesSendStop;

  /// A running take (recording pulse / transcribing spinner) or an idle
  /// empty field keeps the mic in the slot.
  bool get _slotKeepsMic => _micBusy || (!_hasComposedText && !_isStreaming);

  bool get _slotShowsMic =>
      _showMic && (!widget.hideMicWhenNotEmpty || _slotKeepsMic);

  @override
  Widget build(BuildContext context) {
    final mentionOptions = _mentionOptions;
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_pendingAttachments.isNotEmpty) _buildAttachmentChipsRow(),
        if (widget.service.pendingSteerTexts.isNotEmpty) _buildSteerRows(),
        _buildFieldRow(),
      ],
    );
    final tokens = FaDesignTokens.of(context);
    // Safe-area and outer margins stay OUTSIDE the rounded surface. The
    // field row is compact, while glass/material and its shadow remain
    // clipped inside the same floating bounds in every visual direction.
    return SafeArea(
      top: false,
      // The transcript reserves the vertical rail above; the composer owns
      // the free bottom lane. Applying right again would shrink it twice.
      right: !FaDuoControlRail.isActive(context),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (mentionOptions.isNotEmpty) _buildMentionMenu(mentionOptions),
            FaSurface(
              key: const ValueKey('faChatFloatingComposer'),
              glass: true,
              useBackdropGroup: true,
              borderRadius: BorderRadius.circular(tokens.radiusLg),
              tintAmount: .10,
              tintOpacity: .35,
              child: content,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMentionMenu(List<FaChatMentionOption> options) {
    final palette = fahChatColorsOf(context);
    final highlighted = _mentionHighlight.clamp(0, options.length - 1);
    return Container(
      key: const ValueKey('faChatMentionMenu'),
      width: double.infinity,
      margin: const EdgeInsets.only(left: 12, bottom: 6),
      constraints: BoxConstraints(
        maxWidth: (MediaQuery.sizeOf(context).width - 40).clamp(0.0, 320.0),
        maxHeight: 240,
      ),
      decoration: BoxDecoration(
        color: palette.panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Theme.of(context).dividerColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView.builder(
        shrinkWrap: true,
        padding: const EdgeInsets.symmetric(vertical: 4),
        itemCount: options.length,
        itemBuilder: (context, index) {
          final option = options[index];
          return Material(
            color: index == highlighted
                ? palette.indigo.withValues(alpha: .12)
                : Colors.transparent,
            child: ListTile(
              key: ValueKey('mentionOption:${option.id}'),
              dense: true,
              minLeadingWidth: 24,
              horizontalTitleGap: 8,
              contentPadding: const EdgeInsets.symmetric(horizontal: 12),
              leading: Icon(option.icon, size: 18, color: palette.dim),
              title: Text(
                option.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: option.online ? palette.teal : palette.dim,
                  shape: BoxShape.circle,
                ),
              ),
              onTap: () => _insertMention(option),
            ),
          );
        },
      ),
    );
  }

  /// The pending-attachment chip strip above the field.
  Widget _buildAttachmentChipsRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (var i = 0; i < _pendingAttachments.length; i++)
              _buildPendingAttachmentChip(i),
          ],
        ),
      ),
    );
  }

  /// The queued-steer rows: messages typed while a run was streaming,
  /// waiting to steer it (the schedule icon marks the wait).
  Widget _buildSteerRows() {
    final theme = Theme.of(context);
    final palette = fahChatColorsOf(context);
    final pending = widget.service.pendingSteerTexts;
    final notices = pending.where(isFaSystemNoticeContent).toList();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (notices.isNotEmpty) SystemNoticeTile(notices: notices),
          for (final text in pending.where(
            (text) => !isFaSystemNoticeContent(text),
          ))
            Container(
              margin: const EdgeInsets.only(bottom: 6),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: palette.userBubble.withValues(alpha: 0.6),
                border: Border.all(color: palette.userBubbleBorder),
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      text,
                      style: theme.textTheme.bodyMedium,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(Icons.schedule, size: 16, color: palette.dim),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// The field row: leading slot (launcher toggle / attach button), the
  /// multiline text field, and the trailing action slot.
  Widget _buildFieldRow() {
    final palette = fahChatColorsOf(context);
    final strings = FaChatStrings.of(context);
    // With no leading control at all (attachments disabled, no host
    // leadingBuilder) the 2pt icon-hugging inset would put the caret
    // almost on the capsule rim — give the bare field real leading air.
    final hasLeading = widget.leadingBuilder != null || _showAttach;
    return Padding(
      key: const ValueKey('faChatComposerFieldRow'),
      // Attachment hugs the leading edge; Send keeps two extra points of
      // trailing optical air so its arrow never crowds the capsule rim.
      // The text decorator owns the icon-to-text gap.
      padding: EdgeInsets.fromLTRB(hasLeading ? 2 : 12, 2, 4, 2),
      child: Row(
        children: [
          if (widget.leadingBuilder != null)
            widget.leadingBuilder!(context)
          else if (_showAttach)
            _buildAttachButton(palette, strings),
          Expanded(child: _buildTextField()),
          ..._buildTrailingSlot(palette, strings),
        ],
      ),
    );
  }

  ButtonStyle _compactControlStyle() => IconButton.styleFrom(
    minimumSize: const Size.square(36),
    maximumSize: const Size.square(36),
    padding: EdgeInsets.zero,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  Widget _buildAttachButton(FahColors palette, FaChatStrings strings) {
    return IconButton(
      key: const ValueKey('faChatComposerAttachButton'),
      // The modern "add content" mark: a plus in a rounded square
      // (owner-approved B3, see [FaAttachGlyph]) — its 2px stroke rhymes
      // with the mic circle in the one-action slot.
      icon: FaAttachGlyph(color: palette.dim, size: 18),
      iconSize: 18,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      style: _compactControlStyle(),
      tooltip: strings.chatAttachTooltip,
      onPressed: _showAttachmentSheet,
    );
  }

  Widget _buildTextField() {
    final palette = fahChatColorsOf(context);
    // No wrapper padding: a 4px leading InputDecorator inset keeps the
    // caret close to the attachment control. The trailing inset stays 10px
    // so text does not collide with the microphone.
    return Focus(
      onKeyEvent: _handleComposerKey,
      child: Actions(
        actions: <Type, Action<Intent>>{
          // Native Edit > Paste and browser paste dispatch an intent rather
          // than the hardware key event above. Route both through smart paste
          // so an image never falls back to EditableText's text-only reader.
          PasteTextIntent: CallbackAction<PasteTextIntent>(
            onInvoke: (_) {
              unawaited(_handleSmartPaste());
              return null;
            },
          ),
        },
        child: TextField(
          key: const ValueKey('faChatComposerTextField'),
          controller: _textController,
          focusNode: _focusNode,
          style: TextStyle(color: palette.text, fontSize: 14, height: 1.4),
          decoration:
              // The host-localized hint (the session surface scopes
              // FaChatStrings; channel chats override it with "Message
              // <channel>").
              faComposerFieldDecoration(
                FaChatStrings.of(context).chatInputHint,
              ).copyWith(
                contentPadding: const EdgeInsets.fromLTRB(4, 8, 10, 8),
                // A narrow rotated Duo lane ellipsizes the hint instead of
                // growing the floating composer into a two-line placeholder.
                hintMaxLines:
                    (FaDuoLayoutScope.maybeOf(context)?.isDuo ??
                        FaDuoControlRail.isActive(context))
                    ? 1
                    : null,
                isDense: true,
                // The outer FaSurface is the composer's ONLY filled, bordered
                // surface. A nested InputDecorator fill/outline produced doubled
                // horizontal rules and a second right edge with the real glass
                // renderer; InputBorder.none keeps editing inside that one clip.
                filled: false,
                fillColor: Colors.transparent,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                focusedErrorBorder: InputBorder.none,
              ),
          // Multiline: Shift+Enter (hardware) or the touch return key
          // inserts a line break; plain Enter sends (_handleComposerKey).
          // The field grows 1→6 lines and then scrolls internally.
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          maxLines: 6,
          minLines: 1,
        ),
      ),
    );
  }

  /// The trailing actions: the iMessage-style one-action slot swaps mic ↔
  /// send/stop through an AnimatedSwitcher; the default (full chat screen)
  /// mode keeps both always visible, each under its own visibility rule.
  List<Widget> _buildTrailingSlot(FahColors palette, FaChatStrings strings) {
    if (widget.hideMicWhenNotEmpty) {
      return [_buildOneActionSlot(palette, strings)];
    }
    return _buildAlwaysVisibleActions(palette, strings);
  }

  List<Widget> _buildAlwaysVisibleActions(
    FahColors palette,
    FaChatStrings strings,
  ) {
    // While the primary button itself is the voice-mode entry (empty
    // composer), the separate circular voice-chat button would duplicate
    // it, so it only appears once the primary shows send/stop again.
    final showSeparateVoice =
        widget.onVoiceChat != null && !_primaryShowsVoiceMode;
    return [
      if (_slotShowsMic) _buildMicButton(context),
      AnimatedSize(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeOutCubic,
        alignment: Alignment.centerRight,
        child: showSeparateVoice
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_slotShowsMic) const SizedBox(width: 4),
                  _buildVoiceChatButton(context),
                ],
              )
            : const SizedBox.shrink(),
      ),
      // One compact, explicit gap: no legacy trailing inset on the mic.
      if ((_slotShowsMic || showSeparateVoice) && _slotShowsSendStop)
        const SizedBox(width: 4),
      if (_slotShowsSendStop) _buildSendStopButton(palette, strings),
    ];
  }

  /// Text or staged attachments that a tap on Send would actually send.
  bool get _hasSendableContent =>
      _hasComposedText || _pendingAttachments.isNotEmpty;

  /// Stop while streaming AND nothing typed; with text in the field the
  /// button is a steer-send (interrupt the turn and run the message).
  bool get _showStop => _isStreaming && !_hasComposedText;

  /// The primary button doubles as the voice-mode entry: an empty composer
  /// with nothing staged, idle (no Stop arm), live voice wired and not
  /// already in a call. Otherwise the primary keeps its send/stop role.
  bool get _primaryShowsVoiceMode =>
      !widget.hideMicWhenNotEmpty &&
      widget.onVoiceChat != null &&
      !widget.voiceChatActive &&
      !_showStop &&
      !_hasSendableContent;

  Widget _buildOneActionSlot(FahColors palette, FaChatStrings strings) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: ScaleTransition(scale: animation, child: child),
      ),
      child: _slotShowsMic
          ? KeyedSubtree(
              key: const ValueKey('composerTrailingMic'),
              child: _buildMicButton(context),
            )
          : _slotShowsSendStop
          ? KeyedSubtree(
              key: const ValueKey('composerTrailingSend'),
              child: _buildSendStopButton(palette, strings),
            )
          : const SizedBox(key: ValueKey('composerTrailingNone')),
    );
  }

  /// The send/stop control: a solid accent capsule (40x34, radius 17)
  /// inset 4pt from the composer pill's right edge. The corner
  /// radius (17 = pillRadius - leadingInset) continues the pill's curvature as
  /// a concentric arc. Stop while streaming with an empty field, send
  /// (or steer-send mid-stream) otherwise. The capsule is the
  /// owner-approved prototype look — solid opaque accent, no glass or
  /// border, with only a soft accent halo — and a disabled arm renders the
  /// same capsule dimmed.
  Widget _buildSendStopButton(FahColors palette, FaChatStrings strings) {
    final showStop = _showStop;
    final showVoice = _primaryShowsVoiceMode;
    final VoidCallback? onPressed = showStop
        ? widget.service.abort
        : showVoice
        ? widget.onVoiceChat
        : () => _send(_textController.text);
    // The arms are always wired today (send/steer/abort never unset), so
    // the capsule renders enabled; the disabled contract is "the same
    // capsule, dimmed" — never a shape or glyph swap.
    final Widget glyph;
    if (showStop) {
      // Same widget type and key as the send glyph: a send ↔ stop swap
      // updates in place (instant, as before) instead of cross-fading,
      // while the voice ↔ send/stop morph animates.
      glyph = const Center(
        key: ValueKey('faChatComposerSendGlyph'),
        child: Icon(Icons.stop, key: ValueKey('stop'), size: 22.5),
      );
    } else if (showVoice) {
      glyph = const Center(
        key: ValueKey('voice'),
        child: Icon(
          Icons.graphic_eq_rounded,
          key: ValueKey('voice-live-toggle'),
          size: 22,
        ),
      );
    } else {
      glyph = const Center(
        key: ValueKey('faChatComposerSendGlyph'),
        // Material's unrotated plane is the horizontal mark.
        // Center it exactly; no optical offset or extra tilt.
        child: Icon(Icons.send_rounded, size: 24),
      );
    }
    return SizedBox(
      key: const ValueKey('faChatComposerSendButton'),
      width: 40,
      height: 34,
      child: DecoratedBox(
        key: const ValueKey('faChatComposerSendGlow'),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(17),
          boxShadow: [
            BoxShadow(
              color: palette.indigo.withValues(alpha: .14),
              blurRadius: 8,
              spreadRadius: -1,
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(17),
          child: ColoredBox(
            color: palette.indigo,
            child: IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 40, height: 34),
              style: IconButton.styleFrom(
                minimumSize: const Size(40, 34),
                maximumSize: const Size(40, 34),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              icon: AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.6, end: 1).animate(animation),
                    child: child,
                  ),
                ),
                child: glyph,
              ),
              color: palette.onAccent,
              tooltip: showStop
                  ? strings.chatAbortTooltip
                  : showVoice
                  ? strings.chatVoiceChatStart
                  : (_isStreaming
                        ? strings.chatSteerTooltip
                        : strings.chatSendTooltip),
              onPressed: onPressed,
            ),
          ),
        ),
      ),
    );
  }

  /// The composer's live voice-chat button: a circular waveform control
  /// (the same two-button composer language as the reference call UI). The
  /// accent fill means a call is active — tapping it ends the call.
  Widget _buildVoiceChatButton(BuildContext context) {
    final palette = fahChatColorsOf(context);
    final strings = FaChatStrings.of(context);
    final active = widget.voiceChatActive;
    return Container(
      key: const ValueKey('voice-live-toggle'),
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: active ? palette.indigo : palette.panelAlt,
        shape: BoxShape.circle,
        border: Border.all(color: active ? palette.indigo : palette.border),
      ),
      child: IconButton(
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 36, height: 36),
        style: _compactControlStyle(),
        tooltip: active
            ? strings.chatVoiceChatOn
            : strings.chatVoiceChatStart,
        onPressed: widget.onVoiceChat,
        icon: Icon(
          Icons.graphic_eq_rounded,
          size: 18,
          color: active ? palette.onAccent : palette.dim,
        ),
      ),
    );
  }

  /// The composer's voice-input button: idle shows a mic (tap to record),
  /// recording pulses red (tap again to stop + transcribe), transcribing
  /// shows a spinner. Rendered only when the host's voice-input hook
  /// reports itself available.
  Widget _buildMicButton(BuildContext context) {
    final strings = FaChatStrings.of(context);
    if (_micTranscribing) {
      return const SizedBox.square(
        dimension: 36,
        child: Center(
          child: SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    if (_micRecording) {
      final error = Theme.of(context).colorScheme.error;
      return AnimatedBuilder(
        animation: _micPulse,
        builder: (context, child) => IconButton(
          icon: Icon(
            Icons.mic,
            size: 18,
            color: Color.lerp(
              error,
              error.withValues(alpha: 0.35),
              _micPulse.value,
            ),
          ),
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          style: _compactControlStyle(),
          tooltip: strings.chatMicStopTooltip,
          onPressed: _toggleMic,
        ),
      );
    }
    final idle = IconButton(
      icon: const Icon(Icons.mic_none, size: 18),
      iconSize: 18,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      style: _compactControlStyle(),
      tooltip: strings.chatMicTooltip,
      onPressed: _toggleMic,
    );
    if (!widget.hideMicWhenNotEmpty) return idle;
    // iMessage-style slot: the idle mic sits in the same 36px circle the
    // send button occupies, filled with the text field's pill color plus a
    // hairline border so the two states of the slot read as one control.
    final palette = fahChatColorsOf(context);
    return Container(
      decoration: BoxDecoration(
        color: palette.panelAlt,
        border: Border.all(color: palette.border),
        shape: BoxShape.circle,
      ),
      child: idle,
    );
  }
}
