// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show ProgressiveBlur, ProgressiveBlurDirection;

import 'dart:async';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show
        ApprovalDecision,
        ApprovalRequest,
        AskAnswer,
        AskQuestion,
        FollowMode,
        MemoryExecutionEnv,
        PreparedMarkdownDocument,
        RequestSecretResult,
        TrajectorySnapshot,
        authExpiredProvider;
import 'package:flutter_chat_core/flutter_chat_core.dart';
import 'package:flutter_chat_ui/flutter_chat_ui.dart';

import '../theme/app_theme.dart';
import '../theme/fa2_tokens.dart';
import '../theme/fa_ui_theme.dart';
import '../trajectory/trajectory_controller.dart';
import '../trajectory/trajectory_panel.dart';
import '../trajectory/trajectory_view.dart';
import '../trajectory/trajectory_strings.dart';
import '../widgets/fa2_controls.dart';
import '../widgets/fa_icon_action_band.dart';
import '../widgets/fa_icon_action_button.dart' show FaIconActionButton;
import '../widgets/pane_resize_handle.dart';
import '../widgets/snackbars.dart';
import 'approval_ui.dart';
import 'ask_ui.dart';
import 'chat_composer.dart';
import 'chat_message_projection.dart';
import 'chat_message_tile.dart';
import 'chat_strings.dart';
import 'fa_adaptive_header.dart';
import 'fa_chat_features.dart';
import 'fa_chat_delta.dart';
import 'fa_chat_delta_source.dart';
import 'fa_chat_host.dart';
import 'fa_chat_service.dart';
import 'fa_chat_transcript_synchronizer.dart';
import 'fa_duo_control_rail.dart';
import 'fa_duo_layout.dart';
import 'fa_run_status_row.dart';
import 'markdown_style.dart';
import 'media_player.dart';
import 'secret_request_sheet.dart';

part 'fa_chat_screen_header.dart';
part 'fa_chat_screen_trajectory.dart';
part 'fa_chat_screen_files_panel.dart';
part 'fa_chat_screen_scroll.dart';
part 'fa_chat_screen_sync.dart';
part 'fa_chat_screen_message_list.dart';
part 'fa_chat_screen_composer.dart';

/// Minimum body width (logical px) at which the files panel becomes a
/// persistent, collapsible panel instead of an end drawer.
const double kWideLayoutBreakpoint = 900;

/// Width of the files side panel / end drawer.
const double kFaChatFilesPanelWidth = 300;

/// The host's close intent for a host-built files panel (the docked
/// in-chat panel slot): [FaChatScreen] provides it around the panel it
/// builds, and a band chrome ([FilesChrome]-shaped) whose surface has no
/// explicit `onClose` can fall back to it — so the panel's OWN X (left of
/// the search capsule) is the visible close affordance, not just the
/// header's folder toggle. The end drawer builds outside the scope: it
/// closes through its scrim, so its band keeps no X.
class FaFilesPanelScope extends InheritedWidget {
  const FaFilesPanelScope({
    super.key,
    required this.closePanel,
    required super.child,
  });

  /// Closes the files panel the scope wraps (toggling is the header
  /// folder icon's job; this is the panel band's X).
  final VoidCallback closePanel;

  static FaFilesPanelScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FaFilesPanelScope>();

  @override
  bool updateShouldNotify(FaFilesPanelScope oldWidget) =>
      closePanel != oldWidget.closePanel;
}

/// Builds the composer's replacement / customization point; null uses the
/// default [ChatComposer] driven by [FaChatFeatures] and the host hooks.
/// Custom builders receive the surface's [FaChatDropBridge] (issue #465):
/// thread it into [ChatComposer.dropBridge] so OS drops over the chat area
/// stage into the custom composer's chips too.
typedef FaChatComposerBuilder =
    Widget Function(
      BuildContext context,
      FaChatService service,
      FaChatDropBridge drop,
    );

/// A chat UI over a single [FaChatService], built on top of
/// `flutter_chat_ui`.
///
/// Text messages are rendered as Markdown, tool calls/results are shown as
/// distinct cards, and image attachments are supported. Multi-session
/// management is the host's job: hand a different [service] and the screen
/// re-subscribes and re-syncs in place. The optional affordances (files
/// panel, settings gear, composer pickers/voice) come from [features], the
/// constructor overrides, and the [FaChatHost] hooks.
class FaChatScreen extends StatefulWidget {
  const FaChatScreen({
    super.key,
    required this.service,
    this.features = const FaChatFeatures(),
    this.title = 'Fa',
    this.showAppBar = true,
    this.settingsBuilder,
    this.fileBrowserBuilder,
    this.composerBuilder,
    this.mentionOptionsBuilder,
    this.noticeBanner,
    this.inputHeader,
    this.wallpaperBuilder,
    this.avatarBuilder,
    this.onAuthRecovery,
    this.onPermissionAction,
    this.audioControllerFactory,
    this.videoControllerFactory,
    this.dynamicWidgetTileBuilder,
    this.onOpenWidgetAsApp,
    this.imagePreviewCacheWidth = kDefaultImagePreviewCacheWidth,
    this.projectIcon,
    this.projectIconColor,
    this.projectLabel,
    this.onProjectTap,
    this.modelChip,
    this.onModelChipTap,
    this.chipMenuLabel,
    this.onBack,
  });

  /// Test seam that holds one service's snapshot/diff immediately before
  /// its first controller mutation. Production leaves this null.
  @visibleForTesting
  static Future<void> Function(FaChatService service)? debugTranscriptSyncGate;

  /// The session this screen renders and sends to.
  final FaChatService service;

  /// Decode constraint for attached-image preview thumbnails (both the
  /// memory and the file path). Defaults to
  /// [kDefaultImagePreviewCacheWidth] — a display/memory optimization; the
  /// stored and sent bytes are always full fidelity. Pass `null` to decode
  /// previews at full resolution (issue #207: "High-quality image
  /// previews").
  final int? imagePreviewCacheWidth;

  /// Capability flags; everything optional degrades cleanly when off.
  final FaChatFeatures features;

  /// The app bar title.
  final String title;

  /// Whether the screen renders its own [AppBar] (title, stop/files/copy/
  /// settings actions). Hosts embedding the chat into their own chrome
  /// (e.g. a floating panel with a custom header) pass false; the abort
  /// action then lives on the composer's stop button only.
  final bool showAppBar;

  /// Builder of the settings route pushed by the app bar gear; null hides
  /// the gear.
  final WidgetBuilder? settingsBuilder;

  /// Builder of the files side panel (wide) / end drawer (narrow) content;
  /// overrides [FaChatHost.fileBrowserBuilder]. Null (with no host hook)
  /// hides the files button regardless of [FaChatFeatures.fileBrowser].
  final WidgetBuilder? fileBrowserBuilder;

  /// Replacement composer; null builds the default [ChatComposer] with
  /// [features].
  final FaChatComposerBuilder? composerBuilder;

  /// Optional `@` suggestions in the default shared composer.
  final FaChatMentionOptionsBuilder? mentionOptionsBuilder;

  /// A host notice banner docked above the transcript, under the
  /// auth-expired banner (issue #1889 R5: the aggregated image-drop chip).
  /// The HOST owns the widget's lifecycle and state — this screen only
  /// docks whatever is handed in; null docks nothing.
  final Widget? noticeBanner;

  /// A host widget docked between the transcript and the composer input —
  /// the slot under the bottom-overlay pills, just above the input row.
  /// The messenger's subagent switcher rides it (subagent sessions owner
  /// pass); the HOST owns the widget's lifecycle — null docks nothing.
  final Widget? inputHeader;

  /// Wallpaper layer painted under the transcript (theme packs): when
  /// non-null the chat surface paints transparent so the layer shows
  /// through, and the builder decides what renders (image at the pack's
  /// fit/opacity, color fallback). Null keeps the stock opaque surface.
  final WidgetBuilder? wallpaperBuilder;

  /// Leading-avatar builder for transcript messages (see
  /// [ChatMessageTile.avatarBuilder]); null renders no avatars — the stock
  /// look.
  final FaChatAvatarBuilder? avatarBuilder;

  /// Called when the user taps a permission card action button ("Open
  /// Settings" or "Try again"). The host should open system settings or
  /// retry the permission request.
  final FaPermissionActionCallback? onPermissionAction;

  /// Called when the user taps the "Authorize" button on an auth-expired
  /// card. The host should launch the provider's SSO/re-authorization flow.
  final FaAuthRecoveryCallback? onAuthRecovery;

  /// Playback engine factory for inline audio players; null uses the real
  /// `audioplayers`-backed controller. Tests/goldens inject fakes.
  final SandboxAudioControllerFactory? audioControllerFactory;

  /// Playback engine factory for inline video players; null uses the real
  /// `video_player`-backed controller. Tests/goldens inject fakes.
  final SandboxVideoControllerFactory? videoControllerFactory;

  /// Renders `widget`-role transcript messages as the host's live
  /// dynamic-message tiles (issue #336); null renders the stock system
  /// tile for them.
  final FaDynamicWidgetTileBuilder? dynamicWidgetTileBuilder;

  /// Opens the current turn's live dynamic widget full-screen ephemerally
  /// when the bottom chip is tapped (issue #379 AC3, the #378
  /// open-without-saving contract). Returning false — or leaving null on
  /// surfaces without the ephemeral API — falls back to scroll-to-widget.
  final Future<bool> Function(FaChatMessage message)? onOpenWidgetAsApp;

  /// The project identity in the adaptive header (issue #225): the folder
  /// glyph + label ("Personal" or the folder basename) the host renders
  /// instead of a separate project bar row. Null renders no project slot.
  final IconData? projectIcon;

  /// The project icon color (indigo when the session has a folder).
  final Color? projectIconColor;

  /// The project identity label ("Personal" or the folder basename).
  final String? projectLabel;

  /// Invoked on the project pill's tap (the wide shell's session info).
  final VoidCallback? onProjectTap;

  /// The inline quick-model chip (host-built): a first-class header
  /// citizen that demotes into the ⋮ menu only under extreme width
  /// (issue #225).
  final Widget? modelChip;

  /// Invoked when the demoted model chip is picked from the ⋮ menu
  /// (issue #225 AC3 — model switching at widths that drop the chip).
  final VoidCallback? onModelChipTap;

  /// The ⋮-menu row label for the demoted model chip (the model id).
  final String? chipMenuLabel;

  /// Optional explicit back action for the header's top-left back button
  /// (e.g. returning from a voice/subagent child session to its parent main
  /// session on wide layouts). When non-null, the back button is shown at
  /// every width and invokes this callback instead of popping the Navigator.
  final VoidCallback? onBack;

  @override
  State<FaChatScreen> createState() => _FaChatScreenState();
}

/// Everything asynchronous belonging to one service attachment. A swap
/// detaches the whole object: old callbacks retain their own queue and
/// synchronizer, never the newly installed binding's.
class _FaChatServiceBinding {
  _FaChatServiceBinding(this.service, this.generation);

  final FaChatService service;
  final int generation;
  VoidCallback? listener;
  FaChatTranscriptSynchronizer? deltaSync;
  StreamSubscription<FaChatDelta>? deltaSub;
  final List<FaChatDelta> handshakeQueue = [];
  bool handshakeComplete = false;
  bool legacySyncing = false;
}

class _FaChatScreenState extends State<FaChatScreen>
    with TickerProviderStateMixin {
  late final InMemoryChatController _chatController;

  /// The screen's scaffold, so bar actions can open the files end drawer
  /// without needing a context below the [Scaffold] (the adaptive header
  /// builds its action closures at the screen level).
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  /// OS drag-and-drop over the chat area (issue #465): one [DropTarget]
  /// wraps the transcript + composer, forwards drops to the composer
  /// through the bridge, and shows the drop highlight while a drag hovers.
  final FaChatDropBridge _dropBridge = FaChatDropBridge();
  bool _dropHovering = false;

  /// Own scroll controller for the message list (injected via
  /// [Builders.chatAnimatedListBuilder]) so the follow-tail logic can track
  /// whether the user is at the bottom and keep up with streaming updates —
  /// the library only auto-scrolls on inserts, not on in-place updates.
  final _chatScrollController = ScrollController();
  bool _userNearBottom = true;

  /// Measured overlay extents keep the first/last message fully reachable
  /// while the reversed transcript paints beneath floating glass chrome.
  final GlobalKey _glassHeaderMeasureKey = GlobalKey();
  final GlobalKey _glassComposerMeasureKey = GlobalKey();
  double _glassHeaderExtent = 64;
  double _glassComposerExtent = 80;

  /// The follow-mode contract (gh-1439): the shared pure state machine
  /// (core `package:flutter_agent_harness`) owns live⇄held plus the
  /// counted-unseen the jump pill shows. Starts `live` at the newest row
  /// — boot/resume never restores held (AC5). Held = the user dragged the
  /// transcript away; programmatic scrolls — the tail follow and the
  /// live-widget clamp's own animateTo — never classify, so the clamp
  /// keeps working after it moves the viewport past the arm band, while a
  /// real user scroll always wins (issue #379 AC2).
  FollowMode _follow = const FollowMode.live();

  /// True once the USER dragged the transcript away (parked beyond the
  /// near-bottom arm band). Derived from the shared follow state so the
  /// #379 clamp and the #1159 banner rejoin read the ONE owner.
  bool get _userScrolledAway => _follow.isHeld;

  /// Loads sandbox images referenced from Markdown / `generate_image` tool
  /// results through the session's env (memoized — see
  /// [SandboxImageResolver]).
  SandboxImageResolver? _sandboxImages;

  /// Shared dummy env for hosts without a sandbox
  /// ([FaChatService.sandboxEnv] is null): every read fails, so sandbox
  /// images/media render their dim placeholders.
  static final MemoryExecutionEnv _noSandboxEnv = MemoryExecutionEnv();

  SandboxImageResolver get _images {
    final env = widget.service.sandboxEnv ?? _noSandboxEnv;
    final resolver = _sandboxImages;
    if (resolver == null || resolver.env != env) {
      return _sandboxImages = SandboxImageResolver(env);
    }
    return resolver;
  }

  final _user = const User(id: 'user', name: 'Me');
  final _assistant = const User(id: 'assistant', name: 'Fa');
  final _tool = const User(id: 'tool', name: 'tool');
  final _system = const User(id: 'system', name: 'system');

  List<Message> _lastSynced = [];

  /// The sole live service attachment. Every async transcript continuation
  /// captures one binding and checks it again at mutation time.
  _FaChatServiceBinding? _serviceBinding;
  int _serviceGeneration = 0;

  /// Transcript row keys by message id (`msg-<index>`): jump-to-message
  /// targets (see [_scrollToMessage]); pruned on every sync.
  final Map<String, GlobalKey> _itemKeys = {};

  /// Issue #379 live-widget state, keyed by the widget id
  /// ([FaChatMessage.data] — stable across history-window index shifts,
  /// E4): chips the user dismissed with ×, widgets the user touched, and
  /// widgets whose scroll clamp was released (chip tap, turn end + the
  /// user scrolled away). A widget id entering the current turn afresh
  /// re-arms (E3) — see the sync in [_syncMessages].
  final Set<String> _dismissedWidgetChips = {};
  final Set<String> _interactedWidgets = {};
  final Set<String> _releasedClamps = {};

  /// The widget ids seen in the current turn: the baseline for the
  /// re-arm rule above.
  Set<String> _turnWidgetIds = {};

  /// The widget id the chip targeted at the last sync: the rebuild
  /// trigger for the chip's shell-level (non-list) rendering.
  String? _lastChipTargetId;

  /// Wraps a transcript row in its jump anchor.
  Widget _keyed(String id, Widget child) =>
      KeyedSubtree(key: _keyFor(id), child: child);

  GlobalKey _keyFor(String id) => _itemKeys.putIfAbsent(id, GlobalKey.new);

  /// True while the FIRST history sync is in flight: history inserts are
  /// rendered with a zero animation duration (a cascade of insert
  /// animations on a long transcript looks like glitchy bottom-up
  /// painting). Streaming/live inserts afterwards keep their animation.
  bool _suppressInsertAnimations = true;
  Timer? _syncDebounce;

  /// Whether a USER gesture (drag or its momentum coast) is in flight —
  /// the non-drag relatch below may only act on those (gh-1439 E6,
  /// re-review). Content-driven repositions arrive as non-drag updates
  /// too: a big-diff setMessages re-anchor settles wherever the new
  /// layout anchors it (probe: a 25-row prepend glided a held window to
  /// 60px ≤ arm 80), and without this gate that settle wiped 3 counted
  /// arrivals by "relatching". The sync invalidates the gate; a real
  /// drag re-arms it; the ballistic end closes it.
  bool _userGestureInFlight = false;

  /// A wheel/trackpad tick arrived on the transcript (raw
  /// [PointerScrollEvent], gh-1439 re-review): the next depth-0 scroll
  /// update IS that user gesture — classify it like a drag. Wheel
  /// updates reach the classifier with dragDetails == null and could
  /// otherwise never hold (the #379 clamp kept yanking wheel users,
  /// exactly on the surfaces the ticket's capability table promises).
  /// Consumed by the first classified update; invalidated by content
  /// syncs.
  bool _wheelGesturePending = false;
  bool _isStreaming = false;
  String? _error;

  /// Mirrors [FaChatService.historyAboveCount] so a change (a count
  /// landing, a page loading) drives a rebuild.
  int? _historyAbove;

  /// Mirrors [FaChatService.historyLoadError] for the retry banner.
  String? _historyLoadError;

  /// Mirrors the in-flight page flag (spinner state, issue #135 E6) and
  /// the below-count driving the "Load newer" banner.
  bool _historyLoading = false;
  bool _historyHasNewer = false;
  int? _historyBelow;
  int? _historyTotal;

  /// Reveal-on-top gate (issue #974): the "Load earlier" sticker is a
  /// top-of-transcript affordance, so it renders only while the viewport
  /// sits at (or near) the oldest edge. Starts hidden: nothing renders
  /// until a measurement establishes where the viewport actually sits
  /// (kills the one-frame banner flash on windowed opens).
  bool _topBannerRevealed = false;

  /// How close to the oldest edge (px) the viewport must park for the
  /// top banner to reveal.
  static const double _topRevealSlack = 64;

  /// Start paging before the oldest edge is reached, so the next chunk is
  /// already arriving by the time the user sees the end of the window.
  static const double _historyPrefetchSlack = 320;

  /// One automatic page per approach to the older edge. Leaving the
  /// prefetch band rearms it; scroll notifications and layout settles in
  /// one gesture therefore cannot issue duplicate reads.
  bool _olderEdgeAutoLoadArmed = true;

  /// The live reveal computation: a REVERSED list keeps the oldest edge
  /// at maxScrollExtent, so "parked at the top" is pixels within the
  /// slack of it. A transcript that fits the viewport (or has no list at
  /// all yet) has no scroll range and always reveals; a client that
  /// attached but has not been laid out counts as measured-elsewhere
  /// (its extents are unreadable) and reveals for the same reason.
  bool get _revealedNow {
    if (!_chatScrollController.hasClients) return true;
    final position = _chatScrollController.position;
    // maxScrollExtent throws before applyContentDimensions runs — treat
    // the unmeasured client as trivially at top.
    if (!position.hasContentDimensions) return true;
    return position.pixels >= position.maxScrollExtent - _topRevealSlack;
  }

  /// Rebuilds when the reveal gate flips. Wired to the transcript's
  /// scroll position (drags, programmatic jumps) and — through the
  /// [ScrollMetricsNotification] listener in [build] — to layout-time
  /// extent changes (first attach, paged-in pages), which never produce
  /// a position change to listen to.
  void _updateTopReveal() {
    final revealed = _revealedNow;
    if (revealed != _topBannerRevealed && mounted) {
      setState(() => _topBannerRevealed = revealed);
    }
  }

  /// Whether the file browser side panel is expanded (wide layouts only).
  bool _filesPanelOpen = false;

  /// Drives the docked panel's entrance/exit — the SAME 200ms
  /// easeInOutCubic slide+fade the shell's sidebar collapse uses (user
  /// call: the Files view must not pop in and vanish on close while the
  /// sidebar glides). Content fields swap instantly; this controller
  /// animates the pane's geometry in BOTH directions. Width drags are
  /// NOT animated: [AnimationController.value] only drives the
  /// open/close reveal, never the panel width.
  late final AnimationController _filesPanelReveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 200),
    value: 0,
  )..addStatusListener(_onFilesPanelRevealStatus);

  /// One rebuild at the exit's end: the last mounted frame leaves the
  /// screen (and the header's Files entry returns).
  void _onFilesPanelRevealStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && mounted) setState(() {});
  }

  /// Screen-local desired inspector width. The live width is clamped to the
  /// viewport during layout; closing the panel never discards this value.
  double _filesPanelWidth = kFaChatFilesPanelWidth;
  static const double _minFilesPanelWidth = 240;
  static const double _maxFilesPanelWidth = 520;
  static const double _minChatBodyWidth = 320;

  double _clampFilesPanelWidth(double width, double viewportWidth) {
    final viewportMax = viewportWidth - _minChatBodyWidth - 1;
    // Below the usable panel + center threshold the inspector is hidden for
    // this layout, not allowed to over-constrain the floating header Stack.
    if (viewportMax < _minFilesPanelWidth) return 0;
    final upper = viewportMax.clamp(_minFilesPanelWidth, _maxFilesPanelWidth);
    return width.clamp(_minFilesPanelWidth, upper).toDouble();
  }

  /// Screen-level trajectory state (AC2/E6): one controller per service,
  /// alive for the screen's lifetime so switching Chat<->Trajectory and
  /// resizing wide<->narrow never lose scroll, selection, or filters.
  TrajectoryController? _trajectoryController;
  StreamSubscription<TrajectorySnapshot>? _trajectorySubscription;

  /// The pushed wide-trajectory route, tracked so the controller it
  /// renders is only disposed after the route has fully popped.
  Route<void>? _trajectoryRoute;

  bool _trajectoryLoaded = false;

  /// Whether the narrow layout currently shows the trajectory page.
  bool _showTrajectory = false;

  void _onTrajectorySnapshot(TrajectorySnapshot snapshot) {
    _trajectoryController?.updateSnapshot(snapshot);
    if (_trajectoryLoaded) return;
    _trajectoryLoaded = true;
    if (mounted) setState(() {});
  }

  /// Opens the file browser: toggles the right side panel on wide layouts,
  /// opens the end drawer on narrow ones. The docked panel reveals through
  /// the sidebar's slide (never an instant pop).
  void _openFiles() {
    if (MediaQuery.sizeOf(context).width >= kWideLayoutBreakpoint) {
      setState(() => _filesPanelOpen = !_filesPanelOpen);
      _filesPanelOpen
          ? _filesPanelReveal.forward()
          : _filesPanelReveal.reverse();
      // The shell gives the docked panel the same presentation run as a
      // presented app (chats list collapse + restore); notify on every
      // transition, not only opens.
      FaChatHost.onFilesPanelChanged?.call(_filesPanelOpen);
      if (_filesPanelOpen) {
        FaChatHost.track('files_opened', {'source': 'chat'});
      }
    } else {
      FaChatHost.track('files_opened', {'source': 'chat'});
      _scaffoldKey.currentState?.openEndDrawer();
    }
  }

  /// The docked panel band's own X (the visible close affordance —
  /// [FaFilesPanelScope]); the header folder icon only toggles. The
  /// panel slides OUT through the same reveal — no instant vanish.
  void _closeFilesPanel() {
    if (_filesPanelOpen) {
      setState(() => _filesPanelOpen = false);
      _filesPanelReveal.reverse();
      FaChatHost.onFilesPanelChanged?.call(false);
    }
  }

  @override
  void initState() {
    super.initState();
    FaChatHost.track('screen_opened', {'screen_name': 'chat'});
    _chatController = InMemoryChatController();
    _chatScrollController.addListener(_trackNearBottom);
    _chatScrollController.addListener(_updateTopReveal);
    _subscribeToService(widget.service);
    if (widget.features.trajectory) _trajectory;
    _mirrorServiceState();
    _syncMessages(_serviceBinding!);
    // SizeChangedLayoutNotifier does not guarantee an initial notification.
    // Measure the real floating header (including the trajectory row) and
    // composer after their first layout so overlays never start beneath them.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateGlassChromeExtents();
    });
  }

  @override
  void didUpdateWidget(covariant FaChatScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.service != widget.service) {
      // The host swapped sessions (close/switch): re-subscribe and re-sync.
      _unsubscribeFromService(oldWidget.service);
      _subscribeToService(widget.service);
      // A new session is a new viewport: follow starts live at its newest
      // record — held never persists across a restart (gh-1439 AC5).
      _follow = const FollowMode.live();
      _userNearBottom = true;
      _olderEdgeAutoLoadArmed = true;
      _unbindTrajectory();
      if (widget.features.trajectory) _trajectory;
      _mirrorServiceState();
      _syncMessages(_serviceBinding!);
      setState(() {});
    }
  }

  /// Infinite-scroll companion to the manual history banner. Only real
  /// transcript scroll activity calls this: opening a short tail or a
  /// layout settle never starts reading the session by itself.
  void _maybeLoadOlderHistory() {
    if (!_chatScrollController.hasClients) return;
    final position = _chatScrollController.position;
    if (!position.hasContentDimensions) return;
    final nearOlderEdge =
        position.pixels >= position.maxScrollExtent - _historyPrefetchSlack;
    if (!nearOlderEdge) {
      _olderEdgeAutoLoadArmed = true;
      return;
    }
    if (!_olderEdgeAutoLoadArmed ||
        _historyLoading ||
        _historyLoadError != null ||
        (_historyAbove != null && _historyAbove! <= 0) ||
        (_lastSynced.isEmpty && (_historyAbove ?? 0) <= 0)) {
      return;
    }
    _olderEdgeAutoLoadArmed = false;
    unawaited(widget.service.loadOlderHistory());
  }

  /// USER gesture: the landing position classifies — inside the band
  /// re-arms live (flushed), beyond it holds.
  void _applyUserGesture(
    ScrollUpdateNotification notification,
    int distance,
    int arm,
  ) {
    _userGestureInFlight = notification.dragDetails != null;
    _wheelGesturePending = false;
    final next = _follow.userScrolled(
      distanceFromLiveEdge: distance,
      armExtent: arm,
    );
    if (next != _follow && mounted) {
      setState(() => _follow = next);
    }
  }

  /// Momentum-coast updates only ever RELATCH at the near-bottom — they
  /// never classify away (the #379 follow clamp's own animateTo must keep
  /// working, E6 debounce). Content-driven repositions (a big-diff
  /// re-anchor) arrive as non-drag updates too; for those the gate is
  /// false — the sync invalidated it.
  void _relatchMomentumCoast(int distance, int arm) {
    if (!_coastMayRelatch(distance, arm)) return;
    setState(() => _follow = _follow.jumpToLive());
    _userGestureInFlight = false;
  }

  /// The one-action re-engage (gh-1439): live again, count flushed, and
  /// the window lands at the newest row — a deep-paged window pages the
  /// tail in first (E4: jumping to live lands the newest window, never
  /// the whole backlog).
  Future<void> _jumpToLive() async {
    if (mounted) setState(() => _follow = _follow.jumpToLive());
    _userNearBottom = true;
    if (_historyHasNewer && !_historyLoading) {
      await widget.service.loadNewerHistory();
    }
    if (!mounted) return;
    if (_chatScrollController.hasClients) {
      _chatScrollController.jumpTo(0);
    }
  }

  // ---- Live dynamic-widget affordances (issue #379) --------------------

  /// The current turn: the messages after the last user-authored message
  /// in the synced window. Returns its `widget`-role entries as
  /// `(widgetId, rowId)`, newest first (E1 documents that order).
  List<(String, String)> _turnWidgets() {
    var lastUser = -1;
    for (var i = 0; i < _lastSynced.length; i++) {
      if (_lastSynced[i].authorId == 'user') lastUser = i;
    }
    final widgets = <(String, String)>[];
    for (var i = _lastSynced.length - 1; i > lastUser; i--) {
      final message = _lastSynced[i];
      if (message is! CustomMessage) continue;
      final metadata = message.metadata ?? const {};
      if (metadata['role'] != 'widget') continue;
      widgets.add(((metadata['data'] ?? message.id).toString(), message.id));
    }
    return widgets;
  }

  /// Newest current-turn widget the chip still shows (AC3): not touched,
  /// not dismissed. E1: newest-first targeting.
  (String, String)? _chipTarget() {
    for (final entry in _turnWidgets()) {
      if (!_interactedWidgets.contains(entry.$1) &&
          !_dismissedWidgetChips.contains(entry.$1)) {
        return entry;
      }
    }
    return null;
  }

  /// [_chipTarget] minus clamp-released ids (chip tap, turn end + the
  /// user scrolled away): the chip outlives the clamp (GOAL §2).
  (String, String)? _clampTarget() {
    for (final entry in _turnWidgets()) {
      if (!_interactedWidgets.contains(entry.$1) &&
          !_dismissedWidgetChips.contains(entry.$1) &&
          !_releasedClamps.contains(entry.$1)) {
        return entry;
      }
    }
    return null;
  }

  /// The clamped follow target for a live widget, or null (follow the
  /// tail exactly as before): the scroll offset that keeps the widget's
  /// leading (top) edge inside the viewport — never fully past it (E2: a
  /// widget taller than the viewport keeps its top visible). Narrow
  /// viewports only (AC4); render-object offsets only (E4): history
  /// insertion above can never skew the math.
  double? _liveWidgetClampOffset() {
    if (MediaQuery.sizeOf(context).width >= kWideLayoutBreakpoint) {
      return null;
    }
    final target = _clampTarget();
    if (target == null) return null;
    final rowContext = _itemKeys[target.$2]?.currentContext;
    final row = rowContext?.findRenderObject();
    if (row is! RenderBox || !row.attached) return null;
    final position = _chatScrollController.position;
    final rowTop = row.localToGlobal(Offset.zero).dy;
    // ChatAnimatedList already reserves the 16px visual margin in topPadding;
    // adding it to this correction as well pushes the tile below the clamp
    // window after each animated insertion settles.
    final visibleTop = widget.showAppBar ? _glassHeaderExtent : 16.0;
    // This is a reversed transcript: increasing the offset moves an existing
    // row down. Use real render geometry rather than getOffsetToReveal's
    // physical viewport edge, which allowed the row beneath the header and
    // returned null until it had already disappeared above y=0.
    final scrollTarget = position.pixels + visibleTop - rowTop;
    if (scrollTarget <= 0) return null; // fully visible at the tail already
    return scrollTarget.clamp(0.0, position.maxScrollExtent).toDouble();
  }

  /// A touch anywhere on a live widget row is an interaction (AC3): the
  /// chip auto-hides and the clamp releases for that widget (E1: the
  /// targeting then falls back to an older live one).
  void _markWidgetInteracted(String widgetId) {
    if (_interactedWidgets.contains(widgetId)) return;
    setState(() => _interactedWidgets.add(widgetId));
  }

  /// The pinned bottom chip (GOAL §2): «✦ Open widget as app» while the
  /// newest current-turn widget is live and un-interacted; hidden on
  /// wide viewports (AC4). Tap opens it ephemerally through the host,
  /// falling back to scroll-to-widget when the surface has no ephemeral
  /// API.
  Widget? _buildWidgetOpenChip(BuildContext context) {
    if (MediaQuery.sizeOf(context).width >= kWideLayoutBreakpoint) {
      return null;
    }
    final target = _chipTarget();
    if (target == null) return null;
    final strings = FaChatStrings.of(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
        child: Material(
          key: const Key('fa-widget-open-chip'),
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () => _openChipTarget(target),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    strings.chatOpenWidgetAsApp,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.primary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  IconButton(
                    key: const Key('fa-widget-open-chip-dismiss'),
                    tooltip: strings.chatOpenWidgetAsAppDismiss,
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () =>
                        setState(() => _dismissedWidgetChips.add(target.$1)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Chip tap (AC3): opens ephemerally through the host when available,
  /// otherwise scrolls the widget row back into view; either way the
  /// clamp releases for that widget (GOAL §1).
  Future<void> _openChipTarget((String, String) target) async {
    final opener = widget.onOpenWidgetAsApp;
    var opened = false;
    if (opener != null) {
      for (final message in _lastSynced) {
        if (message.id != target.$2) continue;
        opened = await opener(_faMessageFromMetadata(message));
        break;
      }
    }
    if (!mounted) return;
    setState(() => _releasedClamps.add(target.$1));
    if (!opened) await _scrollToMessage(target.$2);
  }

  @override
  void dispose() {
    _syncDebounce?.cancel();
    // Going away with the panel open still ends its presentation run.
    if (_filesPanelOpen) FaChatHost.onFilesPanelChanged?.call(false);
    _chatScrollController.dispose();
    _unbindTrajectory();
    _unsubscribeFromService(widget.service);
    _chatController.dispose();
    _filesPanelReveal.dispose();
    super.dispose();
  }

  void _onServiceChanged(_FaChatServiceBinding binding) {
    if (!_isCurrentBinding(binding)) return;
    if (binding.deltaSync != null) {
      // gh-2668 delta mode: transcript changes arrive through the delta
      // stream; notifications here only carry the mirrored state (the
      // streaming flag, errors, history paging) — never a whole-list
      // resync.
      if (!_serviceStateMoved()) return;
      final wasStreaming = _isStreaming;
      _mirrorServiceState();
      _releaseClampOnStreamEnd(wasStreaming);
      if (mounted) setState(() {});
      _followTailIfPinned();
      return;
    }
    _scheduleDeferredSync(binding);
    if (!_serviceStateMoved()) return;
    final wasStreaming = _isStreaming;
    _mirrorServiceState();
    // gh-2651 diagnostic: ONE line per stream transition — the host
    // transcript count vs the rendered window, for the "history
    // vanishes mid-stream" triage (a list drop shows up as synced <
    // transcript at stream end).
    if (_isStreaming != wasStreaming && mounted) {
      debugPrint(
        'fa_chat: stream ${_isStreaming ? 'start' : 'end'} '
        'transcript=${widget.service.messages.length} '
        'synced=${_lastSynced.length}',
      );
    }
    _releaseClampOnStreamEnd(wasStreaming);
    if (mounted) setState(() {});
    // A "newer" state arriving while the user is parked at the bottom
    // is followed immediately — the tail rejoin clears it (issue #1159
    // AC2).
    _followTailIfPinned();
  }

  Future<void> _syncMessages(_FaChatServiceBinding binding) async {
    // gh-2668: the delta path owns the transcript when the host is a
    // FaChatDeltaSource — the legacy whole-list sync never runs there.
    if (!_isCurrentBinding(binding) || binding.deltaSync != null) return;
    if (binding.legacySyncing) {
      _scheduleDeferredSync(binding);
      return;
    }
    binding.legacySyncing = true;

    try {
      final newList = projectFaChatMessages(binding.service.messages);
      final gate = FaChatScreen.debugTranscriptSyncGate;
      if (gate != null) await gate(binding.service);
      if (!_isCurrentBinding(binding)) return;
      // The top banner's empty-session escape (issue #223) reads the
      // synced window; an emptiness flip must repaint it even when no
      // service field changed (the initial history sync notifies nobody).
      final emptinessFlipped = _lastSynced.isEmpty != newList.isEmpty;
      final followCounted = await _applyDiff(newList, binding);
      if (!_isCurrentBinding(binding)) return;
      _finishSync(binding, newList, followCounted, emptinessFlipped);
    } on Object catch (e, stack) {
      // _syncMessages runs from a Timer callback: an escape here is an
      // unhandled async error that repeats on every service notification
      // (the "Uncaught Error" console storm). Log it and REBASE the
      // synced mirror on the controller's actual list (gh-2651): a diff
      // that threw halfway left the controller mid-way (some inserts
      // applied, some not) — retrying from the pre-failure mirror would
      // re-diff from a baseline that no longer matches what renders,
      // permanently skipping/duplicating rows. Rebasing makes the next
      // sync reconstruct from the real rendered state.
      debugPrint('chat sync failed: $e\n$stack');
      if (_isCurrentBinding(binding)) {
        _lastSynced = List.of(_chatController.messages);
      }
    } finally {
      if (_isCurrentBinding(binding)) {
        binding.legacySyncing = false;
        _remeasureRevealPostFrame();
      }
    }
  }

  /// Post-diff bookkeeping: swap the synced mirror, repaint the counted
  /// pill / emptiness flip, re-arm turn widgets, prune jump anchors, and
  /// re-pin the tail when following.
  void _finishSync(
    _FaChatServiceBinding binding,
    List<Message> newList,
    bool followCounted,
    bool emptinessFlipped,
  ) {
    if (!_isCurrentBinding(binding)) return;
    _lastSynced = newList;
    if (followCounted && mounted) {
      setState(() {});
    }
    _rearmTurnWidgetIds();
    _rebuildChipShellIfTargetMoved();
    if (emptinessFlipped && mounted) setState(() {});
    // Drop jump anchors for ids the sync removed (edits rebuild ids).
    final liveIds = {for (final message in newList) message.id};
    _itemKeys.removeWhere((id, _) => !liveIds.contains(id));
    // The first completed sync was the history load — live inserts from
    // here on animate normally.
    _suppressInsertAnimations = false;
    _scrollToTailIfFollowing();
  }

  /// gh-2668 delta-path post-apply bookkeeping: O(turn) only — never a
  /// whole-transcript scan. Follow counting on appends, chip re-arm and
  /// jump-anchor pruning on structural shapes, tail re-pin always.
  void _finishDeltaSync(
    _FaChatServiceBinding binding, {
    bool counted = false,
    bool emptinessFlipped = false,
    bool structural = false,
  }) {
    final sync = binding.deltaSync;
    if (sync == null || !_ownsDeltaSync(binding, sync)) return;
    _lastSynced = sync.rowsView;
    if (counted && mounted) {
      setState(() => _follow = _follow.appended(1));
    }
    if (emptinessFlipped && mounted) setState(() {});
    // A new tail row may present a dynamic widget; in-place updates never
    // introduce a new widget id (re-presented widgets arrive as
    // append/batch).
    if (structural || counted) {
      _rearmTurnWidgetIds();
      _rebuildChipShellIfTargetMoved();
    }
    if (structural) {
      // Batch/reset swaps the row set: prune jump anchors for ids that
      // vanished (per-delta this set build is paid on structural shapes
      // only, never on the streaming path).
      final liveIds = {for (final message in _lastSynced) message.id};
      _itemKeys.removeWhere((id, _) => !liveIds.contains(id));
    }
    // The first completed sync was the history load — live inserts from
    // here on animate normally.
    _suppressInsertAnimations = false;
    _scrollToTailIfFollowing();
  }

  /// The widget chip lives outside the animated list: rebuild the shell
  /// when a sync changed its target (a new widget appeared, or the
  /// current one aged out of the turn).
  void _rebuildChipShellIfTargetMoved() {
    final chipId = _chipTarget()?.$1;
    if (chipId == _lastChipTargetId) return;
    _lastChipTargetId = chipId;
    if (mounted) setState(() {});
  }

  /// Copies the whole session transcript to the clipboard as plain text.
  Future<void> _copySession() async {
    await Clipboard.setData(
      ClipboardData(text: widget.service.transcriptMarkdown()),
    );
    if (mounted) {
      showFahSnack(
        context,
        FaChatStrings.of(context).chatCopiedToClipboard,
        duration: const Duration(seconds: 2),
      );
    }
  }

  Widget _buildChatBody(BuildContext context) {
    final strings = FaChatStrings.of(context);
    // Pinned history banners (issue #135): "Load earlier" at the top of
    // the loaded range, "Load newer" at the bottom (the page-down path
    // back to the live tail after deep paging). Older pages prefetch on
    // a deliberate approach to the oldest edge; the banner remains the
    // manual fallback/retry. Both show a spinner while a page is in
    // flight, and the older one turns into the terminal
    // "Beginning of session (1 of N)" once the top is reached (E6).
    final historyAbove = _historyAbove;
    // The transcript always scrolls beneath the same floating chrome.
    // Visual directions only change how those surfaces are painted.
    return _buildFloatingGlassChatBody(context, strings, historyAbove);
  }

  Widget _buildFloatingGlassChatBody(
    BuildContext context,
    FaChatStrings strings,
    int? historyAbove,
  ) {
    final tokens = FaDesignTokens.of(context);
    final duoRailWidth = FaDuoControlRail.widthOf(context);
    final transcript = _wrapTranscriptKeyboardDismiss(
      context,
      _buildTranscript(context),
    );
    final topOverlay = <Widget>[
      ?_buildErrorBanner(context, strings),
      ?widget.noticeBanner,
      ?_buildTopHistoryBanner(strings, historyAbove),
    ];
    final bottomOverlay = <Widget>[
      ?_buildWidgetOpenChip(context),
      if (_historyHasNewer) _buildNewerHistoryBanner(strings),
      if (_follow.isHeld && _follow.unseen > 0) _followLivePill(strings),
    ];
    Widget body = DropTarget(
      enable: widget.features.attachments,
      onDragEntered: (_) => setState(() => _dropHovering = true),
      onDragExited: (_) => setState(() => _dropHovering = false),
      onDragDone: _onDropDone,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            child: duoRailWidth == 0
                ? transcript
                : Padding(
                    padding: EdgeInsets.only(right: duoRailWidth),
                    child: SizedBox.expand(
                      key: const ValueKey('faChatDuoContentLane'),
                      child: transcript,
                    ),
                  ),
          ),
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: _glassHeaderExtent + 12,
            child: IgnorePointer(
              child: tokens.direction == FaVisualDirection.glass
                  ? const ProgressiveBlur(
                      key: ValueKey('faChatTopMelt'),
                      maxSigma: 8,
                      direction: ProgressiveBlurDirection.topToBottom,
                    )
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0, .68, 1],
                          colors: [
                            tokens.background.withValues(alpha: .96),
                            tokens.background.withValues(alpha: .78),
                            tokens.background.withValues(alpha: 0),
                          ],
                        ),
                      ),
                    ),
            ),
          ),
          Positioned(
            key: const ValueKey('faChatBottomEnvironmentFade'),
            left: 0,
            right: 0,
            bottom: 0,
            height: _glassComposerExtent + 4,
            child: IgnorePointer(
              child: tokens.direction == FaVisualDirection.glass
                  ? const ProgressiveBlur(
                      key: ValueKey('faChatBottomMelt'),
                      maxSigma: 8,
                      direction: ProgressiveBlurDirection.bottomToTop,
                    )
                  : DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          stops: const [0, .48, 1],
                          colors: [
                            tokens.background.withValues(alpha: 0),
                            tokens.background.withValues(alpha: .42),
                            tokens.background.withValues(alpha: .96),
                          ],
                        ),
                      ),
                    ),
            ),
          ),
          if (topOverlay.isNotEmpty)
            Positioned(
              top: (widget.showAppBar ? _glassHeaderExtent : 0) + 4,
              left: 0,
              right: duoRailWidth,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: topOverlay,
              ),
            ),
          if (bottomOverlay.isNotEmpty)
            Positioned(
              left: 0,
              right: duoRailWidth,
              bottom: _glassComposerExtent + 4,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: bottomOverlay,
              ),
            ),
          Positioned(
            left: 0,
            // The composer shares the transcript's usable lane on Duo; it
            // never stretches underneath the native control rail.
            right: duoRailWidth,
            bottom: 0,
            child: NotificationListener<SizeChangedLayoutNotification>(
              onNotification: _onGlassChromeResized,
              child: SizeChangedLayoutNotifier(
                child: SizedBox(
                  key: _glassComposerMeasureKey,
                  child: _buildComposer(context),
                ),
              ),
            ),
          ),
        ],
      ),
    );
    body = _wrapDropHighlight(body);
    return _wrapWallpaper(body);
  }

  // Issue #692 (friendly auth errors): an auth-expired service error
  // carries the raw CLI recovery hint plus the `[[auth-expired:…]]`
  // marker — render the friendly localized banner (with the host's
  // re-authorize action when wired) instead. Every other error keeps
  // the raw line below.
  Widget? _buildErrorBanner(BuildContext context, FaChatStrings strings) {
    final error = _error;
    if (error == null) return null;
    final expiredProvider = authExpiredProvider(error);
    if (expiredProvider == null) {
      return Material(
        color: Theme.of(context).colorScheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Icon(Icons.error, color: Theme.of(context).colorScheme.error),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  error,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onErrorContainer,
                  ),
                ),
              ),
              // Issue #869: one tap puts the full error on the
              // clipboard — errors are for pasting, not screenshots.
              FahErrorCopyButton(
                text: error,
                color: Theme.of(context).colorScheme.error,
              ),
            ],
          ),
        ),
      );
    }
    return _AuthExpiredBanner(
      strings: strings,
      error: error,
      providerId: expiredProvider,
      onAuthorize: widget.onAuthRecovery,
    );
  }

  bool _onGlassChromeResized(SizeChangedLayoutNotification notification) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _updateGlassChromeExtents();
    });
    return false;
  }

  void _updateGlassChromeExtents() {
    final header = _glassHeaderMeasureKey.currentContext?.size;
    final composer = _glassComposerMeasureKey.currentContext?.size;
    final headerExtent = header?.height ?? _glassHeaderExtent;
    final composerExtent = composer?.height ?? _glassComposerExtent;
    if ((headerExtent - _glassHeaderExtent).abs() < .5 &&
        (composerExtent - _glassComposerExtent).abs() < .5) {
      return;
    }
    setState(() {
      _glassHeaderExtent = headerExtent;
      _glassComposerExtent = composerExtent;
    });
  }

  /// The theme-pack wallpaper paints under the transcript; null keeps
  /// the stock opaque surface.
  Widget _wrapWallpaper(Widget body) {
    final wallpaper = widget.wallpaperBuilder;
    if (wallpaper == null) return body;
    return Stack(
      children: [
        Positioned.fill(child: Builder(builder: wallpaper)),
        Positioned.fill(child: body),
      ],
    );
  }

  /// Forwards a completed drop to the mounted composer through the bridge
  /// (files stage as chips, a text-only drop inserts at the cursor).
  void _onDropDone(DropDoneDetails details) {
    setState(() => _dropHovering = false);
    final handler = _dropBridge.handler;
    if (handler == null) return;
    unawaited(handler(details.files, details.rawText));
  }

  @override
  Widget build(BuildContext context) {
    final isWide = MediaQuery.sizeOf(context).width >= kWideLayoutBreakpoint;
    final fileBrowserBuilder = widget.features.fileBrowser
        ? _fileBrowserBuilder
        : null;
    final headerActions = _buildHeaderActions(
      isWide,
      fileBrowserBuilder,
      filesPanelOpen: _filesPanelOpen,
    );
    final glass =
        FaDesignTokens.of(context).direction == FaVisualDirection.glass;
    final body = _buildBody(isWide, fileBrowserBuilder);
    final scaffold = Scaffold(
      key: _scaffoldKey,
      endDrawer: _buildEndDrawer(isWide, fileBrowserBuilder),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final filesPanelWidth = _liveFilesPanelWidth(constraints.maxWidth);
          // The header's right inset follows the SAME reveal as the
          // docked slot: the floating header glides with the panel's
          // boundary (the sidebar's smooth-boundary behavior) instead of
          // snapping when the panel's target flag flips.
          return AnimatedBuilder(
            animation: _filesPanelReveal,
            builder: (context, _) {
              final reveal = _filesPanelRevealValue;
              final panelCapable =
                  isWide && fileBrowserBuilder != null && filesPanelWidth > 0;
              final slotMounted = panelCapable && _filesPanelMounted;
              return Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(child: body),
                  // Narrow trajectory owns the whole chrome — the chat's
                  // floating header must not stack above it (owner).
                  if (widget.showAppBar && !(!isWide && _showTrajectory))
                    Positioned(
                      top: 0,
                      left: 0,
                      // Use THIS center Stack's width, never the full window:
                      // the app sidebar can make those constraints very different.
                      right: slotMounted ? filesPanelWidth * reveal : 0,
                      child: _buildFloatingGlassHeader(isWide, headerActions),
                    ),
                  if (widget.showAppBar &&
                      !(!isWide && _showTrajectory) &&
                      FaDuoControlRail.isActive(context))
                    _buildDuoFloatingRail(
                      headerActions,
                      slotMounted ? filesPanelWidth * reveal : 0,
                      showBack:
                          widget.onBack != null ||
                          (!isWide && Navigator.canPop(context)),
                    ),
                ],
              );
            },
          );
        },
      ),
    );
    if (!glass || BackdropGroup.of(context) != null) return scaffold;
    return BackdropGroup(child: scaffold);
  }

  /// The adaptive header's action list (issue #225): the list IS the
  /// priority order and demotion removes from the tail, so the pinned
  /// streaming stop comes first (never demoted — E2), then the secondary
  /// actions (trajectory, copy, the host's ✦ and Apps widgets) that
  /// yield on tight widths. Files sits LAST — the rightmost slot — and
  /// hides while the docked panel is open (toggle-as-part-of-panel, the
  /// chats-sidebar collapse/expand pattern): the visible toggle becomes
  /// the panel band's leading X, so the header never renders a second
  /// close-looking control for an open surface. On narrow layouts the
  /// entry stays — the end drawer has no band X of its own.
  List<FaHeaderAction> _buildHeaderActions(
    bool isWide,
    WidgetBuilder? fileBrowserBuilder, {
    required bool filesPanelOpen,
  }) {
    final strings = FaChatStrings.of(context);
    return [
      ?_streamingStopAction(strings),
      // One adaptive Trajectory action on every form factor. Wide pushes
      // the master-detail route; narrow swaps the body in place. The
      // adaptive header demotes it into ⋮ when the width runs out.
      if (widget.features.trajectory)
        FaHeaderAction(
          icon: !isWide && _showTrajectory
              ? Icons.chat_bubble_outline
              : Icons.timeline,
          label: !isWide && _showTrajectory
              ? TrajectoryStrings.of(context).switcherChat
              : strings.chatTrajectoryTooltip,
          onPressed: () {
            if (isWide) {
              _openTrajectoryRoute();
            } else {
              setState(() => _showTrajectory = !_showTrajectory);
            }
          },
        ),
      if (widget.features.copyTranscript)
        FaHeaderAction(
          icon: Icons.copy_outlined,
          label: strings.chatCopySessionTooltip,
          onPressed: _copySession,
        ),
      ..._hostHeaderActions(),
      if (fileBrowserBuilder != null && !(isWide && filesPanelOpen))
        FaHeaderAction(
          key: const ValueKey('faChatFilesAction'),
          icon: Icons.folder_outlined,
          label: strings.chatFilesTooltip,
          onPressed: _openFiles,
        ),
    ];
  }

  /// The pinned streaming stop — never demoted (E2).
  FaHeaderAction? _streamingStopAction(FaChatStrings strings) => _isStreaming
      ? FaHeaderAction(
          icon: Icons.stop,
          label: strings.chatAbortTooltip,
          onPressed: widget.service.abort,
          pinned: true,
        )
      : null;

  /// The host's dynamic-messages affordance (issue #102: the ✦ button)
  /// and apps-collapse toggle (issue #224: the Apps icon), rendered
  /// exactly as the host styles them, demotable into the ⋮ menu.
  List<FaHeaderAction> _hostHeaderActions() {
    final dynamicMessagesButton = FaChatHost.dynamicMessagesButtonBuilder?.call(
      context,
      widget.service,
    );
    final appsToggleButton = FaChatHost.appsToggleButtonBuilder?.call(
      context,
      widget.service,
    );
    return [
      if (dynamicMessagesButton != null)
        FaHeaderAction.widget(
          widget: dynamicMessagesButton.widget,
          label: dynamicMessagesButton.label,
          onPressed: dynamicMessagesButton.onPressed,
        ),
      if (appsToggleButton != null)
        FaHeaderAction.widget(
          widget: appsToggleButton.widget,
          label: appsToggleButton.label,
          onPressed: appsToggleButton.onPressed,
        ),
    ];
  }

  /// Narrow + trajectory swaps Chat ⇄ Trajectory in an IndexedStack
  /// (PopScope closes the trajectory page first); everything else is the
  /// body row with the optional files side panel.
  Widget _buildBody(bool isWide, WidgetBuilder? fileBrowserBuilder) {
    if (!isWide && widget.features.trajectory) return _buildNarrowBody();
    return _buildBodyRow(isWide, fileBrowserBuilder);
  }

  Widget _buildNarrowBody() {
    return PopScope(
      canPop: !_showTrajectory,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _showTrajectory = false);
      },
      child: IndexedStack(
        index: _showTrajectory ? 1 : 0,
        children: [
          _buildChatBody(context),
          Padding(
            padding: EdgeInsets.only(
              // While the trajectory page is visible the chat's floating
              // header is GONE (owner: stacked duplicate headers) — its
              // extent must not reserve space either.
              top: widget.showAppBar && !_showTrajectory
                  ? _glassHeaderExtent
                  : 0,
            ),
            // The measured glass header extent INCLUDES the SafeArea the
            // floating header consumed. TrajectoryScreen's own Scaffold
            // SafeArea must not apply that top inset a second time — on a
            // phone that painted the status bar twice and opened a giant
            // gap between the chat chrome and the trajectory page. The
            // embedded pane also skips the macOS traffic-light clearance:
            // it starts below the chat header, which already cleared the
            // traffic lights. The pushed standalone route keeps both.
            child: MediaQuery.removePadding(
              context: context,
              // Header hidden → the trajectory's OWN SafeArea applies.
              removeTop: !_showTrajectory,
              child: TrajectoryScreen(
                controller: _trajectory,
                loaded: _trajectoryLoaded,
                clearsTopChrome: false,
                scope: TrajectoryProjectionScope(
                  above: widget.service.historyAboveCount,
                  below: widget.service.historyBelowCount,
                  total: widget.service.historyTotalCount,
                ),
                onRecordActivate: (record) =>
                    widget.service.jumpToMessage(record.recordId),
                onClose: () => setState(() => _showTrajectory = false),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBodyRow(bool isWide, WidgetBuilder? fileBrowserBuilder) {
    return LayoutBuilder(
      builder: (context, constraints) => AnimatedBuilder(
        animation: _filesPanelReveal,
        builder: (context, _) {
          final filesPanelWidth = _liveFilesPanelWidth(constraints.maxWidth);
          // The reveal only plays on open/close; width drags land at 1.0.
          final reveal = _filesPanelRevealValue;
          final panelMounted =
              _filesPanelMounted &&
              isWide &&
              fileBrowserBuilder != null &&
              filesPanelWidth > 0;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _buildChatBody(context)),
              if (panelMounted)
                // The docked slot mirrors the shell's presented-surface
                // reveal: the slot's WIDTH animates (0 → full) while the
                // card inside keeps its final size — the browser must not
                // reflow mid-flight — and the pane slides in from the
                // window's right edge with the sidebar's duration+curve.
                SizedBox(
                  key: const ValueKey('faChatFilesPanel'),
                  width: filesPanelWidth * reveal,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      ClipRect(
                        child: OverflowBox(
                          alignment: Alignment.centerRight,
                          minWidth: filesPanelWidth,
                          maxWidth: filesPanelWidth,
                          child: SizedBox(
                            width: filesPanelWidth,
                            child: IgnorePointer(
                              ignoring: reveal < .02,
                              child: Opacity(
                                opacity: reveal,
                                child: Transform.translate(
                                  offset: Offset(
                                    filesPanelWidth * (1 - reveal),
                                    0,
                                  ),
                                  // The panel sits FLUSH against the
                                  // transcript (no divider): the band's
                                  // glass edge and the resize handle carry
                                  // the seam. The scope carries the docked
                                  // panel's close intent — the band's own X
                                  // (left of the search capsule) closes the
                                  // panel; the header hides its Files entry
                                  // while the panel is open.
                                  child: Stack(
                                    children: [
                                      Positioned.fill(
                                        child: Builder(
                                          builder: (context) {
                                            final panel = FaFilesPanelScope(
                                              closePanel: _closeFilesPanel,
                                              child: fileBrowserBuilder(
                                                context,
                                              ),
                                            );
                                            final duoRailWidth =
                                                FaDuoControlRail.widthOf(
                                                  context,
                                                );
                                            if (duoRailWidth == 0) return panel;
                                            // Only the wide docked slot
                                            // reaches the physical edge. The
                                            // narrow Drawer owns a SafeArea;
                                            // insetting its builder as well
                                            // would subtract this lane twice.
                                            return Padding(
                                              key: const ValueKey(
                                                'duoFilesContentLane',
                                              ),
                                              padding: EdgeInsets.only(
                                                right: duoRailWidth,
                                              ),
                                              child: panel,
                                            );
                                          },
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      // The shared pane handle, CENTERED on the panel edge
                      // (the slot's left line) — the grip straddles the
                      // seam like the sidebar divider's does. Kept outside
                      // the reveal's ClipRect so the hit surface can reach
                      // 8px into the transcript; drags stay live the whole
                      // flight (width drags are never animated).
                      Positioned(
                        left: -8,
                        top: 0,
                        bottom: 0,
                        width: 16,
                        child: IgnorePointer(
                          ignoring: reveal < .02,
                          child: FaPaneResizeHandle(
                            key: const ValueKey('faChatFilesPanelResizeHandle'),
                            onDragUpdate: (dx) {
                              final desired = _clampFilesPanelWidth(
                                _filesPanelWidth - dx,
                                constraints.maxWidth,
                              );
                              if (desired == _filesPanelWidth) {
                                return;
                              }
                              setState(() => _filesPanelWidth = desired);
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// The friendly auth-expired error banner (issue #692): when the
/// service error carries the `[[auth-expired:<id>]]` marker, the chat's
/// error line renders this — a localized session-expired notice plus
/// the cleaned provider message (marker and dead `(CLI: …)` hint
/// stripped by [authExpiredDisplayText]) and, when the host wired
/// [FaChatScreen.onAuthRecovery], the re-authorize action — instead of
/// the raw redirect/CLI text.
class _AuthExpiredBanner extends StatelessWidget {
  const _AuthExpiredBanner({
    required this.strings,
    required this.error,
    required this.providerId,
    required this.onAuthorize,
  });

  final FaChatStrings strings;
  final String error;
  final String providerId;
  final FaAuthRecoveryCallback? onAuthorize;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final detail = authExpiredDisplayText(error);
    return Material(
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Icon(Icons.key_off, color: colors.error),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    strings.chatAuthExpiredBannerTitle,
                    style: TextStyle(
                      color: colors.onErrorContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    strings.chatAuthExpiredBannerBody(providerId),
                    style: TextStyle(color: colors.onErrorContainer),
                  ),
                  if (detail.isNotEmpty)
                    Text(
                      detail,
                      style: TextStyle(
                        color: colors.onErrorContainer,
                        fontSize: 12,
                      ),
                    ),
                ],
              ),
            ),
            // Issue #869: copy carries the RAW error verbatim — the
            // friendly text derives from it, the raw payload is what a
            // bug report needs.
            FahErrorCopyButton(text: error, color: colors.error),
            if (onAuthorize != null) ...[
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: () => onAuthorize?.call(providerId),
                child: Text(strings.chatAuthExpiredBannerAction),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
