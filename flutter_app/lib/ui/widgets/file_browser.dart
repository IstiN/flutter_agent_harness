import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/ui/widgets/drive_panel.dart' show DriveQuotaBar;
import 'package:fa/ui/widgets/file_preview.dart';
import 'package:fa/ui/widgets/messenger_section_header.dart'
    show MessengerGlassUnderlay;
import 'package:fa/ui/widgets/session_search_field.dart'
    show SessionSearchField;
import 'package:fa/services/speech_service.dart';
import 'package:fa/services/cloud/drive_sync_controller.dart';
import 'package:fa/services/icloud_sync_service.dart';
import 'package:fa/services/project_folder_channel.dart';
import 'package:fa/services/project_mount_env.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/upload.dart';
import 'package:fa/services/upload_picker_stub.dart'
    if (dart.library.io) 'package:fa/services/upload_picker_io.dart'
    if (dart.library.html) 'package:fa/services/upload_picker_web.dart';
import 'package:fa_ui/fa_ui.dart' hide formatFileSize;

typedef IntListPair = (int, List<String>);

/// The drive-sync status badge: glyph + color role. Named fields by gate
/// fiat — the quality gates reject positional record shapes and inline
/// record types in signatures.
typedef DriveStatusBadge = ({IconData icon, Color Function(FahColors) color});

/// The default [ProjectFolderOps] per platform: security-scoped bookmarks
/// on macOS/iOS, the plain file selector on Windows/Linux, else null.
ProjectFolderOps? _defaultProjectFolderOps() => defaultProjectFolderOps();

/// Width of the file browser panel (right side panel on wide layouts, end
/// drawer on narrow ones).
const double kFileBrowserPanelWidth = 300;
const double _kDriveQuotaBarHeight = 36;

/// File browser over the agent's [ExecutionEnv].
///
/// Folders navigate (breadcrumb + up), files open a preview — inline in the
/// panel when [inlinePreview] is true (wide layouts), or as a pushed
/// [FilePreviewScreen] route otherwise (narrow layouts).
///
/// The header offers an upload button (when an [UploadPicker] is available,
/// i.e. on web or when one is injected) that writes picked files into the
/// currently viewed folder, so they land in the same sandbox filesystem the
/// agent's tools see.
///
/// When [fsRevision] is provided (see `AgentService.fsRevision`), every
/// bump refreshes the current directory listing and reloads the open
/// preview — that is how the browser learns the agent changed files,
/// without polling.
///
/// Typed against the [ExecutionEnv] abstraction only, so a cloud-backed env
/// can drop in later without UI changes. Navigation uses paths relative to
/// the env's working directory (never [FileInfo.path]): relative paths
/// resolve against the sandbox root on every backend, whereas returned
/// absolute paths are not portable across envs (e.g. the mobile sandbox maps
/// `/`-rooted paths onto a host directory).
/// gh-2618 review (CRAP descent): one entry per [DriveSyncStatus] — the
/// label builders were a 10-arm switch (CC 11, CRAP 12.56 > 12.0); as
/// data they cost CC 1.
final _driveStatusLabel = <DriveSyncStatus, String Function(AppLocalizations)>{
  DriveSyncStatus.localOnly: (l10n) => l10n.driveStatusLocalOnly,
  DriveSyncStatus.syncing: (l10n) => l10n.driveStatusSyncing,
  DriveSyncStatus.synced: (l10n) => l10n.driveStatusSynced,
  DriveSyncStatus.cloudOnly: (l10n) => l10n.driveStatusCloudOnly,
  DriveSyncStatus.tooLargeForDrive: (l10n) => l10n.driveStatusTooLarge,
  DriveSyncStatus.conflict: (l10n) => l10n.driveStatusConflict,
  DriveSyncStatus.planInactive: (l10n) => l10n.driveStatusPlanInactive,
  DriveSyncStatus.quotaExceeded: (l10n) => l10n.driveStatusQuotaExceeded,
  DriveSyncStatus.providerReauthRequired: (l10n) =>
      l10n.driveStatusReauthRequired,
  DriveSyncStatus.permanentError: (l10n) => l10n.driveStatusPermanentError,
};

/// The drive mount's own root path (`/drive`): the backing directory for the
/// synced mount, which the browser must not present as a user folder. The
/// mount already shows its content under the original names.
@visibleForTesting
bool isDriveMountRoot(DrivePath? drivePath) =>
    drivePath?.absolute == '/drive' || drivePath?.absolute == 'drive';

class FileBrowser extends StatefulWidget {
  const FileBrowser({
    super.key,
    required this.env,
    this.initialPath,
    this.sessionFolder,
    this.inlinePreview = true,
    this.uploadPicker,
    this.iCloudSyncService,
    this.driveSyncController,
    this.drivePathMapper,
    this.maxUploadBatchBytes = kMaxUploadBatchBytes,
    this.fsRevision,
    this.htmlPreviewBuilder,
    this.speak,
    this.projectFolderOps,
    this.onProjectMountChanged,
    this.recentFolders,
    this.onOpenRecentFolder,
    this.showHeader = true,
    this.topCenterline = false,
    this.filterController,
    this.onClose,
    this.surfaceBorder,
    this.headerKey,
    this.searchKey,
    this.closeKey,
  });

  /// The environment whose filesystem is browsed — the same instance the
  /// agent's tools use (see `AgentService.env`).
  final ExecutionEnv env;

  /// Folder the listing opens in — the session's working directory (the
  /// host passes `service.currentSessionCwd`). Absolute paths are used
  /// as-is and rebased onto the env cwd when they live under it; relative
  /// paths resolve against the env cwd (`FileSystem.cwd`). Null (or
  /// empty) keeps today's behavior — the listing starts at the env cwd.
  final String? initialPath;

  /// The active session's own folder (`service.currentSessionCwd`),
  /// kept separately from [initialPath]: when this folder is NOT one of
  /// the env's visible roots ([visibleFolderRoot] null — a host path the
  /// sandbox/mount cannot open), the browser shows the session-folder
  /// access gate instead of silently listing the mount root. Null (a
  /// personal session) never gates.
  final String? sessionFolder;

  /// Whether file previews render inside the panel (true) or push a
  /// full-screen route (false).
  final bool inlinePreview;

  /// File chooser behind the upload button. Defaults to the platform picker
  /// (`null` off the web → the button is hidden); tests inject a fake.
  final UploadPicker? uploadPicker;

  /// iCloud sync backend behind the header's sync button. Defaults to the
  /// platform service (`null` off macOS/iOS → the button is hidden); tests
  /// inject a fake (same pattern as [uploadPicker]).
  final ICloudSyncService? iCloudSyncService;

  /// Optional product cloud state; null preserves stock local-only Files.
  final DriveSyncController? driveSyncController;

  /// Maps an env path onto its drive-contract path (gh-2631): the host
  /// owns the sandbox→drive mapping (the wiring mounts `sandboxRoot: '/'`,
  /// so `/x` → `/drive/x`). Null (stock) renders no per-file badges.
  final DrivePath? Function(String envPath)? drivePathMapper;

  /// gh-2618 review (CRAP descent, `_connectionDisplayName` pattern): the
  /// 10-arm switch collapsed into a status → label data table — the
  /// method's cyclomatic complexity drops 11 → 1, under the 12.0 ratchet.
  static String driveStatusLabel(
    DriveSyncStatus status,
    AppLocalizations l10n,
  ) => _driveStatusLabel[status]!(l10n);

  /// Total-byte cap for one upload batch; oversized batches are refused
  /// with a message before anything is written.
  final int maxUploadBatchBytes;

  /// Agent filesystem revision: every bump reloads the listing and the open
  /// preview. `null` disables auto-refresh (manual refresh still works).
  final ValueListenable<int>? fsRevision;

  /// Override for the HTML rendering surface; tests inject a fake because
  /// the webview plugin has no platform implementation on the host.
  final HtmlPreviewBuilder? htmlPreviewBuilder;

  /// Optional TTS narrator for text-file previews (speak action next to
  /// delete). Null hides the speak action.
  final FileSpeechAction? speak;

  /// Native project-folder operations behind the open-folder control
  /// (macOS sandbox flow); defaults to the channel ops when supported.
  /// Tests inject a fake.
  final ProjectFolderOps? projectFolderOps;

  /// Fired after the project-folder mount changes (mount/unmount), so the
  /// host can recompose the agent's system prompt.
  final void Function()? onProjectMountChanged;

  /// Most-recent-first chat folders rendered as quick-jump chips under the
  /// header (owner call: replaces the Mount button flow). Null/empty keeps
  /// the legacy mounted-identity chip.
  final List<String>? recentFolders;

  /// Opens a recent folder from its chip (the host swaps the Files root).
  final ValueChanged<String>? onOpenRecentFolder;

  /// Biases the band's circles onto the host header's shared action
  /// centerline (the docked Files surface sits beside the chat header's
  /// collapse toggle). Standalone hosts keep the symmetric centering.
  final bool topCenterline;

  /// Whether the browser paints its own header row. Host surfaces that
  /// already provide the chrome band (the presented Files card) turn it
  /// off — the path bar, hairline and listing stay. Default keeps the
  /// full self-contained chrome.
  final bool showHeader;

  /// Live name filter driven by a host-owned search field (the presented
  /// Files card's capsule). Null keeps the listing unfiltered.
  final TextEditingController? filterController;

  /// Closes the Files surface: rendered as the band's trailing circle
  /// (the presented pane and pushed routes pop through it). Null hides
  /// the circle — hosts that toggle the surface themselves (the chat
  /// header's Files button) pass nothing.
  final VoidCallback? onClose;

  /// Whether the browser paints the legacy left hairline on its Material.
  /// Standalone surfaces keep it; hosts that embed the browser inside a
  /// card (the shared Files pane) turn it off — the card already draws
  /// its own edge.
  final bool? surfaceBorder;

  /// Key overrides for the shared band's slots. Defaults keep the
  /// browser's own lookup keys ([showHeader] standalone); the shared pane
  /// passes its golden-stable keys through.
  final Key? headerKey;
  final Key? searchKey;
  final Key? closeKey;

  @override
  State<FileBrowser> createState() => _FileBrowserState();
}

class _FileBrowserState extends State<FileBrowser> with WidgetsBindingObserver {
  /// Current directory as segments relative to the env root (`[]` = root).
  final List<String> _segments = [];

  /// The band's search capsule: the host-owned filter when provided, else
  /// an owned controller (disposed with the browser).
  final TextEditingController _ownedSearch = TextEditingController();
  late final TextEditingController _search =
      widget.filterController ?? _ownedSearch;
  final _searchFocus = FocusNode(debugLabel: 'file-browser-search');
  var _searchVisible = false;

  List<FileInfo>? _entries;
  String? _error;

  /// The mount env when the agent's env is one (desktop/macOS); null
  /// elsewhere (the open-folder control hides then). Looks through the
  /// [SecretsExecutionEnv] wrapper the agent service always puts around
  /// the shared env.
  ProjectMountEnv? get _mountEnv => resolveProjectMountEnv(widget.env);

  /// The active session's folder when Files CANNOT list it through the
  /// env's visible roots ([visibleFolderRoot] null): a host path outside
  /// the sandbox/mount roots. Files must not silently list a different
  /// folder (the active mount) in its place — it shows the access
  /// affordance instead ([_buildSessionFolderGate]). Null (no session
  /// folder, or one the env can already open) keeps today's listing.
  String? get _gatedSessionFolder {
    final folder = widget.sessionFolder?.trim();
    if (folder == null || folder.isEmpty) return null;
    final name = folder.split('/').where((s) => s.isNotEmpty).lastOrNull;
    if (name == null || name == '.' || name == '..') return null;
    return visibleFolderRoot(widget.env, folder) == null ? folder : null;
  }

  /// The gate's affordance action: the EXISTING security-scoped flow
  /// ([pickAndApplyProjectMount] — native picker → bookmark resolve →
  /// [ProjectMountStore] persist → mount switch → host notify). A grant
  /// of the session's folder switches the listing to it; a decline or
  /// failure keeps the affordance (no silent wrong listing).
  Future<void> _grantSessionFolder() async {
    final folder = widget.sessionFolder?.trim();
    await _pickProjectFolder(initialPath: folder);
    if (!mounted) return;
    if (_gatedSessionFolder != null) return; // decline / other folder picked
    // Granted: the mount IS the session's folder now — jump the listing
    // to the visible root the env can actually open (the resolved mount
    // path; a session folder must never fall back to the old segments).
    final visible = visibleFolderRoot(widget.env, folder);
    if (visible == null) return;
    setState(() {
      _segments
        ..clear()
        ..addAll(_initialSegments(visible));
      _preview = null;
    });
    await _load();
  }

  Future<void> _pickProjectFolder({String? initialPath}) async {
    final ops = widget.projectFolderOps ?? _defaultProjectFolderOps();
    final String? picked;
    try {
      picked = await pickAndApplyProjectMount(
        env: widget.env,
        ops: ops,
        initialPath: initialPath,
        onApplied: () => widget.onProjectMountChanged?.call(),
        onAccessDenied: () {
          if (mounted) {
            showFahErrorSnack(context, context.l10n.filesFolderAccessDenied);
          }
        },
      );
    } on Object catch (e) {
      if (mounted) {
        showFahErrorSnack(
          context,
          context.l10n.filesFolderPickerError(e.toString()),
        );
      }
      return;
    }
    if (picked == null) return;
    setState(() {});
    await _load();
  }

  bool _loading = true;

  /// Inline preview target, when [FileBrowser.inlinePreview] is on.
  ({String path, String name})? _preview;

  /// Counter folded into the inline preview's key: bumping it forces the
  /// preview to re-read its file (agent-side mutation hook).
  int _previewRevision = 0;

  /// Resolved picker: the injected one, else the platform default (`null`
  /// off the web, which hides the upload button).
  late final UploadPicker? _picker =
      widget.uploadPicker ?? createUploadPicker();

  /// iCloud sync backend behind the header's sync button; `null` off
  /// macOS/iOS (web/Android), which hides the button. Manual trigger only.
  late final ICloudSyncService? _iCloudSync =
      widget.iCloudSyncService ??
      (icloudSyncSupported ? createICloudSyncService(widget.env) : null);

  /// The sync button appears ONLY when the ubiquity container is actually
  /// configured (owner call: unconfigured iCloud must not show a button
  /// that can only fail with guidance).
  bool _iCloudAvailable = false;

  Future<void> _checkICloudAvailability() async {
    final service = _iCloudSync;
    if (service == null) return;
    final available = await service.isAvailable().catchError((_) => false);
    if (mounted && available != _iCloudAvailable) {
      setState(() => _iCloudAvailable = available);
    }
  }

  @override
  void initState() {
    super.initState();
    widget.fsRevision?.addListener(_onFsRevision);
    _driveContentVersion = widget.driveSyncController?.contentVersion ?? -1;
    widget.driveSyncController?.addListener(_onDriveSync);
    // gh-2631 R1 trigger arming: Files-visible starts the pull cadence
    // (open + every interval while visible) — the controller's contract.
    _armDriveSync(widget.driveSyncController);
    _search.addListener(_onFilterChanged);
    _searchFocus.addListener(_onSearchFocusChanged);
    _segments.addAll(_initialSegments(widget.initialPath));
    unawaited(_checkICloudAvailability());
    _load();
  }

  @override
  void didUpdateWidget(FileBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.driveSyncController != widget.driveSyncController) {
      oldWidget.driveSyncController?.removeListener(_onDriveSync);
      _driveContentVersion = widget.driveSyncController?.contentVersion ?? -1;
      widget.driveSyncController?.addListener(_onDriveSync);
      _armDriveSync(widget.driveSyncController);
    }
    if (oldWidget.fsRevision != widget.fsRevision) {
      oldWidget.fsRevision?.removeListener(_onFsRevision);
      widget.fsRevision?.addListener(_onFsRevision);
    }
    if (oldWidget.filterController != widget.filterController) {
      oldWidget.filterController?.removeListener(_onFilterChanged);
      _search.addListener(_onFilterChanged);
    }
    // The host swapped the session or its decorated env under an open
    // panel: drop every entry/preview from the old namespace, even when the
    // initialPath string is identical, then list through the new env.
    if (!identical(oldWidget.env, widget.env) ||
        oldWidget.initialPath != widget.initialPath) {
      _segments
        ..clear()
        ..addAll(_initialSegments(widget.initialPath));
      _preview = null;
      _entries = null;
      _load();
    }
  }

  @override
  void dispose() {
    _armDriveSync(null);
    widget.fsRevision?.removeListener(_onFsRevision);
    widget.driveSyncController?.removeListener(_onDriveSync);
    _search.removeListener(_onFilterChanged);
    _searchFocus.removeListener(_onSearchFocusChanged);
    if (widget.filterController == null) _ownedSearch.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  /// gh-2631 R1: the controller whose Files-visible cadence this surface
  /// currently arms (null = none). Re-arming stops the old cadence
  /// synchronously — a swapped controller must never leave its timer
  /// behind (widget-test pending-timer leak).
  DriveSyncController? _driveSyncArmed;
  var _driveContentVersion = -1;

  void _armDriveSync(DriveSyncController? next) {
    if (identical(_driveSyncArmed, next)) return;
    final old = _driveSyncArmed;
    if (old != null) {
      old.stopPullCadence();
      unawaited(old.notifyFilesVisible(false));
      WidgetsBinding.instance.removeObserver(this);
    }
    _driveSyncArmed = next;
    if (next != null) {
      WidgetsBinding.instance.addObserver(this);
      next.notifyFilesVisible(true);
    }
  }

  /// Host-side search capsule typed into — re-run the (cheap) name filter.
  void _onDriveSync() {
    // ChangeNotifier also fires for no-op periodic pulls and status-only
    // updates. Reload the listing ONLY for a real snapshot-content change;
    // otherwise the panel reloads (and loses its current folder) forever.
    final version = widget.driveSyncController?.contentVersion ?? -1;
    if (version == _driveContentVersion) return;
    _driveContentVersion = version;
    if (mounted) unawaited(_load());
  }

  /// gh-2631 R1 trigger: window focus pulls (the controller debounces by
  /// contract; the cadence timer arms only while Files is visible).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      widget.driveSyncController?.notifyFocus();
    }
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  void _onSearchFocusChanged() {
    if (mounted) setState(() {});
  }

  void _onSearchReveal() {
    setState(() => _searchVisible = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _onSearchClose() {
    _search.clear();
    _searchFocus.unfocus();
    setState(() => _searchVisible = false);
  }

  /// Agent-side filesystem change ("hook"): reload the listing and force
  /// the open preview to re-read its file. Conservative — a bump does not
  /// say which file changed (`bash` can touch anything), and one extra
  /// listDir/read is cheap.
  void _onFsRevision() {
    if (_preview != null) _previewRevision++;
    _load();
  }

  /// Path of the current directory in the env namespace. Relative to the
  /// env's working directory EXCEPT at a LIVE mounted root: there the
  /// browser's root IS the mount segment ([projectMountSegment]) — a bare
  /// '.' would resolve against the delegate's own cwd (the app container),
  /// listing the container instead of the mounted project folder ('Could
  /// not list folder' on the sandboxed desktop when the container has no
  /// such path). Mount machinery without a live mount keeps the env cwd:
  /// an unmounted host has no '/project' to open, and asking for the
  /// segment anyway reported 'Could not open folder' in place of the
  /// personal (container/sandbox) root listing.
  ///
  /// The segment prefix covers SUBDIRECTORY navigation and file opens
  /// too (gh-2131): segments are relative to [ExecutionEnv.cwd], which
  /// at a live mount is '/project' — forwarding them bare made the
  /// delegate resolve every entered folder and every opened file
  /// against the container cwd ("Could not open folder" /
  /// "Could not load file · No such file or directory"). A cwd override
  /// (a per-chat sandbox folder session with a mount below) keeps plain
  /// cwd-relative paths — its cwd is the override folder, not the mount.
  bool get _navigatesMountNamespace =>
      _mountEnv?.mountedRoot != null &&
      envCwdResolvesToMountSegment(widget.env);

  /// True when [_segments] name an ABSOLUTE filesystem path (direct-access
  /// hosts browsing outside the env cwd): [_envPath] must keep the leading
  /// slash, otherwise the segments are resolved against the env cwd and
  /// the listing fails (owner: kidstalk "Could not open folder").
  bool _segmentsAbsolute = false;

  /// The absolute path is Windows drive-rooted (`C:/…`): [_envPath] must
  /// NOT carry a leading slash (gh-2536: `/D:/git/fa` is not a valid
  /// Win32 path — Directory.list fails with OS error 123, surfaced as
  /// the raw "Directory listing failed" in the Files panel).
  bool _driveRooted = false;

  /// The absolute path is a Windows UNC share (`\\host\share\…`).
  bool _uncRooted = false;

  static final RegExp _driveSegment = RegExp(r'^[a-zA-Z]:$');
  static final RegExp _drivePath = RegExp(r'^[a-zA-Z]:[\\/]');

  /// Windows drive-rooted / UNC paths are absolute on their own — a POSIX
  /// leading-slash check never sees them (gh-2536).
  bool _isAbsoluteHostPath(String path) =>
      path.startsWith('/') ||
      path.startsWith(r'\\') ||
      _drivePath.hasMatch(path);

  bool _isDriveSegment(String segment) => _driveSegment.hasMatch(segment);

  String get _envPath {
    if (_segmentsAbsolute) {
      if (_segments.isEmpty) return _driveRooted ? '' : '/';
      final joined = _segments.join('/');
      if (_driveRooted) {
        // A bare drive root (`D:`) is not an absolute Win32 path: the
        // resolver regex `^[a-zA-Z]:[\\/]` requires a separator after the
        // colon, so `D:` was glued onto the cwd and Directory.list failed
        // with errno 123 — the bare-drive pick (gh-2536 round 2). Emit
        // the root form with a separator instead.
        if (_segments.length == 1) return '$joined/';
        return joined;
      }
      // UNC needs TWO runtime backslashes: `'\\\\'` in source. A single
      // leading backslash is current-drive-root-relative in Win32 — the
      // picked share never opens (gh-2536 round 3 review).
      if (_uncRooted) return '\\\\$joined';
      return '/$joined';
    }
    if (_segments.isEmpty) {
      return _navigatesMountNamespace ? projectMountSegment : '.';
    }
    final joined = _segments.join('/');
    return _navigatesMountNamespace ? '$projectMountSegment/$joined' : joined;
  }

  String _childPath(String name) {
    final joined = _segments.isEmpty ? name : '${_segments.join('/')}/$name';
    // Listing and file operations share the SAME namespace: direct-access
    // absolute segments must keep the leading slash for previews AND
    // uploads too, not just listDir (review: absolute-path sibling drift).
    if (_segmentsAbsolute) {
      if (_driveRooted) return joined;
      // Two runtime backslashes for UNC — see _envPath (gh-2536 round 3).
      if (_uncRooted) return '\\\\$joined';
      return '/$joined';
    }
    // The mount namespace prefix covers EVERY depth (gh-2131 round 3):
    // a subfolder's child path ('src/nested.txt') resolved against the
    // container cwd exactly like the root-level open did — subfolder
    // file opens failed and subfolder uploads silently landed in the
    // container instead of the mount.
    return _navigatesMountNamespace ? '$projectMountSegment/$joined' : joined;
  }

  List<String> _segmentsOf(String path) => [
    for (final segment in path.split(RegExp(r'[\\/]')))
      if (segment.isNotEmpty && segment != '.') segment,
  ];

  List<String> _resolveSegments(String target) {
    final resolved = <String>[];
    for (final segment in _segmentsOf(target)) {
      if (segment == '..') {
        if (resolved.isNotEmpty) resolved.removeLast();
        continue;
      }
      resolved.add(segment);
    }
    return resolved;
  }

  List<String> _initialSegments(String? path) {
    var target = path?.trim() ?? '';
    if (target.isEmpty || target == '.') {
      _segmentsAbsolute = false;
      _driveRooted = false;
      _uncRooted = false;
      return const [];
    }
    final cwd = widget.env.cwd;
    // Windows drive-rooted and UNC paths are absolute on their own
    // (gh-2536): prefixing them with the env cwd glued `C:\…` paths into
    // `cwd/D:\…` monsters and the POSIX absolute branch produced
    // `/D:\…` — both fail Directory.list with OS error 123 ("Directory
    // listing failed"). Detect them BEFORE the cwd prefix.
    final targetAbsolute = _isAbsoluteHostPath(target);
    final driveRooted = _drivePath.hasMatch(target);
    final uncRooted = !driveRooted && target.startsWith(r'\\');
    if (!targetAbsolute) {
      target = cwd.endsWith('/') ? '$cwd$target' : '$cwd/$target';
    }
    // Resolve `..` on the absolute target (the cwd keeps `..` inside it —
    // the browser never escapes its root namespace).
    final resolved = _resolveSegments(target);
    final cwdSegments = _segmentsOf(cwd);
    final underCwd =
        resolved.length >= cwdSegments.length &&
        _segmentsStartWith(resolved, cwdSegments);
    if (underCwd) {
      _segmentsAbsolute = false;
      _driveRooted = false;
      _uncRooted = false;
      return resolved.sublist(cwdSegments.length);
    }
    // The mount namespace: a host absolute path under the mounted root
    // lives INSIDE the mount at [projectMountSegment] — rebase onto the
    // mount root so the listing goes through the env's host mapping.
    // Without this, a mounted session's host path (the
    // [visibleFolderRoot] initialPath, or the grant flow's jump) leaks
    // raw host segments into listDir and the panel reports 'Could not
    // list folder' on the sandboxed desktop (delegate cwd is the app
    // container, so 'Users/…' resolves nowhere).
    final mountRoot = _mountEnv?.mountedRoot;
    if (mountRoot != null) {
      final mountSegments = _segmentsOf(mountRoot);
      if (resolved.length >= mountSegments.length &&
          _segmentsStartWith(resolved, mountSegments)) {
        _segmentsAbsolute = false;
        _driveRooted = false;
        _uncRooted = false;
        return resolved.sublist(mountSegments.length);
      }
    }
    _segmentsAbsolute = true;
    _driveRooted = driveRooted;
    _uncRooted = uncRooted;
    return resolved;
  }

  /// Whether [path] starts with exactly the [prefix] segments. Windows
  /// paths compare case-insensitively (NTFS is case-insensitive; the
  /// user picks `D:\` and the stored root may say `d:\` — gh-2536).
  bool _segmentsStartWith(List<String> path, List<String> prefix) {
    final ci = prefix.isNotEmpty && _isDriveSegment(prefix.first);
    for (var i = 0; i < prefix.length; i++) {
      if (ci) {
        if (path[i].toLowerCase() != prefix[i].toLowerCase()) return false;
      } else if (path[i] != prefix[i]) {
        return false;
      }
    }
    return true;
  }

  int _loadGeneration = 0;

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await widget.env.listDir(_envPath);
      if (!mounted || generation != _loadGeneration) return;
      final entries = result.valueOrNull;
      if (entries == null) {
        setState(() {
          _entries = null;
          _loading = false;
          _error =
              result.errorOrNull?.message ?? context.l10n.filesListFolderError;
        });
        return;
      }
      int byName(FileInfo a, FileInfo b) =>
          a.name.toLowerCase().compareTo(b.name.toLowerCase());
      // `drive` is the cloud mount's BACKING directory: the mount already
      // presents its content under the original names, so the raw entry
      // read as a stray second folder (owner report — «папка drive… не
      // понятно зачем»). Identified by its MAPPED path (the mount root
      // itself), not by name and not by `_envPath` — the first version
      // compared `_envPath` to '/' and never matched the root the panel
      // actually lists, so the folder kept showing up.
      // At the panel's own root (`_segments` is the navigation state, so
      // this needs no path-string guessing) the mount's backing folder is
      // hidden by name — the mapper-based check alone kept missing it.
      final atPanelRoot = _segments.isEmpty;
      final mapper = widget.drivePathMapper;
      final visible = entries
          .where(
            (e) =>
                !(e.kind == FileKind.directory &&
                    e.name == 'drive' &&
                    (atPanelRoot ||
                        mapper == null ||
                        isDriveMountRoot(mapper(_childPath(e.name))))),
          )
          .toList();
      final dirs = visible.where((e) => e.kind == FileKind.directory).toList()
        ..sort(byName);
      final files = visible.where((e) => e.kind != FileKind.directory).toList()
        ..sort(byName);
      setState(() {
        _entries = [...dirs, ...files];
        _loading = false;
      });
    } on Object catch (e) {
      // Defensive: FileSystem operations are contract-bound to return Err
      // instead of throwing; keep the UI alive if a backend misbehaves.
      if (!mounted || generation != _loadGeneration) return;
      setState(() {
        _entries = null;
        _loading = false;
        _error = e.toString();
      });
    }
  }

  void _enterDir(FileInfo info) {
    setState(() {
      _segments.add(info.name);
      _preview = null;
    });
    _load();
  }

  void _goUp() {
    if (_segments.isEmpty) return;
    // The drive segment IS the namespace root: popping past it strands
    // the panel between namespaces — _envPath returns '' and the
    // resolver silently re-roots onto the env cwd under a stale
    // breadcrumb. POSIX is immune: at '/' the list is already empty
    // (gh-2536 round 2).
    if (_driveRooted && _segments.length <= 1) return;
    // UNC namespace root is the SHARE: segments [host, share]. Popping
    // below it re-roots the panel onto the current drive (or cwd) —
    // same stranded-namespace defect class (gh-2536 round 3 review).
    if (_uncRooted && _segments.length <= 2) return;
    setState(() {
      _segments.removeLast();
      _preview = null;
    });
    _load();
  }

  /// Jumps to the breadcrumb at [index] (-1 = root).
  void _jumpTo(int index) {
    // For drive-rooted paths the drive segment is the root: index -1
    // would clear it and strand the panel in the inter-namespace ''.
    if (_driveRooted && index < 0) index = 0;
    // UNC: segments [0]=host and [1]=share form the namespace root —
    // clamp to the LAST root segment's index (keep [0..1]); index 2
    // landed one level deeper than the tapped share crumb (round 4).
    if (_uncRooted && index < 1) index = 1;
    setState(() {
      _segments.removeRange(index + 1, _segments.length);
      _preview = null;
    });
    _load();
  }

  void _openFile(FileInfo info) {
    final path = _childPath(info.name);
    if (widget.inlinePreview) {
      setState(() => _preview = (path: path, name: info.name));
    } else {
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => FilePreviewScreen(
            env: widget.env,
            path: path,
            name: info.name,
            htmlPreviewBuilder: widget.htmlPreviewBuilder,
            fsRevision: widget.fsRevision,
            speak: widget.speak,
            onChanged: _load,
          ),
        ),
      );
    }
  }

  Future<void> _inlinePreviewDeleted() async {
    if (!mounted) return;
    setState(() => _preview = null);
    await _load();
  }

  Future<void> _inlinePreviewDeleteStale() async {
    if (!mounted || _preview == null) return;
    setState(() => _previewRevision++);
  }

  void _closeInlinePreview() {
    setState(() => _preview = null);
  }

  void _showSnack(String message, {bool error = false}) {
    error
        ? showFahErrorSnack(
            context,
            message,
            duration: const Duration(seconds: 3),
            hideCurrent: true,
          )
        : showFahSnack(context, message, duration: const Duration(seconds: 3));
  }

  /// Runs one iCloud merge of the sandbox sessions/apps trees and reports
  /// the outcome as a snackbar (synced counts, or the unavailable guidance
  /// when the ubiquity container is missing).
  Future<void> _syncICloud() async {
    final service = _iCloudSync;
    if (service == null) return;
    await _runSync(service);
  }

  /// Guarded sync body: availability check, one merge, then the outcome
  /// snackbar + reload (extracted so [_syncICloud] stays a thin guard).
  Future<void> _runSync(ICloudSyncService service) async {
    if (!await service.isAvailable()) {
      if (mounted) _showSyncUnavailable();
      return;
    }
    try {
      final report = await service.syncNow();
      if (!mounted) return;
      _showSyncDone(report);
      await _load();
    } on Object catch (e) {
      if (mounted) _showSyncFailed(e);
    }
  }

  void _showSyncUnavailable() =>
      _showSnack(context.l10n.filesICloudSyncUnavailable, error: true);

  void _showSyncDone(ICloudSyncReport report) => _showSnack(
    context.l10n.filesICloudSyncDone(
      report.filesCopied,
      formatFileSize(report.bytesCopied),
      formatICloudSyncTimestamp(report.syncedAt),
    ),
  );

  void _showSyncFailed(Object e) =>
      _showSnack(context.l10n.filesICloudSyncFailed(e.toString()), error: true);

  /// Picks files and writes them into the currently viewed folder of the
  /// sandbox filesystem, so the agent can work with them right away.
  Future<void> _upload() async {
    final picker = _picker;
    if (picker == null) return;
    final picked = await _pickUploadFiles(picker);
    if (picked == null || picked.isEmpty || !mounted) return;
    final sizeError = uploadBatchSizeError(
      picked,
      maxBytes: widget.maxUploadBatchBytes,
      message: (total, max) => context.l10n.uploadTooLarge(max, total),
    );
    if (sizeError != null) {
      _showSnack(sizeError, error: true);
      return;
    }
    await _writeUploadedFiles(picked);
  }

  /// The picked files; null when the picker failed (error snack shown).
  Future<List<UploadFile>?> _pickUploadFiles(UploadPicker picker) async {
    final List<UploadFile> picked;
    try {
      picked = await picker.pick();
    } on Object catch (e) {
      if (mounted) {
        _showSnack(context.l10n.filesUploadFailed(e.toString()), error: true);
      }
      return null;
    }
    return picked;
  }

  Future<void> _writeUploadedFiles(List<UploadFile> picked) async {
    final (written, failed) = await _writeUploadBatch(picked);
    if (!mounted) return;
    if (written > 0) await _load();
    if (!mounted) return;
    _showUploadSummary(written, failed);
  }

  Future<IntListPair> _writeUploadBatch(List<UploadFile> picked) async {
    var written = 0;
    final failed = <String>[];
    final emptyName = context.l10n.filesEmptyFileName;
    for (final file in picked) {
      final name = sanitizeUploadName(file.name);
      if (name.isEmpty) {
        failed.add(file.name.isEmpty ? emptyName : file.name);
        continue;
      }
      final result = await widget.env.writeBinaryFile(
        _childPath(name),
        file.bytes,
      );
      if (result.isOk) {
        written++;
      } else {
        failed.add(name);
      }
    }
    return (written, failed);
  }

  /// Failures stay visible: which files, not just how many.
  void _showUploadSummary(int written, List<String> failed) {
    final failures = failed.isNotEmpty
        ? context.l10n.filesUploadFailures(
            failed.length.toString(),
            failed.join(', '),
          )
        : '';
    _showSnack(context.l10n.filesUploadSummary(failures, written));
  }

  IconData _iconFor(FileInfo info) {
    if (info.kind == FileKind.directory) return Icons.folder_outlined;
    return switch (fileExtension(info.name)) {
      '.png' || '.jpg' || '.jpeg' || '.gif' || '.webp' => Icons.image_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
  }

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    // Chrome stack heights are fixed (header 52, identity chip 32, path or
    // preview bar 44, hairline 1) so the body can pad its top and scroll
    // beneath the chrome band, like the chat list. The recent-folder chip
    // row occupies the SAME 32pt slot (owner layout fix: the path bar
    // overlapped "Folders" when recents rendered without a mount).
    final hasRecents =
        widget.recentFolders?.isNotEmpty == true &&
        widget.onOpenRecentFolder != null;
    final hasIdentity = hasRecents || _mountEnv?.mountedRoot != null;
    final driveController = widget.driveSyncController;
    final driveHeight = driveController == null
        ? 0.0
        : 28.0 + (driveController.quota == null ? 0.0 : _kDriveQuotaBarHeight);
    final chromeHeight =
        (widget.showHeader ? 52.0 : 0.0) +
        (hasIdentity ? 32.0 : 0.0) +
        driveHeight +
        44.0 +
        1.0;
    return Material(
      key: const ValueKey('fileBrowserPanel'),
      // The docked glass card owns the backdrop. An opaque Material here
      // hid it everywhere except the circular buttons themselves.
      color:
          tokens.direction == FaVisualDirection.glass &&
              widget.surfaceBorder == false
          ? Colors.transparent
          : colors.panel,
      shape: (widget.surfaceBorder ?? widget.showHeader)
          ? Border(left: BorderSide(color: colors.border, width: .5))
          : null,
      child: Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          Positioned.fill(child: _buildBody(context, chromeHeight)),
          if (tokens.direction == FaVisualDirection.glass)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: chromeHeight + 6,
              child: const MessengerGlassUnderlay(
                underlayKey: ValueKey('fileBrowserChromeUnderlay'),
              ),
            ),
          Positioned(top: 0, left: 0, right: 0, child: _buildChrome(context)),
        ],
      ),
    );
  }

  /// The chrome band: header, mounted identity, path bar (or the inline
  /// preview's back bar) and the closing hairline. In the glass direction
  /// the band's background IS glass — a graduated `ProgressiveBlur` under
  /// the controls, so rows scrolling up dissolve behind the chrome itself
  /// (same pattern as the chat list). Opaque directions keep the flat
  /// panel color.
  Widget _buildChrome(BuildContext context) {
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    final chrome = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ?_headerRow(context),
        ?_buildRecentFolders(context),
        if (widget.driveSyncController case final controller?)
          _buildDriveSyncStatus(controller),
        _preview != null ? _buildPreviewBar(context) : _buildPathBar(context),
        Divider(height: 1, color: colors.border.withValues(alpha: .55)),
      ],
    );
    if (tokens.direction != FaVisualDirection.glass) {
      return ColoredBox(color: colors.panel, child: chrome);
    }
    return chrome;
  }

  /// One circular icon action in the panel chrome (path bar up button,
  /// preview back button): the same [FilesCircleAction] chrome the band
  /// actions use, so every icon button in the Files panel reads as one
  /// family instead of a mix of ad-hoc circles.
  Widget _chromeIconButton({
    required IconData icon,
    required String tooltip,
    VoidCallback? onPressed,
  }) => FilesCircleAction(icon: icon, tooltip: tooltip, onPressed: onPressed);

  /// The panel's own header row — [FileBrowser.showHeader] off hides it
  /// entirely (the host band replaces it). On it renders the ONE shared
  /// [FilesChrome] band, so every Files surface reads alike.
  Widget? _headerRow(BuildContext context) =>
      widget.showHeader ? _buildHeader(context) : null;

  Widget _buildHeader(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    final compact =
        faWindowClassForWidth(MediaQuery.sizeOf(context).width) ==
        FaWindowClass.small;
    final searchShown =
        !compact ||
        _searchVisible ||
        _search.text.trim().isNotEmpty ||
        _searchFocus.hasFocus;
    final actions = <FaHeaderAction>[
      FaHeaderAction(
        key: const ValueKey('fileBrowserRefresh'),
        icon: Icons.refresh,
        label: context.l10n.filesRefreshTooltip,
        onPressed: _load,
      ),
      if (_picker != null)
        FaHeaderAction(
          key: const ValueKey('fileBrowserUpload'),
          icon: Icons.upload_file_outlined,
          label: context.l10n.filesUploadTooltip,
          onPressed: _upload,
        ),
      if (_iCloudSync != null && _iCloudAvailable)
        FaHeaderAction(
          key: const ValueKey('fileBrowserICloudSync'),
          icon: Icons.cloud_sync_outlined,
          label: context.l10n.filesICloudSyncTooltip,
          onPressed: _syncICloud,
        ),
      // Mount button removed (owner call): recent-folder chips own
      // folder switching now.
    ];
    return FilesChrome(
      key: widget.headerKey ?? const ValueKey('fileBrowserHeader'),
      searchController: _search,
      searchFocusNode: _searchFocus,
      searchCollapsed: !searchShown,
      onSearchReveal: compact && !searchShown ? _onSearchReveal : null,
      onSearchClose: compact && searchShown ? _onSearchClose : null,
      actions: actions,
      menuColor: tokens.surface2,
      onClose: widget.onClose,
      closeKey: widget.closeKey,
      searchKey: widget.searchKey,
      topCenterline: widget.topCenterline,
    );
  }

  Widget _buildDriveSyncStatus(DriveSyncController controller) {
    final state = controller.overallState;
    final colors = FahColors.of(context);
    // gh-2631 R3/AC6: error bands name the provider detail. Auto policy
    // reports its merged/backup outcome here and never shows version choices.
    final detail =
        _driveBandDetail(state) ?? (controller.retrying ? 'retrying' : null);
    final displayStatus =
        controller.engine.autoResolve &&
            state.status == DriveSyncStatus.conflict
        ? DriveSyncStatus.syncing
        : state.status;
    final statusRow = SizedBox(
      height: 28,
      child: InkWell(
        onTap: () => unawaited(_syncDrive(controller)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              FaIcon(
                _driveStatusIcon(displayStatus),
                size: 15,
                color: colors.text.withValues(alpha: .65),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  controller.signedOut
                      ? context.l10n.driveOfflineBanner
                      : _driveStatusText(displayStatus),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: colors.text.withValues(alpha: .65),
                  ),
                ),
              ),
              ?_buildDrivePendingCount(controller),
            ],
          ),
        ),
      ),
    );
    return SizedBox(
      key: const ValueKey('fileBrowserDriveSyncStatus'),
      height:
          _driveStatusHeight(detail: detail != null) +
          (controller.quota == null ? 0 : _kDriveQuotaBarHeight),
      child: Column(
        children: [
          statusRow,
          if (controller.quota case final quota?)
            DriveQuotaBar(
              quota: quota,
              colors: colors,
              padding: const EdgeInsets.fromLTRB(34, 0, 12, 6),
            ),
          if (detail != null)
            Padding(
              key: const ValueKey('fileBrowserDriveSyncDetail'),
              padding: const EdgeInsets.fromLTRB(34, 0, 12, 4),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: colors.text.withValues(alpha: .5),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static FaSemanticIcon _driveStatusIcon(DriveSyncStatus status) =>
      status == DriveSyncStatus.synced
      ? FaSemanticIcon.checkCircle
      : FaSemanticIcon.sync;

  static double _driveStatusHeight({bool detail = false}) => detail ? 50 : 28;

  /// The band's secondary line: the provider detail of the dominant error
  /// status (the quota limit, the stale-fence reason, the permanent
  /// failure). Null = no extra line (synced/syncing/localOnly/conflict).
  static String? _driveBandDetail(DriveSyncState state) {
    if (state.autoResolution != null) return state.autoResolution;
    if (state.providerDetails == null) return null;
    return switch (state.status) {
      DriveSyncStatus.quotaExceeded ||
      DriveSyncStatus.planInactive ||
      DriveSyncStatus.providerReauthRequired ||
      DriveSyncStatus.permanentError => state.providerDetails,
      _ => null,
    };
  }

  Widget? _buildDrivePendingCount(DriveSyncController controller) {
    if (controller.pendingCount == 0) return null;
    return Text(
      '${controller.pendingCount}',
      key: const ValueKey('fileBrowserDrivePending'),
      style: TextStyle(
        fontSize: 11,
        color: FahColors.of(context).text.withValues(alpha: .65),
      ),
    );
  }

  Future<void> _syncDrive(DriveSyncController controller) async {
    try {
      if (controller.engine.autoResolve || controller.firstConflict == null) {
        await controller.synchronize();
      }
      if (!mounted) return;
      final state = controller.overallState;
      _showSnack(state.providerDetails ?? _driveStatusText(state.status));
      await _load();
    } on Object catch (error) {
      if (mounted) _showSnack('$error', error: true);
    }
  }

  /// gh-2618 review (CRAP descent, `_connectionDisplayName` pattern): the
  /// 10-arm switch collapsed into a status → label data table — the
  /// method's cyclomatic complexity drops 11 → 1, under the 12.0 ratchet.
  String _driveStatusText(DriveSyncStatus status) =>
      FileBrowser.driveStatusLabel(status, context.l10n);

  /// Recent chat folders as quick-jump chips (owner call). Falls back to
  /// the legacy mounted-identity chip when the host supplies no recents.
  Widget? _buildRecentFolders(BuildContext context) {
    final recents = widget.recentFolders;
    final onOpen = widget.onOpenRecentFolder;
    if (recents == null || recents.isEmpty || onOpen == null) {
      return _buildMountIdentity(context);
    }
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    final current =
        widget.sessionFolder ?? _mountEnv?.mountedRoot ?? widget.env.cwd;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: SingleChildScrollView(
        key: const ValueKey('fileBrowserRecentFolders'),
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (final path in recents)
              Padding(
                padding: const EdgeInsetsDirectional.only(end: 6),
                child: _recentChip(context, colors, tokens, path, current),
              ),
          ],
        ),
      ),
    );
  }

  Widget _recentChip(
    BuildContext context,
    FahColors colors,
    FaDesignTokens tokens,
    String path,
    String current,
  ) {
    final selected = path == current;
    final name = path.split('/').where((part) => part.isNotEmpty).last;
    return Tooltip(
      message: path,
      child: GestureDetector(
        onTap: () => widget.onOpenRecentFolder!(path),
        child: FaSurface(
          glass: true,
          color: selected ? colors.indigo : tokens.surface1,
          tintAmount: .22,
          tintOpacity: .55,
          borderRadius: BorderRadius.circular(10),
          padding: const EdgeInsets.symmetric(horizontal: 9),
          child: SizedBox(
            key: ValueKey('fileBrowserRecentChip:$path'),
            height: 28,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.folder_outlined,
                  size: 14,
                  // Selected = white on the indigo fill (indigo-on-indigo
                  // rendered as an empty blue chip in the owner build).
                  color: selected ? colors.onAccent : colors.dim,
                ),
                const SizedBox(width: 7),
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: selected ? colors.onAccent : colors.dim,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget? _buildMountIdentity(BuildContext context) {
    final mountedPath = _mountEnv?.mountedRoot;
    if (mountedPath == null) return null;
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    final name = mountedPath.split('/').where((part) => part.isNotEmpty).last;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Tooltip(
          message: mountedPath,
          child: FaSurface(
            glass: true,
            color: tokens.surface1,
            tintAmount: .22,
            tintOpacity: .55,
            borderRadius: BorderRadius.circular(10),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            child: SizedBox(
              key: const ValueKey('fileBrowserMountIdentity'),
              height: 28,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.folder_outlined, size: 14, color: colors.dim),
                  const SizedBox(width: 7),
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.dim,
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPathBar(BuildContext context) {
    final tokens = FaDesignTokens.of(context);
    return SizedBox(
      key: const ValueKey('fileBrowserPathBar'),
      height: 44,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 2, 12, 2),
        child: Row(
          children: [
            _chromeIconButton(
              icon: Icons.arrow_upward,
              tooltip: context.l10n.filesUpTooltip,
              onPressed:
                  _segments.isEmpty ||
                      (_driveRooted && _segments.length <= 1) ||
                      (_uncRooted && _segments.length <= 2)
                  ? null
                  : _goUp,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FaSurface(
                glass: true,
                color: tokens.surface1,
                tintAmount: .22,
                tintOpacity: .55,
                borderRadius: BorderRadius.circular(14),
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: SizedBox(
                  key: const ValueKey('fileBrowserBreadcrumbChip'),
                  height: 28,
                  child: SingleChildScrollView(
                    key: const ValueKey('fileBrowserBreadcrumbs'),
                    scrollDirection: Axis.horizontal,
                    // The scroll view forces the cross axis tight to the
                    // 28px chip; center keeps the crumbs on its optical
                    // middle line.
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: _breadcrumbs(context),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _breadcrumbs(BuildContext context) {
    final colors = FahColors.of(context);
    final style = TextStyle(color: colors.dim, fontSize: 12, height: 1.2);
    // One line, never wrapped, ellipsized if a single crumb is ever
    // constrained — and no vertical padding: the cross-axis-tight scroll
    // view centers the row in the 28px chip, so padded crumbs (14.4px of
    // text + 16px of padding) overflowed the chip and clipped top/bottom.
    Widget crumb(String label, int index, bool isCurrent) {
      final child = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          softWrap: false,
          style: isCurrent
              ? style.copyWith(color: colors.text, fontWeight: FontWeight.w600)
              : style,
        ),
      );
      if (isCurrent) return child;
      return InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: () => _jumpTo(index),
        child: child,
      );
    }

    // Namespace-appropriate root crumb (gh-2536 round 4): a POSIX '/'
    // ancestor above `D:\` or `\\host\share` is semantically wrong — the
    // drive/UNC root IS the top of this panel's namespace. The root crumb
    // jumps to the last root segment's index (drive: 0, UNC: 1), matching
    // the _goUp/_jumpTo namespace guards, and the covered segments are
    // not rendered again below it.
    var rootLabel = '/';
    var rootIndex = -1;
    var rootCurrent = _segments.isEmpty;
    var firstSegment = 0;
    if (_driveRooted && _segments.isNotEmpty) {
      rootLabel = '${_segments[0]}\\';
      rootIndex = 0;
      rootCurrent = _segments.length <= 1;
      firstSegment = 1;
    } else if (_uncRooted && _segments.length >= 2) {
      rootLabel = '\\${_segments[0]}\\${_segments[1]}';
      rootIndex = 1;
      rootCurrent = _segments.length <= 2;
      firstSegment = 2;
    }
    final crumbs = <Widget>[crumb(rootLabel, rootIndex, rootCurrent)];
    for (var i = firstSegment; i < _segments.length; i++) {
      crumbs.add(Icon(Icons.chevron_right, size: 14, color: colors.dim));
      crumbs.add(crumb(_segments[i], i, i == _segments.length - 1));
    }
    return crumbs;
  }

  /// The panel body, laid out under the chrome band ([topInset] px down):
  /// the listing scrolls beneath the chrome, so in the glass direction
  /// rows dissolve behind the band exactly like the chat list.
  Widget _buildBody(BuildContext context, double topInset) {
    final colors = FahColors.of(context);
    // A session folder the env cannot open (not the mount, not the
    // container root): the gate REPLACES the listing — never a silent
    // wrong folder under the Files title.
    final gated = _gatedSessionFolder;
    if (gated != null) {
      return Padding(
        padding: EdgeInsets.only(top: topInset),
        child: _buildSessionFolderGate(context, gated),
      );
    }
    final preview = _preview;
    if (preview != null) {
      return Padding(
        padding: EdgeInsets.only(top: topInset),
        child: FilePreviewView(
          key: ValueKey('${preview.path}#$_previewRevision'),
          env: widget.env,
          path: preview.path,
          name: preview.name,
          htmlPreviewBuilder: widget.htmlPreviewBuilder,
          onClose: _closeInlinePreview,
          onStale: _load,
        ),
      );
    }

    if (_loading) {
      return _centered(
        topInset,
        child: CircularProgressIndicator(color: colors.indigo),
      );
    }
    final error = _error;
    if (error != null) {
      return _centered(
        topInset,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.error_outline, size: 40, color: colors.error),
              const SizedBox(height: 12),
              Text(
                context.l10n.filesOpenFolderError,
                style: TextStyle(
                  color: colors.text,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                error,
                style: TextStyle(color: colors.dim, fontSize: 12),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              FaButton(
                variant: FaButtonVariant.secondary,
                icon: Icons.refresh,
                label: context.l10n.filesRetryButton,
                onPressed: _load,
              ),
            ],
          ),
        ),
      );
    }
    final entries = _entries!;
    if (entries.isEmpty) {
      return _centered(
        topInset,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_open_outlined, size: 40, color: colors.dim),
            const SizedBox(height: 12),
            Text(
              context.l10n.filesEmptyFolder,
              style: TextStyle(color: colors.dim, fontSize: 12),
            ),
          ],
        ),
      );
    }
    final query = _search.text.trim().toLowerCase();
    final visible = query.isEmpty
        ? entries
        : entries
              .where((entry) => entry.name.toLowerCase().contains(query))
              .toList(growable: false);
    if (visible.isEmpty) {
      return _centered(
        topInset,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_open_outlined, size: 40, color: colors.dim),
            const SizedBox(height: 12),
            Text(
              context.l10n.filesNoSearchMatches,
              style: TextStyle(color: colors.dim, fontSize: 12),
            ),
          ],
        ),
      );
    }
    final directories = visible
        .where((entry) => entry.kind == FileKind.directory)
        .toList(growable: false);
    final files = visible
        .where((entry) => entry.kind != FileKind.directory)
        .toList(growable: false);
    return ListView(
      key: const ValueKey('fileBrowserListing'),
      padding: EdgeInsets.fromLTRB(0, topInset + 4, 0, 12),
      children: [
        if (directories.isNotEmpty) ...[
          FaSectionEyebrow(
            key: const ValueKey('fileBrowserFoldersCard'),
            label: context.l10n.filesFoldersSection,
          ),
          for (final entry in directories) _entryRow(context, entry),
        ],
        if (files.isNotEmpty) ...[
          FaSectionEyebrow(
            key: const ValueKey('fileBrowserFilesCard'),
            label: context.l10n.filesFilesSection,
          ),
          for (final entry in files) _entryRow(context, entry),
        ],
      ],
    );
  }

  /// Centers [child] in the space below the chrome band ([topInset] down),
  /// the shared frame of the loading, error and empty states.
  Widget _centered(double topInset, {required Widget child}) => Padding(
    padding: EdgeInsets.only(top: topInset),
    child: Center(child: child),
  );

  /// The session-folder access gate (issue: Files showed the active
  /// mount for a session whose folder differs — a silent wrong listing).
  /// Names the session's folder and offers the existing security-scoped
  /// grant flow ([_grantSessionFolder]); declining keeps the gate.
  Widget _buildSessionFolderGate(BuildContext context, String folder) {
    final colors = FahColors.of(context);
    final name = folder.split('/').where((s) => s.isNotEmpty).lastOrNull;
    return Center(
      child: Padding(
        key: const ValueKey('filesSessionFolderGate'),
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.folder_off_outlined, size: 40, color: colors.dim),
            const SizedBox(height: 12),
            Text(
              context.l10n.filesSessionFolderGateTitle,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: colors.text,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              context.l10n.filesSessionFolderGateBody(name ?? folder),
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.dim, fontSize: 12),
            ),
            const SizedBox(height: 16),
            FaButton(
              key: const ValueKey('filesSessionFolderGateAllow'),
              variant: FaButtonVariant.secondary,
              icon: Icons.folder_open_outlined,
              label: context.l10n.filesSessionFolderGateAllow,
              onPressed: _grantSessionFolder,
            ),
          ],
        ),
      ),
    );
  }

  /// The inline preview's back bar, swapped into the chrome band in place
  /// of the path bar while a preview is open (one row of chrome, not two).
  Widget _buildPreviewBar(BuildContext context) {
    final colors = FahColors.of(context);
    final preview = _preview!;
    return SizedBox(
      key: const ValueKey('filePreviewHeader'),
      height: 44,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: Row(
          children: [
            _chromeIconButton(
              icon: Icons.arrow_back,
              tooltip: context.l10n.filesBackTooltip,
              onPressed: _closeInlinePreview,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                preview.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: colors.text,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            FilePreviewDownloadAction(
              env: widget.env,
              path: preview.path,
              name: preview.name,
            ),
            FilePreviewSpeakAction(
              env: widget.env,
              path: preview.path,
              name: preview.name,
              speak: widget.speak,
            ),
            FilePreviewDeleteAction(
              env: widget.env,
              path: preview.path,
              name: preview.name,
              onDeleted: _inlinePreviewDeleted,
              onStale: _inlinePreviewDeleteStale,
            ),
          ],
        ),
      ),
    );
  }

  /// gh-2631 R3: the per-file sync badge — trailing 16pt glyph keyed off
  /// `controller.stateFor(path)`; cloud-only / synced / pending n /
  /// conflict / local-only / too-large / offline map to icon + tooltip.
  /// Null (stock, unmapped path) renders nothing.
  Widget? _driveBadge(FahColors colors, FileInfo entry) {
    final controller = widget.driveSyncController;
    final mapper = widget.drivePathMapper;
    if (controller == null || mapper == null) return null;
    final drivePath = mapper(_childPath(entry.name));
    if (drivePath == null) return null;
    final state = entry.kind == FileKind.directory
        ? controller.stateForDirectory(drivePath)
        : controller.stateFor(drivePath);
    final badge = _driveBadgeOf(state.status);
    return Padding(
      key: ValueKey('driveBadge-${entry.name}'),
      padding: const EdgeInsetsDirectional.only(end: 4),
      child: Tooltip(
        message:
            '${FileBrowser.driveStatusLabel(state.status, context.l10n)}'
            '${state.providerDetails == null ? '' : '\n${state.providerDetails}'}',
        child: Icon(badge.icon, size: 15, color: badge.color(colors)),
      ),
    );
  }

  /// Drive-sync status → badge glyph + color role. A lookup table, not a
  /// switch: eleven constant arms count as cyclomatic complexity 11 in the
  /// CRAP ratchet while their rows are exactly the ones the coverage runs
  /// rarely exercise (gh-2631 CRAP gate). Completeness is enforced by the
  /// `!` below — a status added without a badge entry fails its first
  /// badge test immediately.
  /// Drive-sync status → badge glyph + color role. A lookup table, not a
  /// switch: eleven constant arms count as cyclomatic complexity 11 in the
  /// CRAP ratchet while their rows are exactly the ones the coverage runs
  /// rarely exercise (gh-2631 CRAP gate). Completeness is enforced by the
  /// `!` below — a status added without a badge entry fails its first
  /// badge test immediately.
  static final Map<DriveSyncStatus, DriveStatusBadge> _driveBadges = {
    DriveSyncStatus.synced: (
      icon: Icons.check_circle_outline,
      color: (colors) => colors.indigo,
    ),
    DriveSyncStatus.cloudOnly: (
      icon: Icons.cloud_off_outlined,
      color: (colors) => colors.dim,
    ),
    DriveSyncStatus.syncing: (
      icon: Icons.sync,
      color: (colors) => colors.indigo,
    ),
    DriveSyncStatus.conflict: (
      icon: Icons.warning_amber_rounded,
      color: (colors) => colors.indigo,
    ),
    // Dirty-but-syncing reads as a pending upload; local-only rows
    // (signed out / never synced) get an explicit cloud_off badge — a
    // MISSING badge would leave "never synced" indistinguishable from
    // "synced" (gh-2631 review PRRT_…D29J; AC4: badges local-only).
    DriveSyncStatus.localOnly: (
      icon: Icons.cloud_off_outlined,
      color: (colors) => colors.dim,
    ),
    DriveSyncStatus.tooLargeForDrive: (
      icon: Icons.warning_amber_rounded,
      color: (colors) => colors.dim,
    ),
    DriveSyncStatus.quotaExceeded: (
      icon: Icons.error_outline,
      color: (colors) => colors.indigo,
    ),
    DriveSyncStatus.planInactive: (
      icon: Icons.error_outline,
      color: (colors) => colors.indigo,
    ),
    DriveSyncStatus.permanentError: (
      icon: Icons.error_outline,
      color: (colors) => colors.indigo,
    ),
    DriveSyncStatus.providerReauthRequired: (
      icon: Icons.wifi_off,
      color: (colors) => colors.indigo,
    ),
  };

  static DriveStatusBadge _driveBadgeOf(DriveSyncStatus status) =>
      _driveBadges[status]!;

  /// One file row at chat-list density: a 12px-rounded transparent row
  /// (panelAlt on hover) with 10px content insets, instead of a ListTile
  /// inside a slab card.
  Widget _entryRow(BuildContext context, FileInfo entry) {
    final colors = FahColors.of(context);
    final isDir = entry.kind == FileKind.directory;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        key: ValueKey('fileRow-${entry.name}'),
        color: Colors.transparent,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => isDir ? _enterDir(entry) : _openFile(entry),
          borderRadius: BorderRadius.circular(12),
          hoverColor: colors.panelAlt,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: isDir
                        ? colors.indigo.withValues(alpha: .14)
                        : colors.panelAlt,
                    borderRadius: BorderRadius.circular(isDir ? 10 : 17),
                  ),
                  child: Icon(
                    _iconFor(entry),
                    size: 18,
                    color: isDir ? colors.indigo : colors.dim,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    entry.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: colors.text,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                      height: 1.2,
                    ),
                  ),
                ),
                ?_driveBadge(colors, entry),
                const SizedBox(width: 6),
                if (isDir)
                  Icon(Icons.chevron_right, size: 18, color: colors.dim)
                else
                  Text(
                    formatFileSize(entry.size),
                    maxLines: 1,
                    style: TextStyle(color: colors.dim, fontSize: 11),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// One circular chrome action for standalone Files controls (the close
/// button and path/preview navigation) — a thin delegate to the fa_ui
/// styleguide's [FaIconActionButton] (36pt composer scale, token
/// fill/hairline/ink). Adjacent browser actions use [FaIconActionBand]
/// instead, so they share one capsule rather than individual circles.
///
/// [buttonKey] lands on the inner button — the keyed widget sits INSIDE
/// its circular chrome (exactly where the pre-band header keyed its bar
/// buttons) and stays a single finder match.
final class FilesCircleAction extends StatelessWidget {
  const FilesCircleAction({
    super.key,
    this.buttonKey,
    required this.icon,
    required this.tooltip,
    this.onPressed,
    this.size = 36,
  }) : assert(size >= 32);

  final Key? buttonKey;
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  /// The circle's edge (composer scale by default).
  final double size;

  @override
  Widget build(BuildContext context) => FaIconActionButton(
    diameter: size,
    buttonKey: buttonKey,
    icon: icon,
    tooltip: tooltip,
    onPressed: onPressed,
    // The band provides its own surface: the flat token state.
    glass: false,
  );
}

/// The ONE Files chrome band — the native twin of the presented Files
/// pane's band, shared by every Files surface: the browser's own header
/// ([FileBrowser.showHeader]) and the presented/pushed/docked panes.
///
/// Layout: the close circle (the panel's own X) + the live search
/// capsule ([FaTextField]) + the browser actions. The X sits immediately
/// LEFT of the capsule — the collapse/expand morph: the same button flips
/// to an X next to "search files" while the panel is open, and the
/// header's folder icon only toggles. The capsule is the band's flexible
/// middle: it EXPANDS to fill everything between its neighbors (defect:
/// a fixed ~140px capsule). Fit policy, widest-first:
///  - roomy bands (≥ [kFilesSearchDesktopMin] after the close circle)
///    keep that desktop capsule minimum: actions demote tail-first into
///    a ⋮ menu, and the ⋮ itself yields before the minimum does;
///  - the title (and its folder glyph) shows only out of the surplus
///    beyond the active minimum, so a tight band is a wide capsule, not
///    a squeezed label;
///  - cramped bands (a resizable panel at its minimum) drop the actions
///    entirely and fill with the capsule ([kFilesSearchCompactFloor]).
///
/// The closing hairline comes from the browser's chrome stack below, so
/// the band paints no second divider.
final class FilesChrome extends StatelessWidget {
  const FilesChrome({
    super.key,
    required this.searchController,
    this.searchFocusNode,
    this.searchCollapsed = false,
    this.onSearchReveal,
    this.onSearchClose,
    this.actions = const <FaHeaderAction>[],
    this.onClose,
    this.closeKey,
    this.searchKey,
    this.overflowKey,
    this.menuColor,
    this.topCenterline = false,
  });

  /// The live filter the capsule types into (the browser's search state).
  final TextEditingController searchController;
  final FocusNode? searchFocusNode;

  /// Compact hosts collapse to a reveal action until search is active.
  final bool searchCollapsed;
  final VoidCallback? onSearchReveal;
  final VoidCallback? onSearchClose;

  /// The browser actions (refresh, upload, iCloud sync, mount), in
  /// priority order — the tail demotes into the ⋮ menu first.
  final List<FaHeaderAction> actions;

  /// Close circle — the panel's own X, rendered immediately LEFT of the
  /// search capsule; null hides it (hosts that toggle the surface
  /// themselves).
  final VoidCallback? onClose;

  /// Lookup keys for the capsule / close / ⋮ slots (tests and goldens).
  final Key? closeKey;
  final Key? searchKey;
  final Key? overflowKey;

  /// The ⋮ menu's background color (the browser passes its tokens).
  final Color? menuColor;

  /// Vertically biases the band's circles UP 4pt: the docked Files panel
  /// (right of the chat) must land the X's center on the header band's
  /// shared action centerline — the sidebar collapse toggle's center
  /// (screen y=35 in the docked panel). Standalone bands (the pipeline
  /// golden fixture, the narrow route) keep the symmetric centering.
  final bool topCenterline;

  static const _bandHeight = 52.0;

  /// The X's left inset: ~4pt from the band's left edge — the panel's own
  /// toggle hugs its panel (a 10pt inset read as a detached second header,
  /// not part of the panel). Vertical: symmetric 6s by default; the
  /// [topCenterline] docked variant trades 4pt of top inset (2 vs 6) so
  /// the circle's center rides the header band's shared action centerline.
  EdgeInsetsGeometry get _bandPadding => topCenterline
      ? const EdgeInsets.fromLTRB(4, 2, 10, 6)
      : const EdgeInsets.fromLTRB(4, 6, 10, 6);

  static const _titleIcon = 16.0;
  static const _titleGap = 7.0;
  static const _searchLeadingGap = 10.0;
  static const _searchTrailingGap = 8.0;
  static const _actionSlot = 36.0;
  static const _actionGap = 8.0;

  /// Icon + gap + the title-to-X air that only render alongside the
  /// title.
  static const double _titleExtras = _titleIcon + _titleGap + _searchLeadingGap;

  /// The desktop capsule minimum — the promise that the search field
  /// expands to a real field on roomy surfaces instead of a ~140px stub.
  static const double kFilesSearchDesktopMin = 220;

  /// The cramped-band floor: below the desktop minimum the capsule still
  /// takes the whole band, and only a band leaving this much shows a
  /// title at all.
  static const double kFilesSearchCompactFloor = 160;

  /// Minimum width the title text needs before it is worth showing.
  static const double _titleMin = 44;

  /// The field's hard floor: the glass kit's search chip (~44pt) plus the
  /// air the row needs to lay it out without overflow.
  static const double _fieldChipMin = 48;

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    return SizedBox(
      height: _bandHeight,
      child: Padding(
        padding: _bandPadding,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            // No leading gap is reserved before the X: the toggle hugs
            // the band's 4pt inset ([_bandPadding]); the X-to-capsule gap
            // is the action gap, and the title's trailing air lives in
            // [_titleExtras].
            double budget({required int inline, required bool overflow}) {
              var w = _searchTrailingGap;
              final bandActions = inline + (overflow ? 1 : 0);
              // The inline actions and overflow share one capsule: no
              // per-action gap, just the band's 2pt inset on either side.
              if (bandActions > 0) w += bandActions * _actionSlot + 4;
              if (onClose != null) w += _actionGap + _actionSlot;
              if (onSearchClose != null) w += _actionGap + _actionSlot;
              return width - w;
            }

            // The capsule's promise on this band: a roomy one keeps the
            // desktop minimum for the field itself, a cramped one the
            // compact floor, a tiny one just fills.
            final bare = budget(inline: 0, overflow: false);
            final searchFloor = bare >= kFilesSearchDesktopMin
                ? kFilesSearchDesktopMin
                : bare >= kFilesSearchCompactFloor
                ? kFilesSearchCompactFloor
                : 0.0;
            // The one search field is the glass kit's GlassTextField: its
            // chip owns a ~44pt internal minimum (icon row + paddings) and
            // OVERFLOWS when squeezed under it. The capsule's promise
            // floors at the compact band, but the demotion must also hold
            // on tiny bands (reveal first frames, narrow windows) where
            // even the compact floor is unreachable — there the field
            // keeps the chip minimum and the chrome demotes instead.
            final fieldFloor = math.max(searchFloor, _fieldChipMin);
            // Actions demote tail-first while they would bite into the
            // capsule's promise; the ⋮ menu lives on the compact floor so
            // the actions stay reachable on middle-width bands. Anything
            // demoted at all keeps the ⋮ visible — the actions must stay
            // reachable even on bands where the floor itself is
            // unreachable.
            var inline = actions.length;
            while (inline > 0 &&
                budget(inline: inline, overflow: true) < fieldFloor) {
              inline--;
            }
            final overflow = inline < actions.length;
            final titleBudget =
                budget(inline: inline, overflow: overflow) -
                _titleExtras -
                searchFloor;
            final showTitle = titleBudget >= _titleMin;
            final demoted = [
              for (var i = inline; i < actions.length; i++) actions[i],
            ];
            return Row(
              children: [
                if (showTitle) ...[
                  Icon(
                    Icons.folder_open_outlined,
                    size: _titleIcon,
                    color: colors.dim,
                  ),
                  const SizedBox(width: _titleGap),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: titleBudget),
                    child: Text(
                      context.l10n.filesPanelTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: colors.text,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                      ),
                    ),
                  ),
                  // The title-to-X air only renders alongside the
                  // title: without it the X hugs the band's 4pt inset.
                  const SizedBox(width: _searchLeadingGap),
                ],
                // The panel's own X leads the capsule: the visible
                // close affordance, morphing in next to "search files"
                // while the panel is open.
                if (onClose != null) ...[
                  FilesCircleAction(
                    buttonKey: closeKey ?? const ValueKey('filesAppClose'),
                    icon: Icons.close,
                    tooltip: context.l10n.filesCloseTooltip,
                    onPressed: onClose,
                  ),
                  const SizedBox(width: _actionGap),
                ],
                // THE one search field (SessionSearchField): the same
                // dense sidebar-search inset the chats/activity/apps
                // headers render — the old sidebar look, NOT a taller
                // Files-specific capsule. The browser filters from its
                // own controller listener.
                if (searchCollapsed)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: FaIconActionButton(
                        buttonKey: const ValueKey('fileBrowserSearchReveal'),
                        onPressed: onSearchReveal,
                        tooltip: context.l10n.filesSearchHint,
                        diameter: 32,
                        glyphSize: 21,
                        glass: false,
                        child: const FaIcon(FaSemanticIcon.search),
                      ),
                    ),
                  )
                else
                  Expanded(
                    child: SessionSearchField(
                      key: searchKey ?? const ValueKey('fileBrowserSearch'),
                      controller: searchController,
                      focusNode: searchFocusNode,
                      hintText: context.l10n.filesSearchHint,
                    ),
                  ),
                if (onSearchClose != null) ...[
                  const SizedBox(width: _actionGap),
                  FaIconActionButton(
                    buttonKey: const ValueKey('fileBrowserSearchClose'),
                    onPressed: onSearchClose,
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).backButtonTooltip,
                    diameter: 32,
                    glyphSize: 22,
                    glass: false,
                    child: const FaIcon(FaSemanticIcon.back),
                  ),
                ],
                const SizedBox(width: _searchTrailingGap),
                if (inline > 0 || overflow)
                  _actionBand(context, [
                    for (var i = 0; i < inline; i++) actions[i],
                  ], overflow ? demoted : const <FaHeaderAction>[]),
              ],
            );
          },
        ),
      ),
    );
  }

  /// Browser actions and their demoted tail share the same single-capsule
  /// chrome as presented apps. The close control stays on the other side of
  /// the search field because it belongs to the panel, not this action group.
  Widget _actionBand(
    BuildContext context,
    List<FaHeaderAction> inline,
    List<FaHeaderAction> demoted,
  ) => FaIconActionBand<int>(
    key: const ValueKey('filesChromeActions'),
    actions: inline,
    menuColor: menuColor,
    overflowMenuKey: overflowKey ?? const ValueKey('fileBrowserOverflow'),
    overflowTooltip: FaChatStrings.of(context).chatMoreTooltip,
    overflowItems: [
      for (var i = 0; i < demoted.length; i++)
        PopupMenuItem(
          value: i,
          child: Row(
            children: [
              Icon(demoted[i].icon, size: 18),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  demoted[i].label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
    ],
    onOverflowSelected: (index) => demoted[index].onPressed?.call(),
  );
}
