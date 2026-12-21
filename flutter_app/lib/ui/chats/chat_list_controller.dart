import 'dart:async';
import 'dart:math' as math;

import 'package:fa/services/app_log.dart';
import 'package:flutter/foundation.dart';

import 'chat_list_entry.dart';
import 'chat_list_stores.dart';
import 'local_chat_list_adapter.dart';
import 'network_inbox_adapter.dart';

enum ChatListFilter { all, unread, agents, channels }

enum ChatLoadState { loading, data, empty, error }

enum ChatNetworkFilterKind { all, my, network }

/// Network scoping is a pure list facet. It has no dependency on AppMode,
/// selected channels, sockets, or authentication.
final class ChatNetworkFilter {
  const ChatNetworkFilter.all() : this._(ChatNetworkFilterKind.all);
  const ChatNetworkFilter.my() : this._(ChatNetworkFilterKind.my);
  const ChatNetworkFilter.network(String id)
    : this._(ChatNetworkFilterKind.network, id);
  const ChatNetworkFilter._(this.kind, [this.networkId]);

  final ChatNetworkFilterKind kind;
  final String? networkId;

  @override
  bool operator ==(Object other) =>
      other is ChatNetworkFilter &&
      other.kind == kind &&
      other.networkId == networkId;

  @override
  int get hashCode => Object.hash(kind, networkId);
}

final class ChatListController extends ChangeNotifier {
  ChatListController({
    required this._localAdapter,
    NetworkInboxAdapter? networkAdapter,
    ChatPinStore? pinStore,
    ChatReadCursorStore? readCursorStore,
    Map<String, String> networkNames = const {},
  }) : _networkAdapter = networkAdapter,
       _pinStore = pinStore ?? ChatPinStore.inMemory(accountId: 'local'),
       _readStore =
           readCursorStore ?? ChatReadCursorStore.inMemory(accountId: 'local'),
       _networkNames = Map.of(networkNames),
       _networkStatus = networkAdapter == null
           ? ChatLoadState.empty
           : ChatLoadState.loading {
    _pinStore.addListener(_onStoreChanged);
    _readStore.addListener(_onStoreChanged);
    _subscribeToLocalChanges();
  }

  LocalChatListSource _localAdapter;
  Listenable? _localChanges;
  NetworkInboxAdapter? _networkAdapter;
  ChatPinStore _pinStore;
  ChatReadCursorStore _readStore;
  Map<String, String> _networkNames;

  List<ChatListEntry> _localEntries = const [];
  List<NetworkInboxItem> _networkItems = const [];
  ChatLoadState _localStatus = ChatLoadState.loading;
  bool _localLoadedOnce = false;
  ChatLoadState _networkStatus;
  Object? _localError;
  Object? _networkError;
  int _localRequest = 0;
  int _networkRequest = 0;
  bool _localLoadActive = false;
  bool _localReloadQued = false;
  Completer<void>? _localLoadCompleter;

  /// Viewport ids built during one frame, coalesced into one decoration
  /// request. Nothing warms the non-visible corpus (issue #2053 follow-up).
  final Set<String> _visibleLocalIds = {};
  bool _visibleWarmScheduled = false;

  ChatListFilter _filter = ChatListFilter.all;
  ChatNetworkFilter _networkFilter = const ChatNetworkFilter.all();
  String _search = '';
  final Map<String, String> _networkReadMarkers = {};

  ChatListFilter get filter => _filter;
  ChatNetworkFilter get networkFilter => _networkFilter;
  String get searchQuery => _search;
  ChatLoadState get networkStatus => _networkStatus;

  /// True once the first local listing has completed successfully. Until
  /// then the visible corpus is UNKNOWN (not empty) — projections that
  /// filter by [localEntries] must not treat it as authoritative yet
  /// (PR #2190 review: cold-start mass-retraction race).
  bool get localLoadedOnce => _localLoadedOnce;
  String? get networkError => _networkError?.toString();
  String? get localError => _localError?.toString();
  Map<String, String> get networkNames => Map.unmodifiable(_networkNames);

  Future<void> load() async {
    await Future.wait([_loadLocal(), _loadNetwork()]);
  }

  /// Queues lazy name/preview/legacy-parent work for one visible local row.
  /// Calls from all itemBuilders in a frame share a single microtask batch.
  void warmVisibleLocalEntry(String sessionId) {
    _visibleLocalIds.add(sessionId);
    if (_visibleWarmScheduled) return;
    _visibleWarmScheduled = true;
    scheduleMicrotask(() {
      _visibleWarmScheduled = false;
      final ids = _visibleLocalIds.toList();
      _visibleLocalIds.clear();
      final adapter = _localAdapter;
      if (adapter is LocalChatListAdapter) {
        unawaited(adapter.warmVisible(ids));
      }
    });
  }

  Future<void> _loadLocal() {
    // Coalescing: a notify landing mid-flight (the manager's lazy name and
    // preview fills repaint exactly this way) queues ONE reload instead of
    // superseding — superseding dropped the in-flight emission, so the
    // sidebar could sit empty for a full reload cycle. Concurrent callers
    // (the boot `load()` and the shell's projection refresh) await the same
    // in-flight pass; a queued follow-up starts right after it.
    if (_localLoadActive) {
      _localReloadQued = true;
      return _localLoadCompleter?.future ?? Future<void>.value();
    }
    _localLoadActive = true;
    final completer = Completer<void>();
    _localLoadCompleter = completer;
    () async {
      final request = ++_localRequest;
      final firstLoad = !_localLoadedOnce;
      if (firstLoad) {
        _localStatus = ChatLoadState.loading;
        notifyListeners();
      }
      _localError = null;
      var changed = false;
      try {
        final rawEntries = await _localAdapter.load();
        final entries = _dedupeLocalEntries(rawEntries);
        if (request == _localRequest) {
          changed = firstLoad || !_sameLocalEntries(_localEntries, entries);
          _localEntries = entries;
          _localLoadedOnce = true;
          _localStatus = entries.isEmpty
              ? ChatLoadState.empty
              : ChatLoadState.data;
          _logFirstLocalEmission(entries);
        }
      } on Object catch (error) {
        if (request == _localRequest) {
          _localError = error;
          _localStatus = ChatLoadState.error;
          changed = true;
        }
      }
      if (changed) notifyListeners();
      _localLoadActive = false;
      _localLoadCompleter = null;
      completer.complete();
      if (_localReloadQued) {
        _localReloadQued = false;
        unawaited(_loadLocal());
      }
    }();
    return completer.future;
  }

  static bool _sameLocalEntries(
    List<ChatListEntry> previous,
    List<ChatListEntry> next,
  ) {
    if (identical(previous, next)) return true;
    if (previous.length != next.length) return false;
    for (var i = 0; i < previous.length; i++) {
      if (!_sameLocalEntry(previous[i], next[i])) return false;
    }
    return true;
  }

  static bool _sameLocalEntry(ChatListEntry a, ChatListEntry b) {
    if (identical(a, b)) return true;
    return _sameLocalIdentity(a, b) &&
        _sameLocalActivity(a, b) &&
        _sameLocalStructure(a, b);
  }

  static bool _sameLocalIdentity(ChatListEntry a, ChatListEntry b) =>
      a.id == b.id &&
      a.kind == b.kind &&
      a.title == b.title &&
      a.preview == b.preview &&
      a.createdAt == b.createdAt;

  static bool _sameLocalActivity(ChatListEntry a, ChatListEntry b) =>
      a.lastActivity == b.lastActivity &&
      a.pinned == b.pinned &&
      a.presence == b.presence &&
      a.isStreaming == b.isStreaming &&
      a.parentId == b.parentId &&
      a.isSubagent == b.isSubagent;

  static bool _sameLocalStructure(ChatListEntry a, ChatListEntry b) =>
      a.folderName == b.folderName &&
      a.folderPath == b.folderPath &&
      a.localMessageCount == b.localMessageCount &&
      _sameInts(a.localVisibleMessageIndexes, b.localVisibleMessageIndexes);

  static bool _sameInts(List<int>? a, List<int>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Boot-to-first-rows stopwatch (owner pass): the Local section's
  /// warm-start latency, logged once so the runtime path is verifiable
  /// from the settings screen's debug log (target < 1s warm).
  final Stopwatch _listingClock = Stopwatch()..start();
  bool _firstEmissionLogged = false;

  void _logFirstLocalEmission(List<ChatListEntry> entries) {
    if (_firstEmissionLogged || entries.isEmpty) return;
    _firstEmissionLogged = true;
    AppLog.i(
      'chats',
      'local listing: first emission in '
          '${_listingClock.elapsedMilliseconds}ms (${entries.length} rows)',
    );
  }

  Future<void> _loadNetwork() async {
    final adapter = _networkAdapter;
    if (adapter == null) {
      _networkStatus = ChatLoadState.empty;
      return;
    }
    final request = ++_networkRequest;
    _networkStatus = ChatLoadState.loading;
    _networkError = null;
    notifyListeners();
    try {
      final page = await adapter.fetchInbox(limit: 100);
      if (request != _networkRequest) return;
      _networkItems = page.items;
      _networkStatus = page.items.isEmpty
          ? ChatLoadState.empty
          : ChatLoadState.data;
    } on Object catch (error) {
      if (request != _networkRequest) return;
      // Keep the last good snapshot on a refresh failure, but retain the
      // explicit error state so stale rows are never presented as fresh.
      _networkError = error;
      _networkStatus = ChatLoadState.error;
    }
    notifyListeners();
  }

  Future<void> retryNetwork() => _loadNetwork();

  Future<void> replaceNetworkAdapter(NetworkInboxAdapter? adapter) async {
    if (identical(_networkAdapter, adapter)) return;
    _networkRequest++;
    _networkAdapter = adapter;
    _networkItems = const [];
    _networkError = null;
    if (adapter == null) {
      _networkStatus = ChatLoadState.empty;
      notifyListeners();
      return;
    }
    await _loadNetwork();
  }

  void _subscribeToLocalChanges() {
    final adapter = _localAdapter;
    _localChanges = adapter is LocalChatListChangeSource
        ? adapter.changes
        : null;
    _localChanges?.addListener(_onLocalChanges);
  }

  void _onLocalChanges() {
    unawaited(_loadLocal());
  }

  Future<void> replaceLocalAdapter(LocalChatListSource adapter) async {
    _localChanges?.removeListener(_onLocalChanges);
    _localAdapter = adapter;
    _subscribeToLocalChanges();
    await _loadLocal();
    // Drain a coalesced follow-up pass (a notify landed while the previous
    // pass was in flight) so callers awaiting the replacement really see a
    // projection loaded from THIS adapter.
    while (_localLoadActive) {
      final next = _localLoadCompleter?.future;
      if (next == null) break;
      await next;
    }
  }

  Future<void> replaceLocalEntries(List<ChatListEntry> entries) async {
    _localRequest++;
    final unique = _dedupeLocalEntries(entries);
    _localEntries = unique;
    _localLoadedOnce = true;
    _localStatus = unique.isEmpty ? ChatLoadState.empty : ChatLoadState.data;
    _localError = null;
    notifyListeners();
  }

  void replaceStores({
    required ChatPinStore pinStore,
    required ChatReadCursorStore readCursorStore,
  }) {
    _pinStore.removeListener(_onStoreChanged);
    _readStore.removeListener(_onStoreChanged);
    _pinStore = pinStore;
    _readStore = readCursorStore;
    _pinStore.addListener(_onStoreChanged);
    _readStore.addListener(_onStoreChanged);
    notifyListeners();
  }

  void updateNetworkNames(Map<String, String> names) {
    _networkNames = Map.of(names);
    notifyListeners();
  }

  void _onStoreChanged() => notifyListeners();

  void setFilter(ChatListFilter value) {
    if (_filter == value) return;
    _filter = value;
    notifyListeners();
  }

  void setNetworkFilter(ChatNetworkFilter value) {
    if (_networkFilter == value) return;
    _networkFilter = value;
    notifyListeners();
  }

  void setSearch(String value) {
    if (_search == value) return;
    _search = value;
    notifyListeners();
  }

  Future<void> togglePin(ChatListEntry entry) =>
      _pinStore.setPinned(entry.id, !entry.pinned);

  List<ChatListEntry> get _entries {
    final byId = <String, ChatListEntry>{};
    for (final entry in _localEntries) {
      byId.putIfAbsent(entry.id.canonical, () => _effectiveLocal(entry));
    }
    for (final item in _networkItems) {
      final entry = _effectiveNetwork(
        item.toEntry(networkName: _networkNames[item.networkId]),
      );
      byId.putIfAbsent(entry.id.canonical, () => entry);
    }
    return byId.values.toList();
  }

  /// Local session sources can surface the same id from more than one
  /// sessions root. The list projection must keep one row per canonical id:
  /// duplicate keys break [ListView.builder]'s child-index callback and crash
  /// the chat list when a new session reorders it.
  List<ChatListEntry> _dedupeLocalEntries(Iterable<ChatListEntry> entries) {
    final byId = <String, ChatListEntry>{};
    for (final entry in entries) {
      final key = entry.id.canonical;
      final existing = byId[key];
      if (existing == null || _compareActivity(entry, existing) < 0) {
        byId[key] = entry;
      }
    }
    final result = byId.values.toList()..sort(_compareActivity);
    return result;
  }

  ChatListEntry _effectiveLocal(ChatListEntry entry) {
    final cursor = _readStore.cursorFor(entry.id);
    var unread = entry.unreadCount;
    final count = entry.localMessageCount;
    if (cursor != null && count != null) {
      final visible = entry.localVisibleMessageIndexes;
      unread = visible == null
          ? math.max(0, count - cursor)
          : visible.where((index) => index >= cursor).length;
    }
    return entry.copyWith(
      pinned: _pinStore.isPinned(entry.id),
      unreadCount: unread,
    );
  }

  ChatListEntry _effectiveNetwork(ChatListEntry entry) {
    final marker = _networkReadMarkers[entry.id.canonical];
    final currentMarker = _networkMarker(entry);
    final unread = marker != null && marker == currentMarker
        ? 0
        : entry.unreadCount;
    return entry.copyWith(
      pinned: _pinStore.isPinned(entry.id),
      unreadCount: unread,
    );
  }

  static String _networkMarker(ChatListEntry entry) =>
      entry.lastEnvelope?.id ?? entry.lastActivity?.toIso8601String() ?? '';

  bool _matchesNetwork(ChatListEntry entry) {
    return switch (_networkFilter.kind) {
      ChatNetworkFilterKind.all => true,
      // Local is deliberately provider-only: server rows, including a
      // network whose id happens to be "my", never leak into this view.
      ChatNetworkFilterKind.my => entry.kind == ChatListEntryKind.localAgent,
      ChatNetworkFilterKind.network =>
        entry.networkId == _networkFilter.networkId,
    };
  }

  bool _matchesKind(ChatListEntry entry) {
    return switch (_filter) {
      ChatListFilter.all => true,
      ChatListFilter.unread => (entry.unreadCount ?? 0) > 0,
      ChatListFilter.agents => entry.kind != ChatListEntryKind.networkChannel,
      ChatListFilter.channels => entry.kind == ChatListEntryKind.networkChannel,
    };
  }

  List<ChatListEntry> get facetEntries {
    final entries = <ChatListEntry>[
      for (final entry in _entries)
        if (_matchesNetwork(entry) && _matchesKind(entry)) entry,
    ]..sort(_compareActivity);
    return List.unmodifiable(entries);
  }

  /// Every projected LOCAL row with pin/unread state applied — regardless
  /// of the active filter/search. The Local folder navigation groups these
  /// by cwd; a filtered Chats toolbar must never hide folders.
  List<ChatListEntry> get localEntries {
    final entries = <ChatListEntry>[
      for (final entry in _localEntries) _effectiveLocal(entry),
    ]..sort(_compareActivity);
    return List.unmodifiable(entries);
  }

  /// Subagent sessions grouped by their parent session id — the data
  /// behind the All home's per-parent count chip and its picker popover
  /// (subagent sessions owner pass). Local rows only (network rows never
  /// carry a parent link); the read-cursor projection applies, so picker
  /// rows show live unread counts. Per-parent lists keep the activity-
  /// descending projection order, and the grouping ignores the active
  /// search/kind/network facets — a chip is a fact about the session
  /// tree, never about the current filter. Rows without a parent id
  /// (malformed headers) are not grouped: nothing anchors them to a row.
  Map<String, List<ChatListEntry>> get subagentsByParent {
    final result = <String, List<ChatListEntry>>{};
    for (final entry in localEntries) {
      if (!entry.isSubagent) continue;
      final parent = entry.parentId;
      if (parent == null || parent.isEmpty) continue;
      result.putIfAbsent(parent, () => []).add(entry);
    }
    return result;
  }

  /// How many subagent sessions [entry] (a local parent row) carries —
  /// zero for every non-parent row, including subagent rows themselves.
  int subagentCountFor(ChatListEntry entry) =>
      subagentsByParent[entry.id.value]?.length ?? 0;

  /// The subagent rows nested under [parentSessionId], most recent
  /// activity first (the picker's row order). Const when the parent has
  /// none.
  List<ChatListEntry> subagentEntriesFor(String parentSessionId) =>
      List.unmodifiable(subagentsByParent[parentSessionId] ?? const []);

  /// The projected row for one local session id (pin/unread applied), or
  /// null when the projection does not know it — the picker and the
  /// header's parent link resolve rows through this.
  ChatListEntry? localEntryFor(String sessionId) {
    for (final entry in localEntries) {
      if (entry.id.value == sessionId) return entry;
    }
    return null;
  }

  /// Every projected NETWORK CHANNEL row with read-marker state applied —
  /// regardless of the active filter/search/network facet. The networks
  /// sidebar's channel drill-down builds its rows from this projection
  /// (each entry carries its [ChatListEntry.networkId]); the live
  /// session's `channels` snapshot is empty at runtime.
  List<ChatListEntry> get networkChannelEntries {
    final entries = <ChatListEntry>[
      for (final entry in _entries)
        if (entry.kind == ChatListEntryKind.networkChannel) entry,
    ]..sort(_compareActivity);
    return List.unmodifiable(entries);
  }

  /// Every projected NETWORK AGENT row with read-marker state applied —
  /// regardless of the active filter/search/network facet. The Devices pane
  /// maps [ChatListEntry.dmChannelId] to its session/agent rows.
  List<ChatListEntry> get networkAgentEntries {
    final entries = <ChatListEntry>[
      for (final entry in _entries)
        if (entry.kind == ChatListEntryKind.networkAgent) entry,
    ]..sort(_compareActivity);
    return List.unmodifiable(entries);
  }

  List<ChatListEntry> get visibleEntries {
    final query = _search.trim().toLowerCase();
    return List.unmodifiable([
      for (final entry in facetEntries)
        if (query.isEmpty ||
            '${entry.title} ${entry.networkName ?? ''} ${entry.folderName ?? ''} ${entry.preview ?? ''}'
                .toLowerCase()
                .contains(query))
          entry,
    ]);
  }

  List<ChatListEntry> get pinnedEntries =>
      List.unmodifiable(visibleEntries.where((entry) => entry.pinned));

  List<ChatListEntry> get recentEntries =>
      List.unmodifiable(visibleEntries.where((entry) => !entry.pinned));

  static int _compareActivity(ChatListEntry a, ChatListEntry b) {
    final aTime = a.lastActivity ?? a.createdAt;
    final bTime = b.lastActivity ?? b.createdAt;
    final byTime = bTime.compareTo(aTime);
    return byTime != 0 ? byTime : a.id.canonical.compareTo(b.id.canonical);
  }

  ChatLoadState get status {
    if (visibleEntries.isNotEmpty) return ChatLoadState.data;
    final networkRelevant = _networkFilter.kind != ChatNetworkFilterKind.my;
    if (_localStatus == ChatLoadState.loading ||
        (networkRelevant && _networkStatus == ChatLoadState.loading)) {
      return ChatLoadState.loading;
    }
    if (facetEntries.isEmpty) {
      if (_localStatus == ChatLoadState.error ||
          (networkRelevant && _networkStatus == ChatLoadState.error)) {
        return ChatLoadState.error;
      }
    }
    return ChatLoadState.empty;
  }

  /// Advances the read cursor of an ACTIVE local session to its latest raw
  /// transcript length. Called on session switches and as the visible
  /// transcript grows, so the open chat never accumulates a phantom unread
  /// badge while the owner is reading it.
  Future<void> markLocalSessionRead(String sessionId, int messageCount) async {
    final id = ChatEntryId.local(sessionId);
    final raw = _localEntries
        .where((candidate) => candidate.id == id)
        .firstOrNull;
    final count = math.max(messageCount, raw?.localMessageCount ?? 0);
    if (count <= 0) return;
    await _readStore.markRead(id, count);
  }

  /// Clears unread only after the caller's open action has completed.
  Future<void> markOpened(ChatListEntry entry) async {
    if (entry.kind == ChatListEntryKind.localAgent) {
      // The tapped row snapshot may lag behind an actively streaming
      // session; mark the freshest projected count, never a stale one.
      final latest = _localEntries
          .where((candidate) => candidate.id == entry.id)
          .firstOrNull;
      final count = latest?.localMessageCount ?? entry.localMessageCount;
      if (count != null) await _readStore.markRead(entry.id, count);
      return;
    }
    if (entry.kind == ChatListEntryKind.networkChannel ||
        entry.kind == ChatListEntryKind.networkAgent) {
      final adapter = _networkAdapter;
      if (adapter == null) return;
      // Agent rows carry the DM thread id; the agent id itself is not a
      // channel. Without a dm: id (no DM history) there is nothing to mark.
      final channelId = entry.kind == ChatListEntryKind.networkAgent
          ? entry.dmChannelId
          : entry.id.value;
      if (channelId == null || channelId.isEmpty) return;
      final envelopeId = entry.lastEnvelope?.id;
      await adapter.markChannelRead(
        channelId,
        envelopeId: envelopeId == null || envelopeId.isEmpty
            ? null
            : envelopeId,
        all: envelopeId == null || envelopeId.isEmpty,
      );
      _networkReadMarkers[entry.id.canonical] = _networkMarker(entry);
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _localRequest++;
    _networkRequest++;
    _localChanges?.removeListener(_onLocalChanges);
    _pinStore.removeListener(_onStoreChanged);
    _readStore.removeListener(_onStoreChanged);
    super.dispose();
  }
}
