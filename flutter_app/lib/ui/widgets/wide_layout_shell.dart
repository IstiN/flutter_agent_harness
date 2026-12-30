import 'dart:async';

import 'package:path/path.dart' as p;

import 'package:fa/apps/app_tile_host.dart';
import 'package:fa/apps/apps_store.dart';
import 'package:fa/apps/manifest_i18n.dart';
import 'package:fa/services/host_balance.dart';
import 'package:fa/services/product_config_loader.dart';
import 'package:fa/apps/js_app_engine.dart' show JsAppEngine;
import 'package:fa/apps/js_app_navigation.dart';
import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/network/device_display.dart';
import 'package:fa/network/network_mode.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa/network/device_connector_service.dart';
import 'package:fa/network/device_dm_session_host.dart';
import 'package:fa/panels/panel_app.dart';
import 'package:fa/panels/panel_messaging.dart';
import 'package:fa/panels/panel_registry.dart';
import 'package:fa/panels/panel_store.dart';
import 'package:fa/sandbox/env_factory.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/cloud/drive_sync_wiring.dart';
import 'package:fa/services/drive/drive_panel_controller.dart';
import 'package:fa/services/ext/extension_boot.dart' show kProductExtensions;
import 'package:fa/services/upload.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/app_log.dart';
import 'package:fa/services/asr_service.dart';
import 'package:fa/services/speech_service.dart';
import 'package:fa/services/flutter_session_manager.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/launcher_layout_store.dart';
import 'package:fa/services/project_mount_flow.dart';
import 'package:fa/services/session_ui_prefs_store.dart';
import 'package:fa/services/session_names_store.dart';

import 'package:fa/ui/activity/activity_surface.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa/ui/widgets/product_rail.dart';
import 'package:fa/ui/apps/app_launcher_controller.dart';
import 'package:fa/ui/apps/files_presentation_panel.dart';
import 'package:fa/ui/apps/messenger_app_panel.dart';
import 'package:fa/ui/widgets/folder_avatar.dart';
import 'package:fa/ui/widgets/host_session_expired_gate.dart';
import 'package:fa/ui/network/devices_page.dart';
import 'package:fa/ui/widgets/messenger_nav_rail.dart';
import 'package:fa/ui/widgets/messenger_section_header.dart';
import 'package:fa/ui/chats/chat_list_controller.dart';
import 'package:fa/ui/chats/chat_list_entry.dart';
import 'package:fa/ui/chats/chat_list_stores.dart';
import 'package:fa/ui/chats/local_chat_list_adapter.dart';
import 'package:fa/ui/chats/network_inbox_adapter.dart';
import 'package:fa/ui/chats/networks_list_panel.dart';
import 'package:fa/ui/chats/network_inbox_http_adapter.dart';
import 'package:fa/ui/network/join_sheet.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa/ui/widgets/boot_oversize_notice.dart';
import 'package:fa/ui/widgets/sidebar_sessions_list.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:url_launcher/url_launcher.dart' as url_launcher;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show
        ExecutionEnv,
        FaProductConfig,
        LocalDriveStore,
        FaProductLogoClickKind,
        FaProductRailBalance,
        FaProductRailBrand,
        FaProductRailApp,
        FaProductRailLink,
        FaProductRailSessionFilters,
        SessionMetadata,
        isSubagentSession;

export 'package:fa/ui/widgets/fa_route_header.dart'
    show faAppBar, faIsMacOSDesktop;

import 'wide_layout_shell_app_panels.dart';
import 'wide_layout_shell_networks.dart';
import 'wide_layout_shell_panels.dart';
import 'wide_layout_shell_presentation.dart';
import 'wide_layout_shell_session_actions.dart';
import 'wide_layout_shell_session_lifecycle.dart';
import 'wide_layout_shell_narrow.dart';
import 'wide_layout_shell_presentation_surface.dart';
import 'wide_layout_shell_sidebar.dart';
import 'wide_layout_shell_settings.dart';
import 'wide_layout_shell_drive.dart';

typedef ServiceConfig = ({AgentService service, AgentConfig config});

/// The responsive messenger shell: phones get a conversation list with
/// Chats / Activity / Apps bottom navigation; wider layouts get a collapsible
/// sidebar beside one selected center surface. Session state and actions are
/// shared by both forms.
class WideLayoutShell extends StatefulWidget {
  const WideLayoutShell({
    super.key,
    required this.manager,
    this.registry,
    this.lastConnectionStore,
    this.sessionNamesStore,
    this.layoutStore,
    this.appsStore,
    this.uploadPicker,
    this.asr,
    this.asrTranscriber,
    this.audioControllerFactory,
    this.videoControllerFactory,
    this.tileEngineFactory,
    this.sessionPrefsStore,
    this.networkMode,
    this.networkSessions,
    this.chatPinStore,
    this.chatReadCursorStore,
    this.networkInboxAdapter,
    this.localChatAdapterFactory,
    this.driveStore,
  });

  final FlutterSessionManager manager;
  final ProviderRegistry? registry;
  final LastConnectionStore? lastConnectionStore;
  final SessionNamesStore? sessionNamesStore;
  final LauncherLayoutStore? layoutStore;

  /// Internal: shared across the wide_layout_shell facade files.
  final AppsStore? appsStore;
  final UploadPicker? uploadPicker;
  final AsrApi? asr;
  final AsrTranscriber? asrTranscriber;
  final SandboxAudioControllerFactory? audioControllerFactory;
  final SandboxVideoControllerFactory? videoControllerFactory;
  final TileEngineFactory? tileEngineFactory;

  /// Per-parent expand/collapse persistence for the sessions tree (issue
  /// #426). Null → the shell lazily loads one from the shared env.
  final SessionUiPrefsStore? sessionPrefsStore;

  /// Network mode (issue #955): when both are provided, the brand header
  /// carries the Local | Network mode chip — the entry into the network
  /// surface. Null (tests, non-network hosts) keeps the classic header.
  final NetworkModeController? networkMode;
  final NetworkSessionManager? networkSessions;

  /// Focused chat-list seams; production loads per-account stores from the
  /// shared env and uses the unavailable aggregate adapter until HTTP lands.
  final ChatPinStore? chatPinStore;
  final ChatReadCursorStore? chatReadCursorStore;
  final NetworkInboxAdapter? networkInboxAdapter;

  /// Optional host/test projection seam. The default reads real live and
  /// persisted sessions; injected sources must preserve that contract.
  final LocalChatListSource Function()? localChatAdapterFactory;

  /// The drive slot's persistent store seam (gh-2573): the controller
  /// mounts over this [LocalDriveStore] instead of the platform default
  /// ([resolvePersistentDriveStore] — the app sandbox, IndexedDB-backed
  /// on web). Tests inject a deterministic store; hosts never do.
  final Future<LocalDriveStore>? driveStore;

  @override
  State<WideLayoutShell> createState() => WideLayoutShellState();
}

/// The sessions sidebar's resize handle (tests find it by this key).
const Key kSidebarDragHandleKey = ValueKey('sidebar-drag-handle');

/// Projects the same persisted sessions as the Local panel, marking sessions
/// loaded in [manager] live and every persisted-but-closed session offline.
/// Manager notifications cover create/open/close/delete and drive the device
/// roster's merge/retract PATCHes.
@visibleForTesting
DeviceChatSessionSource createDeviceChatSessionSource(
  FlutterSessionManager manager, {
  ChatListController? chatList,
}) => CallbackDeviceChatSessionSource(
  changes: _DeviceChatSessionChanges(manager, chatList),
  loader: () async {
    final sessions = await _loadDeviceChatSessions(manager);
    if (chatList == null) return sessions;
    // Cold start (PR #2190 review): until the controller's FIRST listing
    // completes the visible corpus is UNKNOWN, not empty — publishing the
    // filtered (empty) projection here would retract EVERY previously
    // published session on every sibling device and re-publish them when
    // the load lands. Unknown corpus → unfiltered projection, never
    // retract on unknown.
    if (!chatList.localLoadedOnce) return sessions;
    // The publisher must not resurrect the Local panel's hidden, unpersisted
    // live placeholders. The controller is the canonical visible corpus.
    // Subagent sessions are NEVER exposed as DM targets (owner feedback on
    // PR #2190): they ride their parent chat, mirroring
    // groupLocalSessionFolders' isSubagent skip.
    final visibleIds = chatList.localEntries
        .where((entry) => !entry.isSubagent)
        .map((entry) => entry.id.value)
        .toSet();
    return [
      for (final session in sessions)
        if (visibleIds.contains(session.id)) session,
    ];
  },
  metadataLoader: chatList == null
      ? null
      : () async => [
          for (final entry in chatList.localEntries)
            if (!entry.isSubagent)
              (
                id: entry.id.value,
                title:
                    entry.title == entry.id.value || entry.title.trim().isEmpty
                    ? deviceSessionPreviewTitle(entry.preview)
                    : entry.title,
                snippet: deviceSessionPreviewTitle(entry.preview),
                path: entry.folderPath,
                lastActivity: entry.lastActivity ?? entry.createdAt,
              ),
        ],
  activityLoader: () async => [
    for (final session in manager.sessions)
      (id: session.id, busy: session.service.isStreaming),
  ],
  retractedSessionIdsLoader: () async => {
    ...await _loadDeviceSubagentSessionIds(manager),
    // Cold/in-memory children may not have a persisted header yet; the
    // canonical Local projection still carries their explicit marker.
    ...?chatList?.localEntries
        .where((entry) => entry.isSubagent)
        .map((entry) => entry.id.value),
  },
);

/// Manager/list changes plus every managed service's run notifications.
/// Listeners are attached only while the connector observes this source, so
/// disposing the connector also detaches the per-session subscriptions.
final class _DeviceChatSessionChanges extends ChangeNotifier {
  _DeviceChatSessionChanges(this._manager, this._chatList);

  final FlutterSessionManager _manager;
  final ChatListController? _chatList;
  final _busyByService = <AgentService, bool>{};
  var _attached = false;

  @override
  void addListener(VoidCallback listener) {
    final start = !hasListeners;
    super.addListener(listener);
    if (start && !_attached) {
      _attached = true;
      _manager.addListener(_onManagerChanged);
      _chatList?.addListener(notifyListeners);
      _syncServices();
    }
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!_attached || hasListeners) return;
    _attached = false;
    _manager.removeListener(_onManagerChanged);
    _chatList?.removeListener(notifyListeners);
    for (final service in _busyByService.keys) {
      service.removeListener(_onServiceChanged);
    }
    _busyByService.clear();
  }

  void _onManagerChanged() {
    _syncServices();
    notifyListeners();
  }

  void _onServiceChanged() {
    var activityChanged = false;
    for (final entry in _busyByService.entries) {
      final busy = entry.key.isStreaming;
      if (busy == entry.value) continue;
      _busyByService[entry.key] = busy;
      activityChanged = true;
    }
    // Token/message notifications are not roster changes. Only the run
    // boundary should trigger a fresh persisted-session probe + PATCH.
    if (activityChanged) notifyListeners();
  }

  void _syncServices() {
    final current = _manager.sessions.map((session) => session.service).toSet();
    final previous = _busyByService.keys.toSet();
    for (final service in previous.difference(current)) {
      service.removeListener(_onServiceChanged);
      _busyByService.remove(service);
    }
    for (final service in current.difference(previous)) {
      _busyByService[service] = service.isStreaming;
      service.addListener(_onServiceChanged);
    }
  }
}

Future<Set<String>> _loadDeviceSubagentSessionIds(
  FlutterSessionManager manager,
) async {
  final persisted = await manager.listPersistedSessions();
  return {
    for (final metadata in persisted)
      if (isSubagentSession(metadata)) metadata.id,
  };
}

Future<List<DeviceChatSession>> _loadDeviceChatSessions(
  FlutterSessionManager manager,
) async {
  final persisted = await manager.listPersistedSessions();
  // Subagent transcripts are internal machinery (the Local panel hides
  // them too) — they must never become remote DM targets: the owner
  // address routes to the TOP-LEVEL session, so a published subagent row
  // would DM the wrong conversation (owner feedback).
  final subagentIds = <String>{
    for (final metadata in persisted)
      if (isSubagentSession(metadata)) metadata.id,
  };
  // Persisted-but-closed chats are first-class roster rows. The service
  // chunks large patches, so there is no live-only/recent-50 truncation.
  final sessions = <String, DeviceChatSession>{
    for (final metadata in persisted)
      if (!subagentIds.contains(metadata.id))
        metadata.id: (id: metadata.id, live: false),
  };
  // Include a just-created live row even if its first disk listing has not
  // landed yet; loaded sessions always override their persisted offline row.
  for (final session in manager.sessions) {
    if (subagentIds.contains(session.id)) continue;
    sessions[session.id] = (id: session.id, live: true);
  }
  return sessions.values.toList(growable: false);
}

enum WideShellSection { chats, local, devices, activity, apps, drive, settings }

/// Internal: shared across the wide_layout_shell facade files.
class WideLayoutShellState extends State<WideLayoutShell>
    with TickerProviderStateMixin {
  /// Internal: shared across the wide_layout_shell facade files.
  static const collapsedSidebarWidth = 96.0;

  /// Internal: shared across the wide_layout_shell facade files.
  static const sidebarCollapseDuration = Duration(milliseconds: 200);

  /// The presented-surface reveal: JS apps AND Files dock in the right
  /// pane through one animated entrance/exit (~200ms, FaMotion ease) —
  /// never an instant pop.
  static const _presentationRevealDuration = Duration(milliseconds: 200);

  /// Fallback width for a floating presentation, which overlays the chat
  /// instead of sharing the wide row's available space.
  static const _defaultPresentationWidth = 340.0;

  /// The user-sized presentation slot. Until [presentationWidthManuallyResized]
  /// is set, a docked presentation instead takes half of the actual row space
  /// left by the rail, sidebar and panel docks.
  double presentationWidth = _defaultPresentationWidth;
  bool presentationWidthManuallyResized = false;

  /// Lets panel part-extensions update this [State] without calling the
  /// protected [setState] member outside the concrete state subclass.
  void updateShell(VoidCallback update) => setState(update);

  /// Internal: shared across the wide_layout_shell facade files.
  bool sidebarCollapsed = false;

  /// Originating session id remembered when opening a `voice-*` session via
  /// [openSessionById], used as a fallback parent for the header back button
  /// if header metadata lacks an explicit `parent`.
  String? voiceReturnSessionId;

  /// The chats-list state saved when a Duo app presentation auto-collapsed
  /// the sidebar (null = no auto-collapse in flight). A manual toggle during
  /// the presentation clears it, so closing never fights the user's latest
  /// intent.
  bool? sidebarStateBeforePresentation;

  /// Whether the chat's docked files panel is driving a presentation run
  /// (the [FaChatHost] `onFilesPanelChanged` hook). See
  /// [_onChatFilesPanelChanged].
  bool chatFilesPanelActive = false;

  /// Internal: shared across the wide_layout_shell facade files.
  WideShellSection section = WideShellSection.chats;

  /// Internal: shared across the wide_layout_shell facade files.
  SettingsCategory settingsCategory = SettingsCategory.providersModels;

  /// The Apps section's nested Navigator — registered on [FaChatHost] so
  /// JS apps open inside the shell instead of replacing the whole screen.
  final GlobalKey<NavigatorState> appsNavigatorKey =
      GlobalKey<NavigatorState>();

  /// On-disk sessions (newest first) backing the sidebar's persisted tail —
  /// reloaded whenever the manager changes (create/open/close).
  List<SessionMetadata> persistedSessions = const [];

  /// A settled drive pull: the open chat re-reads its file so another
  /// device's messages appear without a page reload (owner: «в другом окне
  /// ничего не появилось» — the pull ran, the open chat kept its own copy).
  StreamSubscription<void>? _remoteContentSub;

  /// Session ids whose «no metadata» skip was already logged.
  final Set<String> _noMetadataLogged = {};

  /// The CLI-written `session_info` names for [persistedSessions] (and the
  /// live ones sharing their ids), reloaded together with the metadata.
  Map<String, String> _jsonlNames = const {};

  /// Lazily loaded session-title store when the host did not inject one
  /// (the wide shell's boot path doesn't) — powers custom titles + rename.
  SessionNamesStore? namesStore;
  SessionNamesStore? _listenedNamesStore;

  /// Internal: shared across the wide_layout_shell facade files.
  late final ChatListController chatController;

  /// Internal: shared across the wide_layout_shell facade files.
  late final ActivityController activityController;

  /// Internal: shared across the wide_layout_shell facade files.
  late final AppLauncherController appLauncherController;

  /// Live host balance behind the rail `balance` entry (see
  /// [ProductRailBalanceRow]); the refresh no-ops when the profile declares
  /// no host connection, and stock profiles declare no entry at all.
  ///
  /// gh-2719 follow-up: the token comes from the session manager
  /// ([NetworkSessionManager.ensureFreshJwt], which pulls the host bridge
  /// when the adopted access token expired) instead of re-reading raw host
  /// storage. That keeps the rail off the 401-every-30s loop against an
  /// expired token and lets a 401 trigger one forced re-read.
  late final HostBalanceController hostBalance = _buildHostBalance();

  HostBalanceController _buildHostBalance() {
    final sessions = widget.networkSessions;
    if (sessions == null) return HostBalanceController();
    return HostBalanceController(
      ensureToken: sessions.ensureFreshJwt,
      refreshToken: sessions.refreshAccountJwt,
    );
  }

  final TextEditingController activitySearchController =
      TextEditingController();

  /// Internal: shared across the wide_layout_shell facade files.
  late final AppsStore appsStore;

  /// Internal: shared across the wide_layout_shell facade files.
  MessengerAppPresentation? appPresentation;

  /// The drive slot's controller (gh-2573) — created lazily from the
  /// product scope, null (and the whole slot hidden) for stock Fa.
  /// Internal: shared across the wide_layout_shell facade files.
  DrivePanelController? driveController;

  /// In-flight async creation of [driveController] (the persistent store
  /// resolves before the controller exists). Internal: shared across the
  /// wide_layout_shell facade files.
  Future<void>? driveControllerWarmup;

  /// Internal: mounts the drive slot's controller once its async creation
  /// lands (the persistent store resolves first — gh-2573). Lives on the
  /// State — not the facade extension — so the reveal can go through
  /// setState (protected to the State class).
  void mountDriveController(DrivePanelController controller) {
    setState(() {
      driveController = controller;
    });
  }

  /// gh-2608 E3: the boot extension load completed (success or failure) —
  /// rebuild so `ensureDriveController` re-resolves the drive slot. This is
  /// the ONLY trigger for the post-load re-resolve: the slot's first
  /// creation may have resolved null while the staged-index fetch + engine
  /// start were still in flight, and nothing else schedules a rebuild.
  /// A still-absent provider re-hides the slot (BR1/BR2, warmup cleared).
  void _onProductExtensionsLoaded() {
    if (mounted) setState(() {});
  }

  /// gh-2620: panel registry changes rebuild the dock slots.
  void _onPanelsChanged() {
    _syncPanelMessageTargets();
    if (mounted) setState(() {});
  }

  /// gh-2620: a closed panel's messaging target drops with it — the next
  /// post to that app resolves typed `target-not-open` (AC10's offline
  /// state). Runs on every registry change (close, toggle, swap
  /// displacement, single-mode eviction, the AC9 fence).
  void _syncPanelMessageTargets() {
    final openIds = panelRegistry.placements.values
        .map((placement) => placement.appId)
        .toSet();
    for (final id in panelMessages.registeredIds.toList()) {
      if (!openIds.contains(id)) panelMessages.unregister(id);
    }
    for (final id in panelEngines.keys.toList()) {
      if (!openIds.contains(id)) panelEngines.remove(id);
    }
  }

  /// Wires the geometry store once the active service's env exists; also
  /// re-wires when the active service changes (account switch), loading
  /// that identity's persisted panel geometry (AC9 namespace fence).
  Future<void> _wirePanelStore() async {
    final service = widget.manager.active?.service;
    if (service == null) return;
    panelRegistry.attachStore(PanelStore(service.env));
    await panelRegistry.restore();
    // Legacy persisted `voice_chat` dock placements are migrated to the
    // presented-app path (the Voice Chat app now lives in the shared app
    // presentation pipeline, not the gh-2620 panel registry).
    if (panelRegistry.placementFor(voiceChatPanelAppId) != null) {
      panelRegistry.close(voiceChatPanelAppId);
    }
  }

  /// The env-rooted identity the panel caches were built against (null =
  /// nothing cached yet). Sign-out/account switch changes it — the AC9
  /// fence then closes every JSR panel and clears the caches, so a
  /// re-docked app rebuilds against the NEW service (a cached
  /// [JsrPanelApp] captures the old `AgentService` at construction).
  String? _panelIdentityKey;

  /// gh-2620 AC9 session fence, run on every active-service change
  /// (review T2: the old fence ran only on full sign-out, so a DIRECT
  /// account switch kept the old identity's panel running, and the
  /// sign-out path left the cached panel apps alive for re-docking).
  /// Embedded Flutter panels stay — they re-resolve identity from the
  /// product session.
  void _fencePanelIdentity() {
    final service = widget.manager.active?.service;
    final key = service?.env.cwd;
    // A non-null equal key is the steady state; a null key (sign-out)
    // always fences — it must never read as "unchanged" just because no
    // fence ran before it.
    if (key != null && key == _panelIdentityKey) return;
    _panelIdentityKey = key;
    // The JSR panel ids before the clears — their messaging targets must
    // drop with the fence (embedded modules keep theirs).
    final jsrIds = <String>{...panelEngines.keys, ...panelJsrApps.keys};
    panelRegistry.closeAllJsr();
    // Dispose the cached JSR apps with the fence (embedded Flutter panels
    // stay — their instances carry no identity-captured service): unmount
    // releases what the app owns, and the maps must not resurrect the
    // old-identity instances on the next dock.
    for (final app in panelApps.values.whereType<JsrPanelApp>()) {
      app.unmount();
    }
    panelApps.removeWhere((_, app) => app is JsrPanelApp);
    panelJsrApps.clear();
    panelEngines.clear();
    for (final id in jsrIds) {
      panelMessages.unregister(id);
    }
  }

  /// Every launched app stays mounted until its explicit Close action.
  /// Minimizing or opening another app only changes the active presentation;
  /// each [MessengerAppPresentation.viewKey] preserves its JS runtime while
  /// the IndexedStack moves between visible and offstage hosts.
  final List<MessengerAppPresentation> runningApps = [];

  /// gh-2620: the panel registry behind the left/right dock slots (rail
  /// `app` entries, the `jsr.fa.panels` bridge, the `open_app` dock arg).
  /// Stock shells never open a panel — the slots render nothing.
  final PanelRegistry panelRegistry = PanelRegistry();

  /// Mounted panel apps per id: rebuilds reuse the same [PanelApp]
  /// instance so collapse/reveal never remounts the app (AC3).
  final Map<String, PanelApp> panelApps = {};

  /// Resolved JSR app infos per rail-app id (cached for the slot build).
  final Map<String, JsAppInfo> panelJsrApps = {};

  /// gh-2620 inter-panel messaging: the host-side router between open
  /// panel apps (`jsr.fa.panels.post/onMessage` + the embedded
  /// [PanelMessaging] twin).
  final PanelMessageHub panelMessages = PanelMessageHub();

  /// Live engines of open JSR panel apps (the `panels.message` delivery
  /// handle — re-armed on every engine reload via [JsAppView.onEngine]).
  final Map<String, JsAppEngine> panelEngines = {};

  /// The permissions store behind docked JSR apps (loaded lazily).
  AppPermissionsStore? panelPermissionsStore;

  /// The native Files presentation — a parallel of [appPresentation]:
  /// the same right-pane surface flow, real (non-JS) content. Exactly one
  /// presentation is on screen at a time; opening either replaces the
  /// other.
  FilesAppPresentation? filesPresentation;

  /// Drives the presented surface's entrance/exit. Content fields above
  /// swap instantly; this controller animates the pane's geometry.
  late final AnimationController presentationReveal = AnimationController(
    vsync: this,
    duration: _presentationRevealDuration,
    value: 0,
  );

  /// Bumped on every present/dismiss so a close animation that completes
  /// after a NEW surface opened never clears the new content.
  int presentationEpoch = 0;

  /// Whether any presented content is mounted (mid-animation included).
  bool get presentationMounted =>
      appPresentation != null || filesPresentation != null;

  /// Internal: shared across the wide_layout_shell facade files.
  ChatListEntry? activeNetworkEntry;
  late bool _networkInboxEnabled;

  /// Internal: shared across the wide_layout_shell facade files.
  bool narrowChatRouteVisible = false;

  /// Internal: shared across the wide_layout_shell facade files.
  Route<void>? narrowChatRoute;
  bool? _wasNarrow;

  /// Internal: shared across the wide_layout_shell facade files.
  bool narrowActivityDetailVisible = false;

  /// The Local section's open folder (cwd, '' = Personal; null = the
  /// folder list). Shell-owned so it survives section switches and sidebar
  /// collapse, like the chats panel's drill-down directory.
  String? localFolderId;

  /// The chats sidebar's NETWORKS surface (Telegram pattern): when open,
  /// the SIDEBAR swaps to [ChatNetworksPanel] — the identity globe's
  /// networks strip with the in-place channel drill-down, in the same slot
  /// the Local drill-down uses. The message column keeps the chat.
  /// Section switches close it, like a route pop.
  bool networksSurfaceOpen = false;

  /// The host-only channels policy (gh-2391 addendum 5): a branded build
  /// with `channels: "host-only"` has no Networks surface at all.
  bool get networksVisible => !ProductConfigScope.of(context).hostOnlyChannels;

  /// The app-scope device connector (issue #2062 chunk 16): ONE upstream
  /// socket shared by every device surface (AC1). Created eagerly at boot
  /// for a signed-in shell (and on later sign-in), never for shells without
  /// network wiring; the service self-starts/stops on the manager's JWT flips.
  /// Claimed per process ([DeviceConnectorService.claimShared]): a device
  /// surface outside this shell (a standalone NetworkHomePage) reuses it
  /// rather than dialing a second upstream under one device (contract §10).
  DeviceConnectorService? _deviceConnector;

  /// The [NetworkSessionManager]-bound connector, created on first use.
  DeviceConnectorService get devicesConnector {
    assert(
      widget.networkSessions != null,
      'the DEVICES surface requires networkSessions',
    );
    final sessions = widget.networkSessions!;
    return _deviceConnector ??= DeviceConnectorService.claimShared(
      sessions,
      () => DeviceConnectorService(
        sessionManager: sessions,
        chatSessionSource: createDeviceChatSessionSource(
          widget.manager,
          chatList: chatController,
        ),
        dmSessionHost: FlutterDeviceDmSessionHost(widget.manager),
        deviceNamePrompt: (defaultName) async {
          if (!mounted) return null;
          // The connector starts before the Devices route is opened. Anchor
          // first enrollment at the root overlay on both desktop and mobile.
          final rootContext = Navigator.of(
            context,
            rootNavigator: true,
          ).context;
          return showDeviceEnrollmentNameDialog(
            rootContext,
            defaultName: defaultName,
          );
        },
        // Enrollment/keychain/WS failures surface in the app log — the
        // connector has no other voice on this surface.
        onLog: (line) => AppLog.i('devices', line),
        // The `who` of a traced link loss: a socket that died while the
        // app was suspended was closed by the OS, not by the relay.
        appLifecycleState: () => WidgetsBinding.instance.lifecycleState,
      ),
    )..start();
  }

  /// Lazily built resolver for folders' well-known icon files (cached
  /// per folder in memory).
  FolderIconResolver? _folderIconResolver;

  /// Internal: shared across the wide_layout_shell facade files.
  FolderIconResolver get folderIcons =>
      _folderIconResolver ??= FolderIconResolver(widget.manager.env);
  String? _chatAccountKey;

  /// Lazily loaded sessions-tree prefs (issue #426) when the host did not
  /// inject one — per-parent expand/collapse survives an app restart.
  SessionUiPrefsStore? _uiPrefs;

  /// The sessions sidebar's width (issue #426 item 4): user-resizable via
  /// a drag handle on its divider, clamped to the store's
  /// [SessionUiPrefsStore.minSidebarWidth]..[maxSidebarWidth] and
  /// persisted through the prefs store. Starts at a compact desktop
  /// messenger width of 260 until a stored width loads.
  double sidebarWidth = 260;

  /// True while the sidebar divider is mid-drag: the collapse animation
  /// is suppressed so the width tracks the pointer 1:1.

  /// Whether we're on macOS desktop (traffic lights float over content).
  static bool get isMacOS =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

  /// The session whose open is in flight (see [SidebarSessionsList
  /// .pendingSessionId]) — cleared once the manager's active slot catches
  /// up with the attach broadcast.
  String? pendingOpenId;

  /// The ONE selected id every row compares against: the click's pending
  /// id wins while in flight, then the SW's live id (hosted), then the
  /// manager's active slot (local). Pending is REPLACEMENT, not additive —
  /// exactly one row can ever be highlighted. A pending id whose row is no
  /// longer loaded or persisted never masks the manager's active session
  /// (remote/local deletion can remove the row while an open is pending).
  String? get selectedSessionId {
    final pending = pendingOpenId;
    if (pending != null &&
        (widget.manager.hostedLiveId.value == pending ||
            _selectionRowExists(pending))) {
      return pending;
    }
    return widget.manager.hostedLiveId.value ?? widget.manager.active?.id;
  }

  bool _selectionRowExists(String id) {
    if (widget.manager.sessions.any((session) => session.id == id)) {
      return true;
    }
    return persistedSessions.any((metadata) => metadata.id == id);
  }

  Map<String, String> _networkNames() {
    final manager = widget.networkSessions;
    if (manager == null) return const {};
    return {
      for (final network in manager.wallet.networks.entries)
        network.key: network.value.name,
    };
  }

  LocalChatListSource _makeLocalChatAdapter() {
    final factory = widget.localChatAdapterFactory;
    if (factory != null) return factory();
    return LocalChatListAdapter(
      manager: widget.manager,
      sessionInfoNames: _jsonlNames,
      readPersistedNames: false,
      namesStore: widget.sessionNamesStore ?? namesStore,
      titleBuilder: (id, createdAt, isSubagent) {
        if (!mounted) return id;
        final shortId = id.length > 8 ? id.substring(0, 8) : id;
        if (isSubagent) {
          return context.l10n.sidebarSubagentTitle(shortId);
        }
        return derivedSessionTitle(context, id: id, createdAt: createdAt);
      },
    );
  }

  void _subscribeToNamesStore() {
    final store = widget.sessionNamesStore ?? namesStore;
    if (identical(store, _listenedNamesStore)) return;
    _listenedNamesStore?.removeListener(_onNamesChanged);
    _listenedNamesStore = store;
    store?.addListener(_onNamesChanged);
  }

  void _onNamesChanged() {
    unawaited(_refreshChatProjection());
    // The centered header shows the same live display name as the list.
    if (mounted) setState(() {});
  }

  void _onNetworkSessionsChanged() {
    chatController.updateNetworkNames(_networkNames());
    final manager = widget.networkSessions;
    final enabled = networksVisible && manager?.hasAccount == true;
    if (enabled && !_networkInboxEnabled) {
      // Sign-in after boot: bring the device online without waiting for
      // the Devices page to be opened.
      // ignore: unused_local_variable — eager creation starts the service.
      final connector = devicesConnector;
    }
    if (widget.networkInboxAdapter == null && enabled != _networkInboxEnabled) {
      _networkInboxEnabled = enabled;
      unawaited(
        chatController.replaceNetworkAdapter(
          enabled ? NetworkInboxHttpAdapter(sessionManager: manager!) : null,
        ),
      );
    }
    unawaited(_ensureChatStores());
    // gh-2620 AC9: the session fence — sign-out/account switch closes
    // every JSR panel (embedded flutter panels stay; they re-resolve
    // identity from the product session), clears the cached panel apps
    // (a cached JsrPanelApp captures the old AgentService) and re-wires
    // the geometry store to the new identity's namespace (a sign-out
    // no-ops).
    _fencePanelIdentity();
    unawaited(_wirePanelStore());
    if (mounted) setState(() {});
  }

  Future<void> _refreshChatProjection() async {
    if (!mounted) return;
    await chatController.replaceLocalAdapter(_makeLocalChatAdapter());
  }

  Future<void> _ensureChatStores() async {
    final network = widget.networkSessions;
    final key = network?.accountLogin ?? 'local';
    if (widget.chatPinStore != null && widget.chatReadCursorStore != null) {
      _chatAccountKey = key;
      return;
    }
    final env = widget.manager.active?.service.env;
    if (env == null) return;
    final pins =
        widget.chatPinStore ?? await ChatPinStore.load(env, accountId: key);
    final reads =
        widget.chatReadCursorStore ??
        await ChatReadCursorStore.load(env, accountId: key);
    if (!mounted || key != _chatAccountKey && _chatAccountKey != null) return;
    _chatAccountKey = key;
    chatController.replaceStores(pinStore: pins, readCursorStore: reads);
  }

  bool _persistedReloadScheduled = false;
  bool _persistedReloadRunning = false;
  bool _persistedReloadQueued = false;
  Completer<void>? _persistedReloadCompleter;

  void _onManagerChanged() {
    _subscribeToActiveService();
    // A single open/switch emits several manager notifications in a row.
    // Coalesce the expensive listing/projection refresh into one microtask
    // instead of running the whole pipeline per notification.
    if (!_persistedReloadScheduled) {
      _persistedReloadScheduled = true;
      scheduleMicrotask(() {
        _persistedReloadScheduled = false;
        if (!mounted) return;
        unawaited(reloadPersistedSessions());
      });
    }
    unawaited(_ensureNamesStore());
    unawaited(_ensureChatStores());
    unawaited(_ensureUiPrefs());
    // gh-2620 AC9 (review T2): the fence rides EVERY active-service
    // change, not only the full sign-out — a direct account switch must
    // not keep the old identity's panel apps cached or running.
    _fencePanelIdentity();
    unawaited(_wirePanelStore());
    if (pendingOpenId != null &&
        widget.manager.hostedLiveId.value == pendingOpenId) {
      pendingOpenId = null; // the broadcast landed — the live id took over
    }
    if (mounted) setState(() {});
  }

  /// Refreshes the sidebar's persisted-sessions tail from disk.
  ///
  /// Issue #2053: the listing rides the manager's single-flight pass (the
  /// chat-list adapter shares it), and names come from the lazily-known
  /// snapshot — ZERO name-probe window reads here. The bounded background
  /// fill ([FlutterSessionManager.warmSessionNames]) lands the CLI /rename
  /// names after the first frame and repaints through the manager
  /// listener; this method then runs again and picks them up. The visible
  /// ListView rows — not this whole-corpus reload — request the lazy fill.
  Future<void> reloadPersistedSessions() {
    if (_persistedReloadRunning) {
      // Coalesce callers onto the in-flight runner; the runner performs one
      // follow-up pass when a caller landed mid-pass (post-delete freshness).
      _persistedReloadQueued = true;
      return _persistedReloadCompleter!.future;
    }
    _persistedReloadRunning = true;
    final completer = Completer<void>();
    _persistedReloadCompleter = completer;
    () async {
      try {
        do {
          _persistedReloadQueued = false;
          await _reloadPersistedSessionsPass();
        } while (_persistedReloadQueued);
        completer.complete();
      } on Object catch (error, stack) {
        completer.completeError(error, stack);
      } finally {
        _persistedReloadRunning = false;
        _persistedReloadCompleter = null;
      }
    }();
    return completer.future;
  }

  Future<void> _reloadPersistedSessionsPass() async {
    final all = await widget.manager.listPersistedSessions();
    final names = widget.manager.knownSessionNames;
    if (!mounted) return;
    final pending = pendingOpenId;
    if (pending != null &&
        !widget.manager.sessions.any((session) => session.id == pending) &&
        !all.any((metadata) => metadata.id == pending)) {
      // The row vanished while its open was pending (delete/remote eviction):
      // stop pinning the selection to an absent id.
      pendingOpenId = null;
    }
    final changed =
        !_samePersistedSessions(persistedSessions, all) ||
        !_sameNames(_jsonlNames, names);
    if (!changed) return;
    setState(() {
      persistedSessions = all;
      _jsonlNames = names;
    });
    // The row list and the active transcript must settle from the SAME
    // fresh snapshot: refreshing the projection in the background left
    // the deleted row/preview visible while the center already switched
    // to the fallback session.
    await _refreshChatProjection();
  }

  static bool _samePersistedSessions(
    List<SessionMetadata> previous,
    List<SessionMetadata> next,
  ) {
    if (identical(previous, next)) return true;
    if (previous.length != next.length) return false;
    for (var i = 0; i < previous.length; i++) {
      if (!_sameSessionMetadata(previous[i], next[i])) return false;
    }
    return true;
  }

  static bool _sameSessionMetadata(SessionMetadata a, SessionMetadata b) =>
      a.id == b.id &&
      a.path == b.path &&
      a.cwd == b.cwd &&
      a.createdAt == b.createdAt &&
      a.lastUpdatedAt == b.lastUpdatedAt &&
      a.lastMessageAt == b.lastMessageAt &&
      a.sizeBytes == b.sizeBytes &&
      a.parentSessionPath == b.parentSessionPath &&
      _sameStringDynamicMap(a.metadata, b.metadata);

  static bool _sameStringDynamicMap(
    Map<String, dynamic>? a,
    Map<String, dynamic>? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key) || b[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  static bool _sameNames(Map<String, String> a, Map<String, String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  /// The host path of the current project mount (null = Personal / no mount).
  String? get mountedPath {
    final env = widget.manager.active?.service.env;
    if (env == null) return null;
    return currentMountedPath(env);
  }

  /// Effective project path for the active session. A live folder mount is
  /// authoritative: the session's origin cwd still describes the sandbox it
  /// came from, while the user is now working in the mounted host project.
  String? get _sessionFolderPath {
    final mounted = mountedPath?.trim();
    if (mounted != null && mounted.isNotEmpty) return mounted;
    final service = widget.manager.active?.service;
    final cwd =
        service?.currentSessionCwd ??
        service?.env.cwd ??
        widget.manager.env.cwd;
    return cwd.isEmpty ? null : cwd;
  }

  /// Chip label: basename of the live mounted project, else the active
  /// session's origin folder. No real folder means the personal sandbox.
  String sessionFolderLabel() {
    final cwd = _sessionFolderPath;
    if (cwd != null) {
      final name = p.basename(cwd);
      if (name.isNotEmpty && name != '/' && name != '.') return name;
    }
    return context.l10n.sessionFolderPersonal;
  }

  /// Display name of the selected local/hosted session. Custom UI names win,
  /// then the CLI's session_info name, then the same derived title used by
  /// the conversation list. No generic application-name placeholder.
  String sessionDisplayTitle() {
    final active = widget.manager.active;
    if (active == null) return context.l10n.wideChatFallbackTitle;
    final names = widget.sessionNamesStore ?? namesStore;
    final custom = names?.titleFor(active.id)?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    final jsonl = _jsonlNames[active.id]?.trim();
    if (jsonl != null && jsonl.isNotEmpty) return jsonl;
    final entry = chatController.localEntryFor(active.id);
    if (entry != null && entry.isSubagent) return entry.title;
    return derivedSessionTitle(
      context,
      id: active.id,
      createdAt: active.createdAt,
    );
  }

  /// Whether the active session has a real project folder (drives the
  /// chip icon color: indigo when bound to a folder, dim when personal).
  bool get sessionHasFolder {
    final cwd = _sessionFolderPath;
    if (cwd == null) return false;
    final name = p.basename(cwd);
    return name.isNotEmpty && name != '/' && name != '.';
  }

  /// The absolute mailbox address another Fa instance uses to deliver an
  /// `agent_message` to this session over the shared messaging fabric.
  /// Falls back to a placeholder when the service hasn't materialized its
  /// session id yet (e.g. the placeholder home before the user connects).
  String mailboxAddress(AgentService? service) {
    final id = service?.currentSessionId;
    if (id == null || id.isEmpty) return '—';
    return '$id/main';
  }

  /// Loads the session-title store from the shared env when the host did
  /// not inject one — custom titles and the rename action need it.
  Future<void> _ensureNamesStore() async {
    if (widget.sessionNamesStore != null || namesStore != null) return;
    final service = widget.manager.active?.service;
    if (service == null) return;
    final store =
        service.namesStoreOverride ??
        await SessionNamesStore.shared(service.env);
    if (!mounted) return;
    setState(() => namesStore = store);
    activityController.updateNamesStore(store);
    _subscribeToNamesStore();
    unawaited(_refreshChatProjection());
  }

  /// Loads the sessions-tree prefs store from the shared env when the
  /// host did not inject one (issue #426).
  Future<void> _ensureUiPrefs() async {
    if (widget.sessionPrefsStore != null || _uiPrefs != null) return;
    final prefs = await SessionUiPrefsStore.load(widget.manager.env);
    if (!mounted) return;
    setState(() {
      _uiPrefs = prefs;
      final stored = prefs.sidebarWidth;
      if (stored != null) {
        sidebarWidth = stored.clamp(
          SessionUiPrefsStore.minSidebarWidth,
          SessionUiPrefsStore.maxSidebarWidth,
        );
      }
    });
  }

  String? _lastReadSessionId;
  int _lastReadMarkCount = -1;

  void _scheduleActiveSessionRead() {
    // Microtask coalescing: initState subscribes before chatController exists
    // and one open/switch emits several notifications in a row.
    scheduleMicrotask(() {
      if (!mounted) return;
      _markActiveSessionReadNow();
    });
  }

  void _markActiveSessionReadNow() {
    if (!mounted) return;
    final active = widget.manager.active;
    if (active == null) return;
    final count = active.service.messages.length;
    if (active.id == _lastReadSessionId && count == _lastReadMarkCount) {
      return;
    }
    _lastReadSessionId = active.id;
    _lastReadMarkCount = count;
    unawaited(chatController.markLocalSessionRead(active.id, count));
  }

  static String? _serviceModelKey(AgentService? service) =>
      service == null ? null : '${service.providerKind}/${service.modelId}';

  /// True when the newest transcript row is a user/assistant bubble. Tool
  /// records and system notices advance the raw cursor space but add no
  /// visible unread row, so they need no read-cursor write of their own.
  static bool _hasVisibleTailMessage(AgentService? service) {
    final messages = service?.messages;
    if (messages == null || messages.isEmpty) return false;
    final last = messages.last;
    if (last.role != 'user' && last.role != 'assistant') return false;
    return last.content.trim().isNotEmpty;
  }

  /// Rebuilds on run boundaries and real message/model changes.
  /// ChatScreen owns partial-token rendering; rebuilding the whole shell and
  /// reloading every persisted preview for each token only multiplies disk
  /// and JSON work without improving the visible transcript. Tool-availability
  /// and configuration notifications with identical messages/model must not
  /// trigger a full sidebar listing + projection rebuild.
  void _onServiceChanged() {
    final active = widget.manager.active;
    final service = active?.service;
    final streaming = service?.isStreaming ?? false;
    final runBoundary = _lastServiceStreaming != streaming;
    _lastServiceStreaming = streaming;
    final count = service?.messages.length ?? 0;
    final modelKey = _serviceModelKey(service);
    final messagesChanged = count != _lastServiceMessageCount;
    final modelChanged = modelKey != _lastServiceModelKey;
    final activeChanged = active?.id != _lastReadSessionId;
    _lastServiceMessageCount = count;
    _lastServiceModelKey = modelKey;
    // The open chat is being read as it streams: keep its read cursor moving
    // (throttled) so the sidebar never shows a phantom unread badge for the
    // transcript on screen.
    if (activeChanged || (messagesChanged && _hasVisibleTailMessage(service))) {
      _scheduleActiveSessionRead();
    }
    if (streaming && !runBoundary) return;
    if (!messagesChanged && !modelChanged && !runBoundary) return;
    if (!streaming && runBoundary) {
      // Leaving a run persisted new records: drop the one-second listing
      // cache once and advance the active read mark. Opening/config
      // notifications must not invalidate the cache (the previous code ran
      // a full 500-file scan for every non-streaming service notify).
      widget.manager.invalidateListing();
      _scheduleActiveSessionRead();
    }
    unawaited(_refreshChatProjection());
    if (mounted) setState(() {});
  }

  /// Shell-owned live voice controllers, ONE per main session: a voice call
  /// launched from a session stays bound to that session's [AgentService]
  /// (its own main agent, mailbox `<sessionId>/voice` and call history) and
  /// keeps running while another session is active — two sessions' voice
  /// agents can be live at once and message each other. The overlay renders
  /// only the active session's controller.
  final Map<String, VoiceLiveService> _voiceLives = {};
  final Map<String, FlutterManagedSession> _voiceLiveSessions = {};
  String? _voiceLiveActiveId;

  /// Native Voice Chat panel registry: one voice agent per main session,
  /// roster navigation and per-agent call state for the docked panel.
  final VoiceAgentsHub voiceAgentsHub = VoiceAgentsHub();

  /// Live voice controller of the ACTIVE session (null when none).
  VoiceLiveService? get voiceLive =>
      _voiceLiveActiveId == null ? null : _voiceLives[_voiceLiveActiveId];

  /// The service we're currently listening to (for model-change rebuilds).
  AgentService? _listenedService;
  bool? _lastServiceStreaming;
  int _lastServiceMessageCount = 0;
  String? _lastServiceModelKey;

  void _bindVoiceLive(FlutterManagedSession? session) {
    // Dispose controllers whose main session is gone (closed/deleted).
    final liveIds = {for (final s in widget.manager.sessions) s.id};
    for (final id in _voiceLives.keys.toList()) {
      if (liveIds.contains(id)) continue;
      _voiceLives.remove(id)?.dispose();
      _voiceLiveSessions.remove(id);
      voiceAgentsHub.remove(id);
    }
    if (session == null) {
      _voiceLiveActiveId = null;
      return;
    }
    _voiceLiveActiveId = session.id;
    _voiceLiveFor(session);
  }

  /// The shell-owned live voice controller for [session] (one per main
  /// session; reused while the session object is unchanged).
  VoiceLiveService _voiceLiveFor(FlutterManagedSession session) {
    final existing = _voiceLives[session.id];
    if (existing != null &&
        identical(_voiceLiveSessions[session.id], session)) {
      return existing;
    }
    existing?.dispose();
    _voiceLiveSessions[session.id] = session;
    final live = VoiceLiveService(service: session.service, asr: widget.asr);
    _voiceLives[session.id] = live;
    if (voiceAgentsHub.entry(session.id) != null) {
      voiceAgentsHub.register(
        sessionId: session.id,
        title: voiceAgentTitle(session.id),
        folder: voiceAgentFolder(session.id),
        service: live,
        agentService: session.service,
      );
    }
    return live;
  }

  /// Display title for a voice agent's main session (same precedence as
  /// [sessionDisplayTitle], generalized to any local session id).
  String voiceAgentTitle(String sessionId) {
    final names = widget.sessionNamesStore ?? namesStore;
    final custom = names?.titleFor(sessionId)?.trim();
    if (custom != null && custom.isNotEmpty) return custom;
    final jsonl = _jsonlNames[sessionId]?.trim();
    if (jsonl != null && jsonl.isNotEmpty) return jsonl;
    final folder = voiceAgentFolder(sessionId);
    if (folder.isNotEmpty) return folder;
    final entry = chatController.localEntryFor(sessionId);
    if (entry != null && entry.title.trim().isNotEmpty) return entry.title;
    final createdAt = widget.manager.sessions
        .where((s) => s.id == sessionId)
        .firstOrNull
        ?.createdAt;
    return derivedSessionTitle(context, id: sessionId, createdAt: createdAt);
  }

  /// Project-folder basename of [sessionId]'s main session, when it is
  /// bound to a real folder (empty string = personal/unbound).
  String voiceAgentFolder(String sessionId) {
    final session = widget.manager.sessions
        .where((s) => s.id == sessionId)
        .firstOrNull;
    final cwd = session?.service.currentSessionCwd ?? session?.service.env.cwd;
    if (cwd == null || cwd.trim().isEmpty) return '';
    final name = p.basename(cwd);
    if (name == '/' || name == '.' || name.isEmpty) return '';
    return name;
  }

  /// Registers/selects the voice agent for [sessionId] and opens the native
  /// Voice Chat app as a normal presented app — the SAME app chrome and
  /// behaviour as every other app (minimize/full/pin/close/overflow in the
  /// header, Duo rail, running-apps dock, quick apps). It is a native
  /// Flutter body, not a JSR app.
  void openVoiceChatPanelFor(String sessionId) {
    if (!mounted) return;
    var resolvedId = sessionId;
    // A subagent session (including a persisted voice-call child opened
    // from Recent Voice Sessions) is NOT a main session and must never be
    // registered as a voice agent; resolve its parent main session instead.
    final entry = chatController.localEntryFor(sessionId);
    if (entry?.isSubagent ?? false) {
      final parentId = entry?.parentId;
      if (parentId == null) return;
      resolvedId = parentId;
    }
    final session = widget.manager.sessions
        .where((s) => s.id == resolvedId)
        .firstOrNull;
    if (session == null) return;
    final live = _voiceLiveFor(session);
    voiceAgentsHub.register(
      sessionId: session.id,
      title: voiceAgentTitle(session.id),
      folder: voiceAgentFolder(session.id),
      service: live,
      agentService: session.service,
    );
    unawaited(_presentVoiceChatApp(session));
  }

  JsAppInfo get _voiceChatAppInfo => JsAppInfo(
    id: voiceChatPanelAppId,
    name: processL10n().voiceChatAppName,
    description: processL10n().voiceChatAppDescription,
    icon: '🎙️',
    nameText: LocalizedText.parse('Voice Chat', const {
      'en': 'Voice Chat',
      'ru': 'Голосовой чат',
    }),
    declaredPermissions: AppPermissions.fromJson(const {}),
  );

  /// Presents the native Voice Chat app through the presentation pipeline
  /// shared with JSR apps, inheriting its chrome and behaviour 1:1.
  Future<void> _presentVoiceChatApp(FlutterManagedSession session) async {
    if (!mounted) return;
    panelRegistry.closeDock(PanelDock.right);
    final samePanel = panelRegistry.placementFor(voiceChatPanelAppId);
    if (samePanel != null) panelRegistry.close(voiceChatPanelAppId);
    final app = _voiceChatAppInfo;
    setState(() {
      if (section == WideShellSection.apps &&
          FaDuoControlRail.widthOf(context) > 0) {
        section = WideShellSection.chats;
      }
      final current = appPresentation;
      if (current?.app.id == app.id) {
        current!.fullScreen = isNarrow;
      } else {
        current?.fullScreen = false;
        filesPresentation = null;
        final existing = runningApps
            .where((presentation) => presentation.app.id == app.id)
            .firstOrNull;
        final presentation =
            existing ??
            MessengerAppPresentation(
              app: app,
              service: session.service,
              appService: session.service,
              permissionsStore: AppPermissionsStore(
                session.service.env,
                const {},
              ),
              nativeBody: (_) => buildVoiceChatPanelView(),
              panelSecondaryMenuLabel: processL10n().voiceChatVoiceModelsMenu,
              panelSecondaryMenuIcon: FaIconThemeData().resolve(
                FaSemanticIcon.tune,
              ),
              onPanelSecondaryMenu: openVoiceChatModelsSettings,
            );
        if (existing == null) runningApps.add(presentation);
        presentation.fullScreen = isNarrow;
        appPresentation = presentation;
      }
    });
    presentSurface();
  }

  /// Opens the Voice Chat app for the active chat session without
  /// starting a call (used by the launcher's Voice Chat tile).
  void openVoiceChatForActiveSession() {
    final active = widget.manager.active;
    if (active == null) return;
    _openVoiceChatFor(active);
  }

  void _openVoiceChatFor(FlutterManagedSession active) {
    final entry = chatController.localEntryFor(active.id);
    final parent = _voiceParentOf(entry);
    if (parent != null) {
      openVoiceChatPanelFor(parent.id);
      return;
    }
    if (_isSubagentEntry(entry)) {
      // No loaded parent: keep the current roster; never register the
      // child as an agent.
      unawaited(_presentVoiceChatApp(active));
      return;
    }
    openVoiceChatPanelFor(active.id);
  }

  /// Empty-state CTA in the Voice Chat panel: registers the active chat
  /// session's voice agent, opens the panel and starts its call.
  void startVoiceForActiveSession() {
    final active = widget.manager.active;
    if (active == null) return;
    _startVoiceFor(active);
  }

  void _startVoiceFor(FlutterManagedSession active) {
    final entry = chatController.localEntryFor(active.id);
    final parent = _voiceParentOf(entry);
    if (parent != null) {
      startVoiceForActiveSessionFor(parent);
      return;
    }
    if (!_isSubagentEntry(entry)) startVoiceForActiveSessionFor(active);
  }

  FlutterManagedSession? _voiceParentOf(ChatListEntry? entry) {
    final parentId = entry?.parentId;
    if (parentId == null) return null;
    return widget.manager.sessions.where((s) => s.id == parentId).firstOrNull;
  }

  bool _isSubagentEntry(ChatListEntry? entry) => entry?.isSubagent ?? false;

  void startVoiceForActiveSessionFor(FlutterManagedSession active) {
    final live = _voiceLiveFor(active);
    openVoiceChatPanelFor(active.id);
    if (!live.isActive) unawaited(live.toggle());
  }

  void _subscribeToActiveService() {
    final activeSession = widget.manager.active;
    final active = activeSession?.service;
    _bindVoiceLive(activeSession);
    if (active == _listenedService) return;
    _listenedService?.removeListener(_onServiceChanged);
    _listenedService = active;
    _lastServiceStreaming = active?.isStreaming ?? false;
    _lastServiceMessageCount = active?.messages.length ?? 0;
    _lastServiceModelKey = _serviceModelKey(active);
    active?.addListener(_onServiceChanged);
    if (active != null) _scheduleActiveSessionRead();
  }

  @override
  void initState() {
    super.initState();
    widget.manager.addListener(_onManagerChanged);
    widget.networkSessions?.addListener(_onNetworkSessionsChanged);
    panelRegistry.addListener(_onPanelsChanged);
    unawaited(_wirePanelStore());
    // gh-2608 E3: the drive slot re-resolves when the boot extension load
    // lands — see _onProductExtensionsLoaded.
    kProductExtensions.addListener(_onProductExtensionsLoaded);
    _subscribeToActiveService();
    _subscribeToNamesStore();
    // The network chat projection starts in `didChangeDependencies`: a
    // host-only product (`channels: host-only`) hides every Networks surface
    // by contract (gh-2391 addendum 5), and an account alone used to start the
    // projection anyway — the chat list opened on «Network chats are
    // unavailable» with a dead retry. The product config lives in an
    // InheritedWidget, so it is unreadable during `initState`.
    _networkInboxEnabled = false;
    activityController = ActivityController(
      manager: widget.manager,
      namesStore: widget.sessionNamesStore ?? namesStore,
    );
    appLauncherController = AppLauncherController();
    appsStore = widget.appsStore ?? AppsStore(widget.manager.env);
    if (loadInjectedProductConfig().railBalance != null) {
      unawaited(hostBalance.refresh());
      hostBalance.startAutoRefresh();
    }
    chatController = ChatListController(
      localAdapter: _makeLocalChatAdapter(),
      pinStore:
          widget.chatPinStore ?? ChatPinStore.inMemory(accountId: 'local'),
      readCursorStore:
          widget.chatReadCursorStore ??
          ChatReadCursorStore.inMemory(accountId: 'local'),
      networkAdapter:
          widget.networkInboxAdapter ??
          (_networkInboxEnabled
              ? NetworkInboxHttpAdapter(sessionManager: widget.networkSessions!)
              : null),
      networkNames: _networkNames(),
    );
    unawaited(chatController.load());
    // The device connector is a NETWORK-MODE lifecycle service, not a
    // Devices-page one: other machines see this device's sessions (and can
    // DM it later) only while its socket lives, so start it at shell boot
    // whenever signed in — the Devices surface shares this instance. Create
    // it AFTER the canonical chat controller so its metadata source is ready.
    if (_networkInboxEnabled) {
      // ignore: unused_local_variable — eager creation starts the service.
      final connector = devicesConnector;
    }
    unawaited(reloadPersistedSessions());
    unawaited(_ensureNamesStore());
    unawaited(_ensureChatStores());
    unawaited(_ensureUiPrefs());
    // Issue #381: boot skipped an oversized last-active session — say so
    // instead of the old silent swap; windowed open stays on the sidebar.
    showBootOversizeNotice(
      context,
      manager: widget.manager,
      names: widget.sessionNamesStore,
      onOpen: (metadata) => openPersistedSession(metadata),
    );
    jsAppPanelPresenter = _presentJsApp;
    jsAppDockPresenter = presentDockedJsApp;
    FaChatHost.jsAppNavigatorKey = appsNavigatorKey;
    FaChatHost.revealJsApps = _revealApps;
    FaChatHost.revealActiveChat = revealActiveChat;
    FaChatHost.openSession = openSessionById;
    FaChatHost.onFilesPanelChanged = _onChatFilesPanelChanged;
    // `task*` tool tiles get a jump chip per subagent they name.
    FaChatHost.subagentOpener = (context, id) => openSubagentById(id);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The profile's `panels: "single"` pins the registry to one dock on
    // any viewport (gh-2620 AC5 config path — I3 in the first review).
    final mode = ProductConfigScope.of(context).panelMode;
    if (panelRegistry.mode != mode) panelRegistry.mode = mode;
    _syncNetworkInboxEnabled();
    _watchRemoteContent();
    final narrow = isNarrow;
    final wasNarrow = _wasNarrow;
    _wasNarrow = narrow;
    if (wasNarrow == true && !narrow && narrowChatRoute != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _foldNarrowChatIntoWide();
      });
    }
  }

  /// Starts or stops the network chat projection to match BOTH the product's
  /// channels contract and the signed-in account (host-only products never
  /// run it — see `_networkInboxEnabled`).
  void _syncNetworkInboxEnabled() {
    // A caller-injected projection (tests, embedded hosts) owns the adapter:
    // never swap it for the HTTP one.
    if (widget.networkInboxAdapter != null) return;
    final manager = widget.networkSessions;
    final enabled = networksVisible && manager?.hasAccount == true;
    if (enabled == _networkInboxEnabled) return;
    _networkInboxEnabled = enabled;
    unawaited(
      chatController.replaceNetworkAdapter(
        enabled ? NetworkInboxHttpAdapter(sessionManager: manager!) : null,
      ),
    );
  }

  /// A phone chat is a route above the shell. Once the same window becomes
  /// wide, that route would otherwise keep covering the newly visible sidebar
  /// and center. Fold it (and any narrow-only routes above it) back into the
  /// shared wide chat instead of leaving a phone-sized screen stretched wide.
  void _foldNarrowChatIntoWide() {
    if (!mounted || isNarrow) return;
    final route = narrowChatRoute;
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    if (!route.isCurrent) {
      navigator.popUntil((candidate) => identical(candidate, route));
    }
    if (route.isActive && route.isCurrent) navigator.pop();
  }

  /// Subscribes once to the drive's settled pulls (idempotent).
  void _watchRemoteContent() {
    if (_remoteContentSub != null) return;
    final controller = DriveSyncScope.maybeOf(context)?.controller;
    if (controller == null) return;
    _remoteContentSub = controller.contentPulled.listen((_) {
      unawaited(
        _reloadActiveAfterRemoteChange(
          changedPaths: controller.lastPulledPaths,
        ),
      );
    });
  }

  @visibleForTesting
  Future<void> debugReloadActiveAfterRemoteChange() =>
      _reloadActiveAfterRemoteChange();

  @visibleForTesting
  String? debugSessionDrivePath(SessionMetadata metadata) {
    final scoped = DriveSyncScope.drivePathOf(context, metadata.path)?.absolute;
    if (scoped != null) return scoped;
    final path = metadata.path.trim();
    if (path.isEmpty) return null;
    if (path == '/drive' || path.startsWith('/drive/')) return path;
    // Bare/test shells have no DriveSyncScope. Production's whole-sandbox
    // mapping is the safe fallback; a scoped shell always returns above.
    return path.startsWith('/') ? '/drive$path' : '/drive/$path';
  }

  @visibleForTesting
  bool shouldReloadAfterRemotePaths(
    SessionMetadata metadata,
    Set<String> changedPaths,
  ) {
    final activePath = debugSessionDrivePath(metadata);
    return activePath != null && changedPaths.contains(activePath);
  }

  /// Re-reads the ACTIVE chat only when ITS transcript changed. Lease,
  /// heartbeat and other sessions' writes still refresh the listing, but
  /// must not rebuild this chat. A session that is streaming owns its file.
  Future<void> _reloadActiveAfterRemoteChange({
    Set<String>? changedPaths,
  }) async {
    // A remote pull can also DELETE session files. Reconcile loaded
    // sessions against the fresh disk listing first so a deleted chat is
    // evicted and replaced before this chat reload decides anything.
    await widget.manager.reconcileRemoteDeletions();
    if (!mounted) return;
    await reloadPersistedSessions();
    if (!mounted) return;
    final managed = widget.manager.active;
    if (managed == null) return;
    if (managed.service.isStreaming) {
      debugPrint(
        '[fah][drive] remote change: active ${managed.id} is streaming — '
        'left alone',
      );
      return;
    }
    final metadata = persistedSessions
        .where((m) => m.id == managed.id)
        .firstOrNull;
    if (metadata == null) {
      // A young, empty chat can still be an explicit user new-chat intent.
      // Remote listing arrival is never permission to replace that selection.
      if (_noMetadataLogged.add(managed.id)) {
        debugPrint(
          '[fah][drive] remote change: active ${managed.id} has no metadata — '
          'skipped',
        );
      }
      return;
    }
    if (changedPaths != null &&
        !shouldReloadAfterRemotePaths(metadata, changedPaths)) {
      return;
    }
    debugPrint(
      '[fah][drive] remote change: reloading open session ${managed.id}',
    );
    // Refresh the captured service only. Routing through openSession would
    // create a newer user-selection generation (and pending row) for a
    // background Drive event, potentially cancelling the user's real open.
    final service = managed.service;
    try {
      await service.loadSession(
        metadata,
        allowFullOpenFallback:
            (metadata.sizeBytes ?? 0) <= widget.manager.maxSessionLoadBytes,
      );
    } on Object catch (error) {
      debugPrint(
        '[fah][drive] remote change: reload ${managed.id} failed: $error',
      );
    }
  }

  @override
  void dispose() {
    voiceAgentsHub.dispose();
    for (final live in _voiceLives.values) {
      live.dispose();
    }
    _voiceLives.clear();
    _voiceLiveSessions.clear();
    _voiceLiveActiveId = null;
    _remoteContentSub?.cancel();
    driveController?.dispose();
    kProductExtensions.removeListener(_onProductExtensionsLoaded);
    widget.manager.removeListener(_onManagerChanged);
    widget.networkSessions?.removeListener(_onNetworkSessionsChanged);
    unawaited(_deviceConnector?.release());
    _deviceConnector = null;
    _listenedService?.removeListener(_onServiceChanged);
    _listenedNamesStore?.removeListener(_onNamesChanged);
    activityController.dispose();
    chatController.dispose();
    appLauncherController.dispose();
    hostBalance.dispose();
    activitySearchController.dispose();
    presentationReveal.dispose();
    panelRegistry.removeListener(_onPanelsChanged);
    panelRegistry.dispose();
    if (jsAppPanelPresenter == _presentJsApp) jsAppPanelPresenter = null;
    if (jsAppDockPresenter == presentDockedJsApp) jsAppDockPresenter = null;
    if (FaChatHost.jsAppNavigatorKey == appsNavigatorKey) {
      FaChatHost.jsAppNavigatorKey = null;
    }
    if (FaChatHost.revealJsApps == _revealApps) {
      FaChatHost.revealJsApps = null;
    }
    if (FaChatHost.revealActiveChat == revealActiveChat) {
      FaChatHost.revealActiveChat = null;
    }
    if (FaChatHost.openSession == openSessionById) {
      FaChatHost.openSession = null;
    }
    if (FaChatHost.onFilesPanelChanged == _onChatFilesPanelChanged) {
      FaChatHost.onFilesPanelChanged = null;
    }
    if (FaChatHost.subagentOpener != null) {
      FaChatHost.subagentOpener = null;
    }
    super.dispose();
  }

  /// Internal: shared across the wide_layout_shell facade files.
  bool get isNarrow =>
      faWindowClassForWidth(MediaQuery.sizeOf(context).width) ==
      FaWindowClass.small;

  Widget _withHostSessionGate(Widget scaffold) {
    final product = ProductConfigScope.of(context);
    // Host-only products have NO reachable in-app sign-in: a session the
    // app cannot heal itself (terminal refresh rejection, or — gh-2719
    // follow-up — an ADOPTED host session the bridge could not refresh)
    // is a dead end that used to render as 401s with no way back. The
    // host sign-in hand-off is the only recovery; a transient stock
    // failure keeps the shell usable.
    final sessions = widget.networkSessions;
    final hostSignInRequired =
        sessions?.sessionTerminallyRejected == true ||
        sessions?.adoptedSessionExpired == true;
    if (!product.hostOnlyChannels || !hostSignInRequired) {
      return scaffold;
    }
    return Stack(
      children: [
        Positioned.fill(
          child: AbsorbPointer(
            child: FocusScope(canRequestFocus: false, child: scaffold),
          ),
        ),
        Positioned.fill(
          child: HostSessionExpiredGate(
            product: product,
            onSignIn: () => unawaited(openHostSessionSignIn(product)),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    final tokens = FaDesignTokens.of(context);
    final narrow = isNarrow;
    final coversNarrow = presentationCoversNarrow(narrow);
    final duoRailWidth = FaDuoControlRail.widthOf(context);
    final duoNewChat = showsDuoNewChatRail(duoRailWidth);
    final scaffold = buildShellScaffold(
      colors,
      narrow: narrow,
      presentationCoversNarrow: coversNarrow,
      duoNewChat: duoNewChat,
      duoRailWidth: duoRailWidth,
    );
    final gated = _withHostSessionGate(scaffold);
    if (tokens.direction != FaVisualDirection.glass) return gated;
    return BackdropGroup(child: gated);
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openNetworkChannel(
    ChatListEntry entry,
    NetworkSessionManager manager,
    NetworkModeController mode,
  ) async {
    final networkId = entry.networkId!;
    await mode.enterNetwork(networkId);
    if (!manager.sessions.containsKey(networkId)) {
      if (manager.wallet.networks[networkId]?.password == null) {
        if (!mounted) return;
        await showJoinSheet(
          context,
          controller: mode,
          manager: manager,
          initialNetworkId: networkId,
        );
      } else {
        try {
          await manager.resume(networkId);
        } on Object catch (error) {
          if (mounted) showFahErrorSnack(context, error.toString());
        }
      }
    }
    if (!mounted || !manager.sessions.containsKey(networkId)) return;
    await mode.selectChannel(entry.id.value);
    if (!mounted) return;
    setState(() => activeNetworkEntry = entry);
    if (isNarrow) await pushNarrowChat();
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget narrowSectionSurface(FahColors colors) {
    // Top clearance comes from the single narrow-body wrap in
    // [buildNarrowBody] — no per-branch SafeArea (it would double the
    // inset on macOS).
    return switch (section) {
      WideShellSection.chats =>
        networksSurfaceOpen && networksVisible
            ? buildNetworksSidebar()
            : buildChatPanel(compact: true),
      WideShellSection.devices => buildDevicesPanel(compact: true),
      WideShellSection.local => buildLocalPanel(compact: true),
      WideShellSection.activity =>
        narrowActivityDetailVisible
            ? ActivityDetailPanel(
                controller: activityController,
                compact: true,
                onOpenSession: openActivitySession,
                onBack: () {
                  activityController.clearSelection();
                  setState(() => narrowActivityDetailVisible = false);
                },
              )
            : buildChatPanel(compact: true),
      WideShellSection.apps => buildAppsArea(),
      WideShellSection.drive => buildDriveArea(),
      WideShellSection.settings => buildSettingsPanel(),
    };
  }

  /// All is the chats-home reset, not merely another list facet. In
  /// particular it must unwind a drilled network/channel even when Chats
  /// already owns the rail (so the ordinary section-change reset is a no-op).
  void _selectAllChats() {
    chatController.setFilter(ChatListFilter.all);
    chatController.setNetworkFilter(const ChatNetworkFilter.all());
    selectSection(WideShellSection.chats);
    setState(() {
      networksSurfaceOpen = false;
      activeNetworkEntry = null;
      localFolderId = null;
    });
    final mode = widget.networkMode;
    if (mode != null) unawaited(mode.exitToLocal());
  }

  /// Internal: shared across the wide_layout_shell facade files.
  void selectSection(WideShellSection next) {
    final changed = next != section;
    var dismissPresentation = false;
    var minimizeApp = false;
    setState(() {
      final presentation = appPresentation;
      if (presentation != null) {
        presentation.fullScreen = false;
        // The native Voice Chat call is a live conversation: switching the
        // left navigation must not hide it — the user minimizes/closes it
        // explicitly, like any other running app.
        if (changed &&
            !presentation.pinned &&
            presentation.app.id != voiceChatPanelAppId) {
          minimizeApp = true;
        }
      }
      if (changed && filesPresentation != null) dismissPresentation = true;
      if (changed) {
        // The section-owned surfaces reset together (owner pass): the
        // networks sidebar AND the Local drill — returning to Local shows
        // the level-1 folder list, never the drilled folder.
        networksSurfaceOpen = false;
        localFolderId = null;
      }
      section = next;
      if (next == WideShellSection.activity) {
        narrowActivityDetailVisible = false;
      }
    });
    // Section navigation minimizes a JS runtime; only Close disposes it.
    // Files has no persistent runtime and keeps the legacy dismissal.
    if (minimizeApp) {
      unawaited(minimizePresentedApp());
    } else if (dismissPresentation) {
      unawaited(dismissPresentedSurface());
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  void openActivitySession(String sessionId) {
    setState(() => section = WideShellSection.chats);
    unawaited(
      isNarrow ? openNarrowLiveSession(sessionId) : openLiveSession(sessionId),
    );
  }

  Future<bool> _presentJsApp({
    required BuildContext context,
    required JsAppInfo app,
    required AgentService service,
    required AgentService appService,
    required AppPermissionsStore permissionsStore,
  }) async {
    if (!mounted) return false;
    // A narrow chat/settings route covers the shell; retain the root-route
    // fallback there. On the Apps list the shell itself owns the full surface.
    if (isNarrow && Navigator.of(context, rootNavigator: true).canPop()) {
      return false;
    }
    // gh-2620 OQ-1: the right dock is single-tenant — a presented app
    // displaces its gh-2620 panel (and any panel for the SAME app anywhere).
    panelRegistry.closeDock(PanelDock.right);
    final sameAppPanel = panelRegistry.placementFor(app.id);
    if (sameAppPanel != null) panelRegistry.close(app.id);
    setState(() {
      // On Duo the running app owns the right surface. Do not leave the
      // cramped Apps directory in the center after launching from it; the
      // rail chooser switches apps while the center returns to Chats.
      if (section == WideShellSection.apps &&
          FaDuoControlRail.widthOf(context) > 0) {
        section = WideShellSection.chats;
      }
      final current = appPresentation;
      if (current?.app.id == app.id) {
        current!.fullScreen = isNarrow;
      } else {
        current?.fullScreen = false;
        filesPresentation = null;
        final existing = runningApps
            .where((presentation) => presentation.app.id == app.id)
            .firstOrNull;
        final presentation =
            existing ??
            MessengerAppPresentation(
              app: app,
              service: service,
              appService: appService,
              permissionsStore: permissionsStore,
            );
        if (existing == null) runningApps.add(presentation);
        presentation.fullScreen = isNarrow;
        appPresentation = presentation;
      }
    });
    presentSurface();
    return true;
  }

  /// The chat's docked files panel toggled (the [FaChatHost]
  /// `onFilesPanelChanged` hook): opening it is a presentation run of its
  /// own — collapse the chats list for the run, restore on close. Shares
  /// the save slot with presented surfaces so an app opened on top never
  /// expands the list mid-run, and a manual toggle still wins. The
  /// collapse starts on the NEXT frame: starting it in the same frame the
  /// panel reveal mounts made the chat body relayout mid-build and
  /// transiently squeezed the panel's search band below the field's
  /// minimum (a 5px RenderFlex overflow on the transition frame).
  void _onChatFilesPanelChanged(bool open) {
    if (!mounted) return;
    if (open) {
      if (chatFilesPanelActive ||
          isNarrow ||
          !FaDuoControlRail.isActive(context)) {
        return;
      }
      chatFilesPanelActive = true;
      sidebarStateBeforePresentation ??= sidebarCollapsed;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !chatFilesPanelActive ||
            presentationMounted ||
            sidebarCollapsed) {
          return;
        }
        setState(() => sidebarCollapsed = true);
      });
    } else {
      if (!chatFilesPanelActive) return;
      chatFilesPanelActive = false;
      if (!presentationMounted) {
        setState(restoreSidebarAfterPresentation);
      }
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> activateRunningApp(String appId) async {
    final presentation = runningApps
        .where((candidate) => candidate.app.id == appId)
        .firstOrNull;
    if (presentation == null || !mounted) return;
    if (identical(appPresentation, presentation)) {
      await minimizePresentedApp();
      return;
    }
    setState(() {
      if (section == WideShellSection.apps &&
          FaDuoControlRail.widthOf(context) > 0) {
        section = WideShellSection.chats;
      }
      appPresentation?.fullScreen = false;
      filesPresentation = null;
      presentation.fullScreen = isNarrow;
      appPresentation = presentation;
    });
    presentSurface();
  }

  /// Hides only the visible app. Its presentation stays in [runningApps]
  /// and its GlobalKey-mounted JS view moves offstage without losing state.
  Future<void> minimizePresentedApp() async {
    final presentation = appPresentation;
    if (presentation == null) return;
    presentationEpoch++;
    final epoch = presentationEpoch;
    presentation.fullScreen = false;
    if (FaMotion.reduceMotionOf(context)) {
      presentationReveal.value = 0;
    } else {
      await presentationReveal.reverse();
    }
    if (!mounted || presentationEpoch != epoch) return;
    if (identical(appPresentation, presentation)) {
      setState(() {
        appPresentation = null;
        restoreSidebarAfterPresentation();
      });
    }
  }

  /// Animates the presented surface out (~200ms), then clears it. Closing
  /// a JS app also removes it from [runningApps]; minimizing never calls
  /// this method. Reopening mid-flight cancels the clear (the epoch guard).
  Future<void> dismissPresentedSurface() async {
    if (!presentationMounted && presentationReveal.value == 0) return;
    final closingApp = appPresentation;
    presentationEpoch++;
    final epoch = presentationEpoch;
    if (FaMotion.reduceMotionOf(context)) {
      presentationReveal.value = 0;
    } else {
      await presentationReveal.reverse();
    }
    if (!mounted || presentationEpoch != epoch) return;
    setState(() {
      if (closingApp != null) runningApps.remove(closingApp);
      appPresentation = null;
      filesPresentation = null;
      restoreSidebarAfterPresentation();
    });
  }

  Future<void> _revealApps() async {
    if (!mounted) return;
    if (section != WideShellSection.apps ||
        appsNavigatorKey.currentState == null) {
      setState(() => section = WideShellSection.apps);
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> revealActiveChat() async {
    if (!mounted) return;
    final narrow = isNarrow;
    if (section != WideShellSection.chats || presentationMounted) {
      setState(() {
        section = WideShellSection.chats;
        if (narrow && appPresentation?.app.id != voiceChatPanelAppId) {
          // The narrow presentation covers everything — minimize its live
          // runtime rather than disposing it on a chat switch.
          unawaited(minimizePresentedApp());
        } else {
          appPresentation?.fullScreen = false;
        }
      });
      await WidgetsBinding.instance.endOfFrame;
    }
    if (mounted && narrow && !narrowChatRouteVisible) {
      await pushNarrowChat();
    }
  }

  /// Persists the settled sidebar width (drag end — one write per gesture,
  /// not per pixel).
  void onSidebarDragEnd() {
    final store = widget.sessionPrefsStore ?? _uiPrefs;
    if (store != null) {
      unawaited(store.setSidebarWidth(sidebarWidth));
    }
    setState(() {});
  }

  // ---------------------------------------------------------------------------
  // Sidebar
  // ---------------------------------------------------------------------------

  /// Internal: shared across the wide_layout_shell facade files.
  Widget buildCollapsedChatHeader() {
    // Duo has one global, centered expand control in the collapsed pane.
    // Keeping the 30pt brand here as well squeezed both into 96pt and read
    // as a clipped icon rather than an intentional header.
    if (FaDuoControlRail.isActive(context)) {
      return const SizedBox(height: 64);
    }
    return MessengerSectionHeader(
      title: context.l10n.wideNavChats,
      searchController: null,
      searchHint: context.l10n.wideChatsSearchHint,
      onProfile: openNarrowProfile,
      onNew: FaDuoControlRail.isActive(context)
          ? null
          : () => unawaited(newSession()),
      onBrandTap: headerBrandTap(ProductConfigScope.of(context)),
      onBrandLongPress: () => unawaited(mintSessionFromBrand()),
      collapsed: true,
      onExpand: () => setState(() {
        sidebarCollapsed = false;
        sidebarStateBeforePresentation = null;
      }),
    );
  }

  /// Shared rail/dock destinations (Telegram pattern): the Chats filters
  /// All/Unread lead, then the Local section, the Network destination (the
  /// identity globe, opening the networks surface), the Channels filter, and
  /// the Activity/Apps sections. Agents have NO rail row — their sessions
  /// live in Local folders and the flat All list ([ChatListFilter.agents]
  /// stays a filter, the chats toolbar keeps it). The wide rail consumes
  /// Settings through its pinned bottom slot; the phone dock consumes the
  /// same descriptor as a direct destination.
  List<MessengerRailDestination> railDestinations({
    bool includeProductApps = false,
  }) {
    final filter = chatController.filter;
    final chatsSelected = section == WideShellSection.chats;
    var unreadChats = 0;
    var runningSessions = 0;
    for (final entry in chatController.localEntries) {
      if ((entry.unreadCount ?? 0) > 0) unreadChats++;
      if (entry.isStreaming) runningSessions++;
    }
    MessengerRailDestination filterRow(
      ChatListFilter value,
      IconData icon,
      String label, {
      int? badge,
    }) => MessengerRailDestination(
      rowKey: ValueKey('chatFilter-${value.name}'),
      icon: icon,
      label: label,
      selected: chatsSelected && filter == value && !networksSurfaceOpen,
      onTap: (_) {
        if (value == ChatListFilter.all) {
          _selectAllChats();
          return;
        }
        // selectSection(chats) is a no-op while Networks owns the Chats
        // body. A facet tap must reveal that facet on every form factor and
        // leave exactly one rail destination selected.
        setState(() {
          networksSurfaceOpen = false;
          if (isNarrow) activeNetworkEntry = null;
        });
        chatController.setFilter(value);
        selectSection(WideShellSection.chats);
      },
      badge: badge,
    );
    MessengerRailDestination sectionRow(
      WideShellSection entry,
      IconData icon,
      String label,
    ) => MessengerRailDestination(
      rowKey: ValueKey('messengerPrimaryNav-${entry.name}'),
      icon: icon,
      label: label,
      selected: section == entry,
      onTap: (_) => selectSection(entry),
    );
    return [
      filterRow(
        ChatListFilter.all,
        Icons.inbox_outlined,
        context.l10n.chatFilterAll,
      ),
      filterRow(
        ChatListFilter.unread,
        Icons.chat_bubble_outline_rounded,
        context.l10n.chatFilterUnread,
        badge: unreadChats,
      ),
      if (!ProductConfigScope.of(
        context,
      ).featureFlags.contains('hideLocalSection'))
        MessengerRailDestination(
          rowKey: const ValueKey('messengerPrimaryNav-local'),
          icon: Icons.folder_outlined,
          label: context.l10n.wideNavLocal,
          selected: section == WideShellSection.local,
          badge: runningSessions,
          badgeMuted: true,
          onTap: (_) => selectSection(WideShellSection.local),
        ),
      if (networksVisible)
        MessengerRailDestination(
          rowKey: const ValueKey('messengerPrimaryNav-network'),
          icon: Icons.public_outlined,
          label: context.l10n.networkNetworksTitle,
          selected: chatsSelected && networksSurfaceOpen,
          onTap: (_) {
            // The networks surface lives IN the chats sidebar (the same
            // slot the Local drill-down uses); the message column keeps
            // the chat.
            selectSection(WideShellSection.chats);
            setState(() => networksSurfaceOpen = true);
          },
        ),
      // The DEVICES section (issue #2062 chunk 16): signed-in accounts
      // only — guests have no machines to show. Same rail semantics as
      // Local/Activity (a root section destination).
      // A host-only profile has no network service at all (the owner's
      // AIN build: `/api/networks/mine` answers 404), so a signed-in
      // account still saw a «Устройства» section that could only open an
      // empty page. The policy flag hides it with the Networks surface.
      if (networksVisible && (widget.networkSessions?.hasAccount ?? false))
        MessengerRailDestination(
          rowKey: const ValueKey('messengerPrimaryNav-devices'),
          icon: FaIconThemeData.of(context).resolve(FaSemanticIcon.devices),
          label: context.l10n.wideNavDevices,
          selected: section == WideShellSection.devices,
          onTap: (_) => selectSection(WideShellSection.devices),
        ),
      // No Channels destination in a host-only/relay-less profile
      // (gh-2391 addendum 9 item 4) — Local/Activity/Apps stay.
      if (networksVisible)
        filterRow(
          ChatListFilter.channels,
          Icons.tag_rounded,
          context.l10n.chatFilterChannels,
        ),
      sectionRow(
        WideShellSection.activity,
        Icons.notifications_none_rounded,
        context.l10n.wideNavActivity,
      ),
      sectionRow(
        WideShellSection.apps,
        Icons.grid_view_rounded,
        context.l10n.appsGridTitle,
      ),
      if (includeProductApps)
        for (final entry in ProductConfigScope.of(context).rail ?? const [])
          if (entry case FaProductRailApp appEntry)
            MessengerRailDestination(
              rowKey: ValueKey('productRailApp-${appEntry.appId}'),
              icon:
                  productRailIconData(appEntry.icon) ??
                  FaIconThemeData.of(context).resolve(FaSemanticIcon.apps),
              iconWidget: productRailIconWidget(appEntry.icon),
              label: panelRailLabel(appEntry),
              selected:
                  (appEntry.present &&
                      appPresentation?.app.id == appEntry.appId) ||
                  panelRegistry.isOpen(appEntry.appId),
              onTap: (_) => unawaited(togglePanelApp(appEntry)),
            ),
      MessengerRailDestination(
        rowKey: const ValueKey('messengerPrimaryNav-settings'),
        icon: Icons.settings_outlined,
        label: context.l10n.settingsTitle,
        selected: section == WideShellSection.settings,
        onTap: (_) => unawaited(openSettings()),
      ),
    ];
  }

  /// The wide shell's left rail surface + the 8pt seam before the content
  /// column (Telegram pattern). Badges: unread chats on the Unread row,
  /// running sessions (muted) on the Local row.
  ///
  /// gh-2567: a profile defining its own `rail` replaces the stock-only
  /// content with the configured entries — the brand tile (moved out of the
  /// chat header) and custom link rows render ABOVE the stock session
  /// filters, wherever the `sessionFilters` marker sits in the config.
  Widget buildNavRail() {
    return ListenableBuilder(
      listenable: chatController,
      builder: (context, _) {
        final product = ProductConfigScope.of(context);
        final stock = [
          for (final destination in railDestinations())
            if (destination.rowKey !=
                const ValueKey('messengerPrimaryNav-settings'))
              destination,
        ];
        return MessengerNavRail(
          key: const ValueKey('messengerNavRail'),
          leadingRows: product.hasRail
              ? productRailRows(context, product, stock)
              : const <Widget>[],
          destinations: product.hasRail
              ? driveRailDestinations(product)
              : [...stock, ...driveRailDestinations(product)],
          settingsLabel: context.l10n.settingsTitle,
          settingsSelected: section == WideShellSection.settings,
          onSettingsTap: () => unawaited(openSettings()),
        );
      },
    );
  }

  /// The product rail rows in config order: brand tiles honour
  /// `brand.logoClick` (chat reveal / external URL / inert), link rows
  /// open external URLs, and the `sessionFilters` marker expands to the
  /// stock destinations at its position.
  List<Widget> productRailRows(
    BuildContext context,
    FaProductConfig product,
    List<MessengerRailDestination> stock,
  ) {
    final rows = <Widget>[];
    var linkIndex = 0;
    for (final entry in product.rail!) {
      switch (entry) {
        case FaProductRailBrand():
          rows.add(ProductRailBrandRow(onTap: logoTap(product)));
        case FaProductRailLink link:
          rows.add(
            MessengerNavRailItem(
              destination: MessengerRailDestination(
                rowKey: ValueKey('productRailLink-${linkIndex++}'),
                icon: productRailIcon(link.icon) ?? Icons.link,
                label: link.labelFor(
                  Localizations.localeOf(context).toLanguageTag(),
                ),
                selected: false,
                onTap: (_) => unawaited(launchExternal(link.url, 'rail link')),
              ),
            ),
          );
        // A live host balance (the amount is fetched at runtime); the row
        // IS the top-up action — one rail tap opens the purchase page.
        case FaProductRailBalance balance:
          rows.add(
            ProductRailBalanceRow(
              entry: balance,
              controller: hostBalance,
              onTopUp: () => unawaited(openBalanceDestination(balance)),
            ),
          );
        case FaProductRailSessionFilters():
          rows.addAll([
            for (final destination in stock)
              MessengerNavRailItem(destination: destination),
          ]);
        // gh-2620: a product `app` entry toggles the app's dock panel.
        case FaProductRailApp appEntry:
          rows.add(
            MessengerNavRailItem(
              destination: MessengerRailDestination(
                rowKey: ValueKey('productRailApp-${appEntry.appId}'),
                icon:
                    productRailIconData(appEntry.icon) ??
                    FaIconThemeData.of(context).resolve(FaSemanticIcon.apps),
                iconWidget: productRailIconWidget(appEntry.icon),
                label: panelRailLabel(appEntry),
                // gh-2620 review T8: the row reflects the open panel —
                // the tap toggles, the highlight makes that discoverable.
                selected: panelRegistry.isOpen(appEntry.appId),
                onTap: (_) => unawaited(togglePanelApp(appEntry)),
              ),
            ),
          );
      }
    }
    return rows;
  }

  /// The balance row's tap: a declared bundled balance app opens in the
  /// standard app presentation (packages + top-up history in-product);
  /// otherwise the host's purchase page opens externally.
  Future<void> openBalanceDestination(FaProductRailBalance entry) async {
    if (entry.appId case final appId?) {
      await togglePanelApp(FaProductRailApp(appId: appId, present: true));
      return;
    }
    await launchExternal(entry.topUpUrl, 'rail balance top-up');
  }

  /// The rail brand tile's tap for the profile's `brand.logoClick`: the
  /// default `chat` reveals the active chat (today's header-brand
  /// behavior — no duplicate chat is created), a configured URL opens
  /// externally, and `none` leaves the tile inert.
  VoidCallback? logoTap(FaProductConfig product) =>
      switch (product.logoClick.kind) {
        FaProductLogoClickKind.chat => () => unawaited(revealActiveChat()),
        FaProductLogoClickKind.url => () => unawaited(
          launchExternal(product.logoClick.url!, 'logo click'),
        ),
        FaProductLogoClickKind.none => null,
      };

  /// The HEADER brand taps honour `brand.logoClick` too (review gh-2567:
  /// the field is an independent capability — no `rail` required). Unlike
  /// [logoTap], `none` returns a no-op closure instead of null: the
  /// header falls back `onBrandTap ?? onProfile`, and null would hand the
  /// tap to the profile handler, breaking the `none`-is-inert contract.
  VoidCallback headerBrandTap(FaProductConfig product) =>
      switch (product.logoClick.kind) {
        FaProductLogoClickKind.chat => () => unawaited(revealActiveChat()),
        FaProductLogoClickKind.url => () => unawaited(
          launchExternal(product.logoClick.url!, 'logo click'),
        ),
        FaProductLogoClickKind.none => () {},
      };

  /// External launch shared by the rail links and the logo URL click.
  /// A missing platform handler is non-fatal chrome, not a chat error.
  Future<void> launchExternal(Uri url, String what) async {
    try {
      await url_launcher.launchUrl(
        url,
        mode: url_launcher.LaunchMode.externalApplication,
        webOnlyWindowName: '_blank',
      );
    } on Object {
      AppLog.i('shell', 'product rail $what launch failed: $url');
    }
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  /// New session: asks which folder it belongs to first — the current
  /// folder (the active mount), a freshly picked one (the picker mounts
  /// it for the whole app, like the info dialog's change button), or the
  /// Personal sandbox. The created session's cwd (and its drawer group)
  /// follows the folder.
  Future<void> newSession() async {
    final target = newSessionTarget;
    if (target == null) return;
    // Relay sessions (extension panel) live in the service worker: reset
    // there instead of cloning a local config.
    if (await resetViaRelay(target.service)) return;
    // Resolve the shared title overlay against the ORIGINAL root env before
    // a Personal session clone moves cwd into chats/<id>.
    await _ensureNamesStore();
    if (!mounted) return;
    final choice = await pickNewSessionFolder(target.service);
    if (choice == null) return;
    if (activeNetworkEntry != null) {
      setState(() => activeNetworkEntry = null);
    }
    // Fire-and-forget: the dialog flow controls nothing downstream.
    unawaited(
      createSessionInChosenFolder(
        target.service,
        target.config,
        sandboxFolderName: choice.sandboxName,
        sessionName: choice.sessionName,
      ),
    );
  }

  /// Everything a local new-session clone needs from the active session,
  /// or null when there is nothing to clone from.
  ServiceConfig? get newSessionTarget {
    final service = widget.manager.active?.service;
    if (service == null) return null;
    final config = service.configForClone;
    if (config == null) return null;
    return (service: service, config: config);
  }

  /// The Fa brand mark's long-press (#864): mint one new session straight
  /// from the active config — no folder dialog (the owner ruling is
  /// long-press = new; the sidebar's explicit flow keeps its dialog).
  /// Single-flight like the sheet's [mintAndOpenNewSession]: createSession
  /// is not internally serialized, so a rapid second long-press inside the
  /// clone window would double-mint (ticket E3).
  bool mintingFromBrand = false;

  /// A tap on an already-live sidebar row. Hosted surfaces re-dispatch
  /// through the relay (the local slot holds only the boot attach — a
  /// bare switchTo would be a silent no-op); desktop falls back to it.
  Future<void> openLiveSession(String sessionId) async {
    final active = widget.manager.active;
    if (active == null) return;
    if (activeNetworkEntry != null) {
      setState(() => activeNetworkEntry = null);
    }
    // The Voice Chat app is a live conversation: switching sessions must
    // not hide it — the user minimizes/closes it explicitly.
    if (appPresentation?.pinned != true &&
        appPresentation?.app.id != voiceChatPanelAppId) {
      unawaited(minimizePresentedApp());
    }
    final relayOpen = active.service.openSessionAction;
    if (relayOpen != null) {
      debugPrint('[fah][shell] open live session $sessionId via relay');
      setState(() => pendingOpenId = sessionId);
      await relayOpen(sessionId);
      return;
    }
    if (widget.manager.active?.id == sessionId) return;
    await widget.manager.switchTo(sessionId);
  }

  /// Opens a persisted session row from the sidebar. On a hosted
  /// relay surface (browser extension) the session files live in the
  /// service worker — the open is a `session_open` dispatch there, exactly
  /// like the narrow drawer; cloning locally would fail (the page-side
  /// service has no config to clone). Desktop clones the active service.
  Future<void> openPersistedSession(SessionMetadata metadata) async {
    final service = widget.manager.active?.service;
    if (service == null) return;
    if (activeNetworkEntry != null) {
      setState(() => activeNetworkEntry = null);
    }
    if (appPresentation?.pinned != true &&
        appPresentation?.app.id != voiceChatPanelAppId) {
      unawaited(minimizePresentedApp());
    }
    final relayOpen = service.openSessionAction;
    if (relayOpen != null) {
      debugPrint(
        '[fah][shell] open session ${metadata.id} via relay (session_open)',
      );
      setState(() => pendingOpenId = metadata.id);
      await relayOpen(metadata.id);
      return;
    }
    debugPrint('[fah][shell] open session ${metadata.id} via local clone');
    await _clonePersistedSession(service, metadata);
  }

  /// Opens a persisted session by cloning the active service locally;
  /// per-failure surfaces (oversize, live lease elsewhere, torn file)
  /// degrade to snackbars/log lines, never a shell crash.
  Future<void> _clonePersistedSession(
    AgentService service,
    SessionMetadata metadata,
  ) async {
    // Rapid taps on a slow-to-load row must not queue another full disk open
    // (each tap bumped the selection generation and reacquired the lease).
    if (pendingOpenId == metadata.id) return;
    if (pendingOpenId != metadata.id) {
      setState(() => pendingOpenId = metadata.id);
    }
    try {
      await widget.manager.openSession(
        metadata,
        config: service.configForClone ?? fallbackCloneConfig(service),
        serviceFactory: () => service.clone(),
      );
    } on SessionTooLargeException {
      showSessionTooLarge(metadata);
    } on LeaseRefusedException catch (error) {
      // #2138: the lease store could not prove the session free on an
      // enforceable backend — refuse the open loudly, never drive.
      showLeaseRefused(metadata, error);
    } on Object catch (error) {
      // A torn/corrupt session file must not crash the shell — the entry
      // just stays in the list.
      debugPrint('[fah] open persisted session ${metadata.id} failed: $error');
    } finally {
      if (mounted && pendingOpenId == metadata.id) {
        setState(() => pendingOpenId = null);
      }
    }
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Widget sessionInfoRestrictTile(
    BuildContext dialogContext,
    AgentService service,
    AppLocalizations l10n,
  ) => StatefulBuilder(
    builder: (innerContext, setLocal) {
      final env = service.env;
      final scoped = currentMountedScoped(env) ?? false;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: scoped,
            title: Text(l10n.workspaceDialogRestrictTools),
            onChanged: (value) async {
              if (value == null) return;
              await setProjectMountScoped(
                env: env,
                scoped: value,
                onApplied: () => service.refreshProjectMountPrompt(),
              );
              if (dialogContext.mounted) {
                setLocal(() {});
                setState(() {});
              }
            },
          ),
          Padding(
            padding: const EdgeInsets.only(left: 32, top: 2),
            child: Text(
              l10n.workspaceDialogRestrictToolsHint,
              style: Theme.of(dialogContext).textTheme.bodySmall,
            ),
          ),
        ],
      );
    },
  );

  /// Saves the session title from the info dialog (empty clears → the
  /// derived title) to BOTH the canonical JSONL record and the fast overlay.
  Future<void> saveSessionName(
    SessionNamesStore names,
    String sessionId,
    String value,
  ) async {
    final service = widget.manager.active?.service;
    if (service?.currentSessionId == sessionId) {
      await service!.materialiseSessionIfNeeded();
    }
    await persistSessionTitle(
      session: service?.currentSessionId == sessionId ? service?.session : null,
      names: names,
      sessionId: sessionId,
      title: value,
    );
    if (mounted) setState(() {});
  }

  /// Distinct chat folders, most recently active first (max 6) — the
  /// Files quick-jump chips (owner call: replaces the Mount button).
  List<String> recentChatFolders() {
    final entries = [...chatController.localEntries]
      ..sort(
        (a, b) => (b.lastActivity ?? DateTime(0)).compareTo(
          a.lastActivity ?? DateTime(0),
        ),
      );
    final seen = <String>{};
    final result = <String>[];
    for (final entry in entries) {
      final path = entry.folderPath;
      if (path != null && path.isNotEmpty && seen.add(path)) {
        result.add(path);
        if (result.length == 6) break;
      }
    }
    return result;
  }

  /// Internal: shared across the wide_layout_shell facade files.
  Future<void> openFiles({String? recentFolder}) async {
    AppAnalytics.instance.filesOpened('sidebar');
    if (!mounted) return;
    final service = widget.manager.active?.service;
    final env = await _resolveFilesEnv(recentFolder);
    if (!mounted) return;
    if (_filesUseFullPageRoute()) {
      final fsRevision = service?.fsRevision;
      // The SAME Files card every other entry uses — the shared chrome
      // band, never a legacy Scaffold + app-bar duplicate.
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => FilesAppPage(
            presentation: FilesAppPresentation(
              env: env,
              initialPath: recentFolder,
              driveSyncController: DriveSyncScope.maybeOf(context)?.controller,
              drivePathMapper: (envPath) =>
                  DriveSyncScope.drivePathOf(context, envPath),
              // The active session's folder rides along: the browser
              // gates on it (allow-access flow) instead of silently
              // listing the active mount when the env cannot open it.
              sessionFolder: recentFolder ?? service?.currentSessionCwd,
              fsRevision: fsRevision,
              onProjectMountChanged: service?.refreshProjectMountPrompt,
              recentFolders: recentChatFolders(),
              onOpenRecentFolder: (path) {
                // Swap this Files route for the folder's own surface.
                Navigator.of(context).maybePop();
                unawaited(openFiles(recentFolder: path));
              },
              speak: fileSpeechFor(service),
            ),
          ),
        ),
      );
      return;
    }
    // Wide: Files presents through the same right-pane surface as JS
    // apps — native content, one animated entrance, never an instant pop.
    setState(() {
      appPresentation = null;
      filesPresentation = FilesAppPresentation(
        env: env,
        initialPath: recentFolder,
        driveSyncController: DriveSyncScope.maybeOf(context)?.controller,
        drivePathMapper: (envPath) =>
            DriveSyncScope.drivePathOf(context, envPath),
        // The active session's folder rides along (the gate seam — see
        // the narrow branch above).
        sessionFolder: recentFolder ?? service?.currentSessionCwd,
        fsRevision: service?.fsRevision,
        onProjectMountChanged: service?.refreshProjectMountPrompt,
        recentFolders: recentChatFolders(),
        onOpenRecentFolder: (path) => unawaited(openFiles(recentFolder: path)),
        speak: fileSpeechFor(service),
      );
    });
    presentSurface();
  }

  /// Phones always get the FULL-SCREEN Files page (owner call), even in
  /// landscape/wide windows where [isNarrow] is false — EXCEPT Duo, whose
  /// right dock is the whole point of that presentation.
  bool _filesUseFullPageRoute() {
    if (isNarrow) return true;
    if (kIsWeb) return false;
    final isPhone =
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android;
    return isPhone && !FaDuoControlRail.isActive(context);
  }

  /// Without an active service we still have an env (post-onboarding
  /// empty manager creates one for the home screen), so the file browser
  /// renders against the sandbox cwd. Direct-access hosts re-root a
  /// recent-folder chip at that folder; sandboxed hosts keep their mount
  /// env for the allow-access flow. Kept separate from [openFiles] so the
  /// presentation branches remain below the CRAP ratchet.
  Future<ExecutionEnv> _resolveFilesEnv(String? recentFolder) async {
    // Only non-sandboxed hosts may re-root a plain env at an arbitrary
    // folder. A sandboxed host keeps its existing mount env: an ungranted
    // recent folder then remains visible to FileBrowser's allow-access
    // gate instead of failing the listing with no recovery (review).
    if (recentFolder != null && directFolderAccessAllowed) {
      return createFolderEnv(recentFolder);
    }
    return widget.manager.active?.service.env ?? await _resolveHomeEnv();
  }

  /// Cached env for routes that need a sandbox root but not an active
  /// service (the post-onboarding empty-manager home). Resolved once
  /// per shell instance; the platform env creation is cheap (memory
  /// or ProjectMount) but the route shouldn't repeatedly pay for it.
  Future<ExecutionEnv>? _cachedHomeEnv;
  Future<ExecutionEnv> _resolveHomeEnv() {
    return _cachedHomeEnv ??= _createPlatformEnv();
  }

  Future<ExecutionEnv> _createPlatformEnv() async {
    return createPlatformEnv();
  }
}

/// Owns the session-info text controller for the whole dialog route life.
/// `showDialog`'s future completes when the route starts popping, before
/// its exit animation unmounts the field; disposing at that await leaves
/// live TextField/inherited dependents using a disposed controller.
final class SessionInfoDialogControllerScope extends StatefulWidget {
  /// Internal: shared across the wide_layout_shell facade files.
  const SessionInfoDialogControllerScope({
    super.key,
    required this.initialText,
    required this.builder,
  });

  final String initialText;
  final Widget Function(BuildContext, TextEditingController) builder;

  @override
  State<SessionInfoDialogControllerScope> createState() =>
      _SessionInfoDialogControllerScopeState();
}

final class _SessionInfoDialogControllerScopeState
    extends State<SessionInfoDialogControllerScope> {
  late final _controller = TextEditingController(text: widget.initialText);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _controller);
}
