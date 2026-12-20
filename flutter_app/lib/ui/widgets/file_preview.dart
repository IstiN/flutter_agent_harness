import 'dart:convert';

import 'package:fa/l10n/l10n_ext.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:pointer_interceptor/pointer_interceptor.dart';

import 'package:fa/services/drive/drive_file_saver.dart';
import 'package:fa/services/file_speech.dart';
import 'package:fa/services/markdown_frontmatter.dart';
import 'package:fa/services/speech_service.dart' show FileSpeechAction;
import 'package:fa/ui/widgets/code_viewer.dart';
import 'package:fa/ui/widgets/html_preview_stub.dart'
    if (dart.library.html) 'package:fa/ui/widgets/html_preview_web.dart';
import 'package:fa/ui/markdown_style.dart';
import 'package:fa/ui/widgets/media_player.dart';
import 'package:fa/ui/widgets/wide_layout_shell.dart';
import 'package:fa_ui/fa_ui.dart'
    show
        FaButton,
        FaButtonVariant,
        FaChatHost,
        FaChatStrings,
        FaSpeechPlayback,
        showFahErrorSnack;

/// Files larger than this are never loaded for preview (4 MB).
const int kPreviewReadCapBytes = 4 * 1024 * 1024;

/// Image/video previews are read whole (Image.memory / the video player
/// take bytes): generated PNGs and short clips exceed the 4 MB text cap.
const int kPreviewMediaReadCapBytes = 50 * 1024 * 1024;

int previewReadCapFor(String name) {
  final ext = fileExtension(name);
  if (_kImageExtensions.contains(ext) ||
      _kVideoExtensions.contains(ext) ||
      _kAudioExtensions.contains(ext)) {
    return kPreviewMediaReadCapBytes;
  }
  return kPreviewReadCapBytes;
}

/// Displayed text is truncated to this many characters (~512 KB).
const int kTextPreviewCapChars = 512 * 1024;

const _kImageExtensions = {'.png', '.jpg', '.jpeg', '.gif', '.webp'};
const _kMarkdownExtensions = {'.md', '.markdown'};
const _kHtmlExtensions = {'.html', '.htm'};

/// Audio/video extensions previewed with the sandbox media players
/// (music/speech the agent generates, screen recordings, voice notes).
const _kAudioExtensions = {'.mp3', '.wav', '.m4a', '.aac', '.ogg', '.flac'};
const _kVideoExtensions = {'.mp4', '.mov', '.webm', '.m4v'};

/// Builds the in-app rendering surface for an HTML file's [html] markup.
///
/// Defaults to the platform [HtmlFilePreview] (webview on mobile/desktop,
/// sandboxed iframe on web); tests inject a fake because the webview
/// plugin has no platform implementation on the host test runner.
typedef HtmlPreviewBuilder = Widget Function(BuildContext context, String html);

/// Formats a byte count as a short human-readable string.
String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}

/// Lowercased file extension of [name] (including the dot), or ''.
String fileExtension(String name) {
  final dot = name.lastIndexOf('.');
  return dot <= 0 ? '' : name.substring(dot).toLowerCase();
}

/// Rich rendering offered for [name]'s extension, if any.
_RichKind _richKindFor(String name) {
  final ext = fileExtension(name);
  if (_kMarkdownExtensions.contains(ext)) return _RichKind.markdown;
  if (_kHtmlExtensions.contains(ext)) return _RichKind.html;
  return _RichKind.none;
}

/// Image format magic-byte signatures (matched as prefixes).
const _kPngMagic = [0x89, 0x50, 0x4E, 0x47];
const _kJpegMagic = [0xFF, 0xD8, 0xFF];
const _kGifMagic = [0x47, 0x49, 0x46, 0x38]; // GIF8
const _kRiffMagic = [0x52, 0x49, 0x46, 0x46]; // RIFF
const _kWebpMagic = [0x57, 0x45, 0x42, 0x50]; // WEBP

/// Whether [bytes] match [magic] starting at [offset].
@visibleForTesting
bool magicMatchesAt(Uint8List bytes, int offset, List<int> magic) {
  if (offset + magic.length > bytes.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (bytes[offset + i] != magic[i]) return false;
  }
  return true;
}

/// RIFF container sniff: WEBP lives at bytes 8..11 of a RIFF header.
bool _sniffsAsWebp(Uint8List bytes) =>
    bytes.length >= 12 &&
    magicMatchesAt(bytes, 0, _kRiffMagic) &&
    magicMatchesAt(bytes, 8, _kWebpMagic);

/// Magic-byte sniff for the image formats we preview.
@visibleForTesting
bool sniffsAsImage(Uint8List bytes) =>
    magicMatchesAt(bytes, 0, _kPngMagic) ||
    magicMatchesAt(bytes, 0, _kJpegMagic) ||
    magicMatchesAt(bytes, 0, _kGifMagic) ||
    _sniffsAsWebp(bytes);

/// Git-style binary heuristic: a NUL byte in the first 8 KB means binary.
bool _looksBinary(Uint8List bytes) {
  final probe = bytes.length < 8192 ? bytes.length : 8192;
  for (var i = 0; i < probe; i++) {
    if (bytes[i] == 0) return true;
  }
  return false;
}

enum _PreviewState { loading, text, image, audio, video, info, error, missing }

/// Rich rendering available for a text file beyond the raw source view.
enum _RichKind {
  /// Plain text: source view only, no toggle.
  none,

  /// Markdown: rendered via `flutter_markdown` with the app's stylesheet.
  markdown,

  /// HTML: rendered via the platform [HtmlFilePreview].
  html,
}

/// Which pane of a rich text preview is shown.
enum _TextViewMode { preview, source }

/// Read-only preview of a single file in an [ExecutionEnv].
///
/// Text files render as scrollable monospace (truncated past
/// [kTextPreviewCapChars]); Markdown (`.md`/`.markdown`) and HTML
/// (`.html`/`.htm`) files additionally get a Preview|Source toggle — the
/// preview renders formatted Markdown or the page itself, the source is
/// the monospace view. Images (by extension and magic bytes) render via
/// [Image.memory]; audio/video files (by extension) play inline via the
/// sandbox media players; anything else shows an info placeholder. Used
/// embedded in the wide-layout file panel and inside [FilePreviewScreen] on
/// narrow layouts.
class FilePreviewView extends StatefulWidget {
  const FilePreviewView({
    super.key,
    required this.env,
    required this.path,
    required this.name,
    this.htmlPreviewBuilder,
    this.audioControllerFactory,
    this.videoControllerFactory,
    this.onClose,
    this.onStale,
  });

  /// The environment to read the file from.
  final ExecutionEnv env;

  /// Path of the file in [env]'s namespace.
  final String path;

  /// Display name (basename) of the file.
  final String name;

  /// Override for the HTML rendering surface; tests inject a fake because
  /// the webview plugin has no platform implementation on the host.
  final HtmlPreviewBuilder? htmlPreviewBuilder;

  /// Playback engine overrides for the audio/video previews; tests inject
  /// fakes (the real defaults use audioplayers / video_player).
  final SandboxAudioControllerFactory? audioControllerFactory;
  final SandboxVideoControllerFactory? videoControllerFactory;

  /// Closes this preview after a stale-file message. Both Files surfaces
  /// supply it; standalone embedders may omit the close action.
  final VoidCallback? onClose;

  /// Invalidates/reloads the owning Files listing when the path is stale.
  final Future<void> Function()? onStale;

  @override
  State<FilePreviewView> createState() => _FilePreviewViewState();
}

class _FilePreviewViewState extends State<FilePreviewView> {
  _PreviewState _state = _PreviewState.loading;
  String? _text;
  bool _truncated = false;
  Uint8List? _imageBytes;
  Uint8List? _mediaBytes;
  int _size = 0;
  String? _message;

  /// Rich rendering available for the loaded text file (by extension).
  _RichKind _richKind = _RichKind.none;

  /// Which pane is shown when [_richKind] offers a rendered preview.
  _TextViewMode _viewMode = _TextViewMode.preview;

  /// Whether the source view is in edit mode (inline [CodeEditor]).
  bool _editing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_state != _PreviewState.loading) {
      setState(() => _state = _PreviewState.loading);
    }
    try {
      final bytes = await _readPreviewBytes();
      if (bytes == null) return;
      _showPreviewFor(bytes);
    } on Object catch (e) {
      // Defensive: the FileSystem contract says operations never throw, but
      // a broken backend must not take down the browser UI.
      if (mounted) _showError(e.toString());
    }
  }

  /// Stats then reads the file; null when it vanished, is too large, or
  /// the read failed (the reason is already on screen).
  Future<Uint8List?> _readPreviewBytes() async {
    final info = await _statPreviewFile();
    if (info == null) return null;
    if (info.size > previewReadCapFor(widget.name)) {
      if (!mounted) return null;
      _showInfo(context.l10n.filePreviewTooLarge);
      return null;
    }
    return _readCappedBytes();
  }

  Future<FileInfo?> _statPreviewFile() async {
    final infoResult = await widget.env.fileInfo(widget.path);
    if (!mounted) return null;
    final info = infoResult.valueOrNull;
    if (info == null) {
      await _showReadError(
        infoResult.errorOrNull,
        context.l10n.filePreviewCannotStat,
      );
      return null;
    }
    _size = info.size;
    return info;
  }

  Future<Uint8List?> _readCappedBytes() async {
    final bytesResult = await widget.env.readBinaryFile(widget.path);
    if (!mounted) return null;
    final bytes = bytesResult.valueOrNull;
    if (bytes == null) {
      await _showReadError(
        bytesResult.errorOrNull,
        context.l10n.filePreviewCannotRead,
      );
      return null;
    }
    return bytes;
  }

  void _showPreviewFor(Uint8List bytes) {
    final ext = fileExtension(widget.name);
    if (_kImageExtensions.contains(ext)) {
      _showImagePreview(bytes);
    } else {
      _showNonImagePreview(bytes, ext);
    }
  }

  void _showImagePreview(Uint8List bytes) {
    if (!sniffsAsImage(bytes)) {
      _showInfo(context.l10n.filePreviewNoPreview);
    } else {
      setState(() {
        _imageBytes = bytes;
        _state = _PreviewState.image;
      });
    }
  }

  void _showNonImagePreview(Uint8List bytes, String ext) {
    // Audio/video preview hands the raw bytes to the sandbox media
    // players — no sniffing (the extension is the contract, like the
    // chat's media tiles).
    if (_kAudioExtensions.contains(ext)) {
      _setMediaPreview(bytes, _PreviewState.audio);
      return;
    }
    if (_kVideoExtensions.contains(ext)) {
      _setMediaPreview(bytes, _PreviewState.video);
      return;
    }
    if (_looksBinary(bytes)) {
      _showInfo(context.l10n.filePreviewNoPreview);
      return;
    }
    _showTextPreview(bytes);
  }

  void _setMediaPreview(Uint8List bytes, _PreviewState state) {
    setState(() {
      _mediaBytes = bytes;
      _state = state;
    });
  }

  void _showTextPreview(Uint8List bytes) {
    var text = utf8.decode(bytes, allowMalformed: true);
    final truncated = text.length > kTextPreviewCapChars;
    if (truncated) text = text.substring(0, kTextPreviewCapChars);
    setState(() {
      _text = text;
      _truncated = truncated;
      _richKind = _richKindFor(widget.name);
      _state = _PreviewState.text;
    });
  }

  Future<void> _showReadError(FileError? error, String fallback) async {
    final hydrationFailure =
        error?.cause is FileError || error?.cause is DriveProviderException;
    if (error?.code == FileErrorCode.notFound && !hydrationFailure) {
      setState(() => _state = _PreviewState.missing);
      await widget.onStale?.call();
      return;
    }
    // Genuine hydration/backend failures stay visible with their typed
    // message; only an ordinary missing path becomes the stale-file UI.
    _showError(error?.message ?? fallback);
  }

  void _showError(String message) {
    setState(() {
      _message = message;
      _state = _PreviewState.error;
    });
  }

  void _showInfo(String message) {
    setState(() {
      _message = message;
      _state = _PreviewState.info;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return switch (_state) {
      _PreviewState.loading => const Center(child: CircularProgressIndicator()),
      _PreviewState.error => _CenteredMessage(
        icon: Icons.error_outline,
        iconColor: theme.colorScheme.error,
        title: context.l10n.filePreviewLoadError,
        detail: _message,
      ),
      _PreviewState.missing => _MissingFileMessage(
        onRetry: _load,
        onClose: widget.onClose,
      ),
      _PreviewState.info => _CenteredMessage(
        icon: Icons.insert_drive_file_outlined,
        title: widget.name,
        detail: '${formatFileSize(_size)} — $_message',
      ),
      _PreviewState.image => InteractiveViewer(
        child: Center(
          child: Image.memory(
            _imageBytes!,
            errorBuilder: (context, error, stackTrace) => _CenteredMessage(
              icon: Icons.broken_image_outlined,
              title: context.l10n.filePreviewDecodeError,
            ),
          ),
        ),
      ),
      _PreviewState.audio => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: SandboxAudioPlayer(
            bytes: Future.value(_mediaBytes),
            controllerFactory: widget.audioControllerFactory,
          ),
        ),
      ),
      _PreviewState.video => Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: SandboxVideoPlayer(
            path: widget.path,
            bytes: Future.value(_mediaBytes),
            controllerFactory: widget.videoControllerFactory,
          ),
        ),
      ),
      _PreviewState.text => _buildTextPreview(theme),
    };
  }

  /// Text preview: raw monospace source, plus a Preview|Source toggle and
  /// a rendered pane for Markdown/HTML files.
  Widget _buildTextPreview(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_richKind != _RichKind.none)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Align(
              alignment: Alignment.centerRight,
              child: SegmentedButton<_TextViewMode>(
                segments: [
                  ButtonSegment(
                    value: _TextViewMode.preview,
                    label: Text(context.l10n.filePreviewTabPreview),
                  ),
                  ButtonSegment(
                    value: _TextViewMode.source,
                    label: Text(context.l10n.filePreviewTabSource),
                  ),
                ],
                selected: {_viewMode},
                onSelectionChanged: (selection) =>
                    setState(() => _viewMode = selection.first),
              ),
            ),
          ),
        if (_truncated)
          Container(
            color: theme.colorScheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              context.l10n.filePreviewTruncated(
                formatFileSize(kTextPreviewCapChars),
              ),
              style: theme.textTheme.labelSmall,
            ),
          ),
        Expanded(
          child: _showSource
              ? _buildSourceView(theme)
              : _buildRichPreview(theme),
        ),
      ],
    );
  }

  bool get _showSource =>
      _richKind == _RichKind.none || _viewMode == _TextViewMode.source;

  /// The rendered pane for Markdown/HTML files.
  Widget _buildRichPreview(ThemeData theme) {
    return switch (_richKind) {
      _RichKind.markdown => _buildMarkdownPreview(theme),
      _RichKind.html => _buildHtmlPreview(context),
      _RichKind.none => _buildSourceView(
        theme,
      ), // unreachable, keeps switch total
    };
  }

  /// Markdown body plus a clean YAML-frontmatter metadata card (notes from
  /// the agent carry `---` metadata blocks that used to render as one mashed
  /// paragraph above the body).
  Widget _buildMarkdownPreview(ThemeData theme) {
    final doc = parseMarkdownFrontmatter(_text!);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (doc.present && doc.fields.isNotEmpty) ...[
            _FrontmatterCard(fields: doc.fields),
            const SizedBox(height: 12),
          ],
          MarkdownBody(
            data: doc.body,
            selectable: true,
            styleSheet: fahMarkdownStyleSheet(theme),
          ),
        ],
      ),
    );
  }

  Widget _buildHtmlPreview(BuildContext context) {
    final builder =
        widget.htmlPreviewBuilder ??
        (context, html) => HtmlFilePreview(html: html);
    return builder(context, _text!);
  }

  /// The raw monospace view used for plain text and the Source pane.
  /// Falls back to the inline [CodeEditor] when [_editing] is toggled.
  Widget _buildSourceView(ThemeData theme) {
    if (_editing && !_truncated) {
      return CodeEditor(
        content: _text!,
        path: widget.path,
        env: widget.env,
        onSaved: () {},
      );
    }
    return Column(
      children: [
        if (!_truncated)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
            child: Align(
              alignment: Alignment.centerRight,
              child: FaButton(
                variant: FaButtonVariant.ghost,
                icon: Icons.edit_outlined,
                label: context.l10n.filePreviewEdit,
                onPressed: () => setState(() => _editing = true),
              ),
            ),
          ),
        Expanded(
          child: CodeViewer(
            content: _text!,
            language: detectLanguage(widget.name),
          ),
        ),
      ],
    );
  }
}

class _MissingFileMessage extends StatelessWidget {
  const _MissingFileMessage({required this.onRetry, this.onClose});

  final Future<void> Function() onRetry;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.find_in_page_outlined,
              size: 40,
              color: theme.disabledColor,
            ),
            const SizedBox(height: 12),
            Text(
              context.l10n.filePreviewNotFound,
              style: theme.textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FaButton(
                  key: const ValueKey('filePreviewMissingRetry'),
                  variant: FaButtonVariant.secondary,
                  icon: Icons.refresh,
                  label: context.l10n.filesRetryButton,
                  onPressed: onRetry,
                ),
                if (onClose != null)
                  FaButton(
                    key: const ValueKey('filePreviewMissingClose'),
                    variant: FaButtonVariant.ghost,
                    icon: Icons.arrow_back,
                    label: context.l10n.filesBackTooltip,
                    onPressed: onClose,
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _CenteredMessage extends StatelessWidget {
  const _CenteredMessage({
    required this.icon,
    required this.title,
    this.detail,
    this.iconColor,
  });

  final IconData icon;
  final String title;
  final String? detail;
  final Color? iconColor;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: iconColor ?? theme.disabledColor),
            const SizedBox(height: 12),
            Text(
              title,
              style: theme.textTheme.titleSmall,
              textAlign: TextAlign.center,
            ),
            if (detail != null) ...[
              const SizedBox(height: 4),
              Text(
                detail!,
                style: theme.textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Speak action shared by the inline Files chrome and routed preview app
/// bar (next to Delete). Reads the text file, strips Markdown frontmatter /
/// syntax, and narrates it through the host's TTS callback; hidden for
/// non-text files and when no TTS backend is wired.
final class FilePreviewSpeakAction extends StatefulWidget {
  const FilePreviewSpeakAction({
    super.key,
    required this.env,
    required this.path,
    required this.name,
    required this.speak,
  });

  final ExecutionEnv env;
  final String path;
  final String name;
  final FileSpeechAction? speak;

  @override
  State<FilePreviewSpeakAction> createState() => _FilePreviewSpeakActionState();
}

final class _FilePreviewSpeakActionState extends State<FilePreviewSpeakAction> {
  bool _busy = false;

  Future<void> _speak() async {
    final speak = widget.speak;
    if (speak == null || _busy) return;
    setState(() => _busy = true);
    try {
      final read = await widget.env.readTextFile(widget.path);
      final content = read.valueOrNull;
      if (content == null) {
        throw StateError(read.errorOrNull?.message ?? 'unreadable file');
      }
      final text = speakableFileText(widget.name, content);
      if (text.isEmpty) return;
      await speak(text, owner: this);
    } on Object catch (error) {
      if (mounted) {
        final strings = FaChatStrings.of(context);
        final message = error is StateError ? error.message : error.toString();
        showFahErrorSnack(context, strings.chatSpeakMessageFailed(message));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopSpeech() async {
    try {
      await FaChatHost.stopSpeech();
    } on Object {
      // Stopping is best-effort; the playback layer resets its owner.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.speak == null || !isSpeakableTextFile(widget.name)) {
      return const SizedBox.shrink();
    }
    final strings = FaChatStrings.of(context);
    return ValueListenableBuilder<Object?>(
      valueListenable: FaSpeechPlayback.activeOwner,
      builder: (context, activeOwner, _) {
        final speaking = identical(activeOwner, this);
        return IconButton(
          key: const ValueKey('filePreviewSpeak'),
          tooltip: _busy
              ? strings.chatSpeakGenerating
              : speaking
              ? strings.chatStopSpeakingTooltip
              : strings.chatSpeakMessageTooltip,
          onPressed: _busy
              ? null
              : speaking
              ? _stopSpeech
              : _speak,
          icon: _busy
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(speaking ? Icons.pause_rounded : Icons.volume_up_outlined),
        );
      },
    );
  }
}

/// Download action shared by the inline Files chrome and routed preview app
/// bar: works for every file (including media above the preview size cap).
final class FilePreviewDownloadAction extends StatefulWidget {
  const FilePreviewDownloadAction({
    super.key,
    required this.env,
    required this.path,
    required this.name,
  });

  final ExecutionEnv env;
  final String path;
  final String name;

  @override
  State<FilePreviewDownloadAction> createState() =>
      _FilePreviewDownloadActionState();
}

final class _FilePreviewDownloadActionState
    extends State<FilePreviewDownloadAction> {
  bool _busy = false;

  Future<void> _download() async {
    if (_busy) return;
    final cannotRead = context.l10n.filePreviewCannotRead;
    setState(() => _busy = true);
    try {
      final result = await widget.env.readBinaryFile(widget.path);
      final bytes = result.valueOrNull;
      if (bytes == null) {
        throw StateError(result.errorOrNull?.message ?? cannotRead);
      }
      final saved = await saveDriveFile(widget.name, bytes);
      if (!saved && mounted) {
        showFahErrorSnack(
          context,
          context.l10n.filePreviewDownloadFailed(widget.name),
        );
      }
    } on Object catch (error) {
      if (mounted) {
        showFahErrorSnack(context, error.toString());
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      key: const ValueKey('filePreviewDownload'),
      tooltip: context.l10n.filePreviewDownload,
      onPressed: _busy ? null : _download,
      icon: _busy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.download_rounded),
    );
  }
}

/// Delete action shared by the inline Files chrome and routed preview app
/// bar. It deliberately removes through the preview's decorated [env], so a
/// Drive-backed delete enters the same outbox as every other env mutation.
final class FilePreviewDeleteAction extends StatefulWidget {
  const FilePreviewDeleteAction({
    super.key,
    required this.env,
    required this.path,
    required this.name,
    required this.onDeleted,
    required this.onStale,
  });

  final ExecutionEnv env;
  final String path;
  final String name;

  /// Closes the preview and reloads its owning Files listing.
  final Future<void> Function() onDeleted;

  /// Rebuilds the preview after a missing delete; its stat then renders the
  /// stale-file retry/close UI and invalidates the listing.
  final Future<void> Function() onStale;

  @override
  State<FilePreviewDeleteAction> createState() =>
      _FilePreviewDeleteActionState();
}

final class _FilePreviewDeleteActionState
    extends State<FilePreviewDeleteAction> {
  bool _deleting = false;

  Future<void> _confirmAndDelete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => PointerInterceptor(
        child: AlertDialog(
          title: Text(
            context.l10n.filePreviewDeleteConfirmation(widget.name),
          ),
          actions: [
            TextButton(
              key: const ValueKey('filePreviewDeleteCancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text(context.l10n.commonCancel),
            ),
            FilledButton(
              key: const ValueKey('filePreviewDeleteConfirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text(context.l10n.commonDelete),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      final result = await widget.env.remove(widget.path);
      if (!mounted) return;
      final error = result.errorOrNull;
      if (result.isOk) {
        await widget.onDeleted();
      } else if (error?.code == FileErrorCode.notFound) {
        await widget.onStale();
      } else if (mounted) {
        _showDeleteError(error?.message ?? context.l10n.filePreviewLoadError);
      }
    } on Object catch (error) {
      if (mounted) _showDeleteError(error.toString());
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  void _showDeleteError(String error) {
    showFahErrorSnack(
      context,
      context.l10n.filePreviewDeleteFailed(widget.name, error),
    );
  }

  @override
  Widget build(BuildContext context) {
    return IconButton(
      key: const ValueKey('filePreviewDelete'),
      tooltip: context.l10n.commonDelete,
      onPressed: _deleting ? null : _confirmAndDelete,
      icon: _deleting
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.delete_outline),
    );
  }
}

/// Full-screen wrapper around [FilePreviewView], pushed as a route on narrow
/// layouts.
///
/// When [fsRevision] is provided, the preview reloads itself whenever the
/// revision changes (the agent may have mutated the viewed file) — the new
/// [ValueKey] forces a fresh [FilePreviewView] that re-reads the file.
class FilePreviewScreen extends StatefulWidget {
  const FilePreviewScreen({
    super.key,
    required this.env,
    required this.path,
    required this.name,
    this.htmlPreviewBuilder,
    this.fsRevision,
    this.audioControllerFactory,
    this.videoControllerFactory,
    this.onChanged,
    this.speak,
  });

  /// The environment to read the file from.
  final ExecutionEnv env;

  /// Path of the file in [env]'s namespace.
  final String path;

  /// Display name (basename) of the file.
  final String name;

  /// Override for the HTML rendering surface; tests inject a fake because
  /// the webview plugin has no platform implementation on the host.
  final HtmlPreviewBuilder? htmlPreviewBuilder;

  /// Agent filesystem revision (see `AgentService.fsRevision`); bumps
  /// reload the viewed file. `null` disables auto-reload.
  final ValueListenable<int>? fsRevision;

  /// Playback engine overrides for the audio/video previews (see
  /// [FilePreviewView]); tests inject fakes.
  final SandboxAudioControllerFactory? audioControllerFactory;
  final SandboxVideoControllerFactory? videoControllerFactory;

  /// Reloads the Files listing behind this route after deletion/staleness.
  final Future<void> Function()? onChanged;

  /// Optional TTS narrator for text files (see [FilePreviewSpeakAction]).
  final FileSpeechAction? speak;

  @override
  State<FilePreviewScreen> createState() => _FilePreviewScreenState();
}

final class _FilePreviewScreenState extends State<FilePreviewScreen> {
  int _previewRevision = 0;

  Future<void> _handleDeleted() async {
    Navigator.of(context).pop();
    await widget.onChanged?.call();
  }

  Future<void> _handleStaleDelete() async {
    setState(() => _previewRevision++);
  }

  void _close() {
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: faAppBar(
        context: context,
        title: Text(widget.name, overflow: TextOverflow.ellipsis),
        actions: [
          FilePreviewDownloadAction(
            env: widget.env,
            path: widget.path,
            name: widget.name,
          ),
          FilePreviewSpeakAction(
            env: widget.env,
            path: widget.path,
            name: widget.name,
            speak: widget.speak,
          ),
          FilePreviewDeleteAction(
            env: widget.env,
            path: widget.path,
            name: widget.name,
            onDeleted: _handleDeleted,
            onStale: _handleStaleDelete,
          ),
        ],
      ),
      body: SafeArea(
        child: widget.fsRevision == null
            ? _preview(0)
            : ValueListenableBuilder<int>(
                valueListenable: widget.fsRevision!,
                builder: (context, revision, _) => _preview(revision),
              ),
      ),
    );
  }

  Widget _preview(int revision) {
    return FilePreviewView(
      key: ValueKey('${widget.path}#$revision#$_previewRevision'),
      env: widget.env,
      path: widget.path,
      name: widget.name,
      htmlPreviewBuilder: widget.htmlPreviewBuilder,
      audioControllerFactory: widget.audioControllerFactory,
      videoControllerFactory: widget.videoControllerFactory,
      onClose: _close,
      onStale: widget.onChanged,
    );
  }
}

/// Compact metadata card for a Markdown file's YAML frontmatter.
class _FrontmatterCard extends StatelessWidget {
  const _FrontmatterCard({required this.fields});

  final Map<String, Object?> fields;

  static const _preferredKeys = ['type', 'area', 'author', 'date'];
  static const _hiddenKeys = {
    'title',
    'tags',
    'topics',
    'rev',
    'id',
    'source',
    'accessCount',
    'importance',
  };

  static String _text(Object? value) {
    if (value is List) return value.join(', ');
    return value?.toString() ?? '';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final title = fields['title'];
    final tags = fields['tags'];
    final tagList = <String>[
      if (tags is List)
        for (final tag in tags)
          if (tag.toString().trim().isNotEmpty) tag.toString().trim(),
    ];
    final meta = <(String, String)>[
      for (final key in _preferredKeys)
        if (fields[key] != null && _text(fields[key]).trim().isNotEmpty)
          (key, _text(fields[key]).trim()),
      for (final entry in fields.entries)
        if (!_hiddenKeys.contains(entry.key) &&
            entry.value != null &&
            _text(entry.value).trim().isNotEmpty)
          (entry.key, _text(entry.value).trim()),
    ];
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (title is String && title.trim().isNotEmpty) ...[
            Text(
              title.trim(),
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
                height: 1.25,
              ),
            ),
            if (meta.isNotEmpty || tagList.isNotEmpty)
              const SizedBox(height: 8),
          ],
          if (meta.isNotEmpty)
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final (key, value) in meta)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: 0.7,
                      ),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '$key: $value',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
              ],
            ),
          if (tagList.isNotEmpty) ...[
            if (meta.isNotEmpty) const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final tag in tagList)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      tag.startsWith('#') ? tag : '#$tag',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
