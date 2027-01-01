// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:fa_browser_agent/fa_browser_agent.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/foundation.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'agent_service.dart';
import 'provider_registry.dart';
import 'codemie_extension_signin.dart';
import 'relay/ext_runtime.dart';
import 'session_names_store.dart';

/// The [AgentService] chat surface served by the extension's service-worker
/// agent over a [WorkerRelayTransport] (issue #34 item 1).
///
/// The panel UI keeps its `AgentService` type — everything below the
/// interface seam is relayed instead of local: `sendText` becomes a
/// protocol `prompt` (a `steer` mid-run), the SW's host events
/// (`delta`/`message_done`/`tool_result`/`status`/`error`) rebuild the
/// transcript, and `approval_request` renders through the same approval
/// sheet the local path uses. The UI holds no keys and makes zero provider
/// fetches — the SW owns providers, tools (browser + fs), and the session.
///
/// The local agent loop under the hood is an idle shell: it never runs
/// (see [AgentService.relayBase]); every chat surface member is overridden.
///
/// v1 limits (issue #34): the trajectory ledger stays empty (the panel
/// should hide the tab via `FaChatFeatures`). Approval *mode* is owned by
/// the SW gate: settings snapshots forward it into the local shell (issue
/// #380) so the selector/dialog mirror the real gate, and panel toggles
/// write through via `settings_put`. Attachment staging is NO LONGER one
/// of them (issue #313):
/// `stageAttachment` rides the id-matched `agent.stageUpload` ext_request
/// op into the SW-local sandbox, with the app's exact semantics (shared
/// core helper). Binary-heavy flows (real file pickers with huge files)
/// stay a #34 phase-2 topic; text pastes and normal attachments do not.
final class RelayAgentService extends AgentService {
  RelayAgentService._(this._transport) : super.relayBase() {
    _transport.events.listen(_onTransportEvent);
    unawaited(_transport.connect());
  }

  /// Creates the relay for an extension-hosted panel, or null when this
  /// is not an extension page (plain web — the caller falls back to
  /// [AgentService.create]).
  static Future<RelayAgentService?> create() async {
    final channel = createPortChannel();
    if (channel == null) return null;
    final service = RelayAgentService._(
      detectTransport(portFactory: () => channel, forceOverride: true),
    );
    // Wait (bounded) for the attach + settings snapshot: boot code seeds
    // the provider registry from [swProvider] right after this returns.
    await service.ready;
    return service;
  }

  /// Test seam: drive the relay over a fake channel-backed transport.
  @visibleForTesting
  RelayAgentService.forTest(FaTransport transport) : this._(transport);

  final FaTransport _transport;

  final _messages = <fa_ui.FaChatMessage>[];
  late final _messagesView = UnmodifiableListView<fa_ui.FaChatMessage>(
    _messages,
  );
  fa_ui.FaChatMessage? _currentAssistant;
  fa_ui.FaChatMessage? _currentThinking;
  bool _running = false;
  String? _error;
  String _modelId = '';
  String _baseUrl = '';
  String _sessionId = '';
  final int _promptSeq = 0;

  /// The panel-side provider registry (persisted providers.json, loaded
  /// at boot): non-null enables the mixed-row connection guard in
  /// [reconfigure] - issue #327 (the relay path skipped the guard the
  /// local service runs; the SW reconfigured blindly).
  ProviderRegistry? providerRegistry;

  /// Id-matched `ext_request` round-trips in flight (staging ops, issue
  /// #313). The SW answers on the SAME channel with an `ext_result`.
  final _pendingExt = <String, Completer<Map<String, dynamic>>>{};
  int _extSeq = 0;

  ApprovalPrompt? _approvalHandler;
  AskCallback? _askHandler;
  RequestSecretCallback? _secretRequestHandler;
  PasswordPromptCallback? _passwordPromptHandler;

  // -- FaChatService ---------------------------------------------------------

  @override
  List<fa_ui.FaChatMessage> get messages => _messagesView;

  @override
  bool get isStreaming => _running;

  @override
  String? get error => _error;

  @override
  List<String> get pendingSteerTexts => const [];

  /// Panel "New session": the SW archives its live session and starts a
  /// fresh one (`session_new`); the attach trio that answers clears this
  /// side through the normal [AttachedMsg] rebuild (new session id, empty
  /// transcript).
  ///
  /// gh-2796: the action EXISTS on the relay even while a turn runs — the
  /// shell dispatches relay-first and must never fall through to a local
  /// clone for a hosted session. A busy invocation is a STRUCTURED busy
  /// rejection ([RelaySessionBusyError]) the shell surfaces; the SW's own
  /// busy guard is the backstop.
  @override
  Future<void> Function()? get newSessionAction => () async {
    if (_running) {
      throw RelaySessionBusyError();
    }
    debugPrint('[fah][relay] session_new → SW (new session requested)');
    _transport.newSession();
  };

  /// Panel "open a past session" (`session_open`): the SW archives the
  /// current live session and restores the archive's transcript; the
  /// attach trio rebuilds this side onto it.
  ///
  /// gh-2796 AC5/IT-5: `session_open` of the ALREADY-LIVE id is a visible
  /// no-op — opening the current session is not switching, and it is
  /// never a substitute for New session (the incident's "SW switching
  /// from that same id to itself"). A real recovery resync rides the
  /// hello/attach broadcast instead.
  @override
  Future<void> Function(String sessionId)? get openSessionAction => (id) async {
    if (_running) {
      throw RelaySessionBusyError();
    }
    final live = liveSessionId;
    if (live != null && live.isNotEmpty && id == live) {
      debugPrint(
        '[fah][relay] session_open($id): already live — no-op '
        '(use New session to start a fresh one)',
      );
      return;
    }
    debugPrint('[fah][relay] session_open($id) → SW (switch requested)');
    _transport.openSession(id);
  };

  @override
  String? get liveSessionId => _sessionId.isEmpty ? null : _sessionId;

  /// Fired when the SW's live session changed under us — a
  /// session_new/session_open from ANY surface arrives as an attach
  /// broadcast. The host (main.dart) re-keys the manager's active slot so
  /// active-dots and tile labels follow the real live session.
  void Function(String newSessionId)? onLiveSessionIdChanged;

  /// The SW's session history (live + archives), fetched over
  /// `sessions_query`. Single-flight: overlapping callers share the
  /// in-flight query; `_onProtocolMessage` completes it.
  Completer<List<Map<String, dynamic>>>? _sessionsQuery;

  @override
  Future<List<SessionMetadata>> listSessions() async {
    final inFlight = _sessionsQuery;
    final rows = inFlight != null
        ? await inFlight.future
        : await () async {
            final completer = _sessionsQuery =
                Completer<List<Map<String, dynamic>>>();
            _transport.dispatch(const SessionsQueryMsg());
            try {
              return await completer.future.timeout(
                const Duration(seconds: 10),
                onTimeout: () => const <Map<String, dynamic>>[],
              );
            } finally {
              _sessionsQuery = null;
            }
          }();
    return [
      for (final row in rows)
        SessionMetadata(
          id: row['id'] as String? ?? '',
          createdAt:
              DateTime.tryParse(row['createdAt'] as String? ?? '') ??
              DateTime.fromMillisecondsSinceEpoch(0),
          cwd: row['cwd'] as String? ?? '',
          path: '/session-${row['id'] ?? ''}.jsonl',
          metadata: {
            if (row['archived'] == true) 'archived': true,
            if (row['running'] == true) 'running': true,
          },
        ),
    ];
  }

  @override
  Future<void> sendText(String text) async {
    _error = null;
    // The SW host events carry only the assistant side of the turn, so the
    // user bubble is drawn locally at send time (attach replay does not
    // include it — a known v1 gap after a page reload).
    _append(fa_ui.FaChatMessage(role: 'user', content: text));
    _trajectoryAppend(UserMessage.text(text, timestamp: DateTime.now()));
    _lastUserText = text;
    _pendingEchoes.add(text);
    if (_running) {
      _transport.steer(text);
    } else {
      _transport.sendPrompt(
        'p-${DateTime.now().microsecondsSinceEpoch}-$_promptSeq',
        text,
      );
    }
  }

  @override
  Future<void> sendAttachments({
    required List<fa_ui.FaStagedAttachment> attachments,
    String text = '',
  }) async {
    if (attachments.isEmpty) return sendText(text);
    // A chip staged before an SW restart can point at a file the memory
    // FS already lost (AC4) — verify BEFORE composing, so the composer
    // restores the chips with a clean note instead of sending a
    // silently-empty reference.
    final check = await _extRequest('agent.missingUploads', {
      'paths': [for (final attachment in attachments) attachment.path],
    });
    final missing =
        (check['missing'] as List?)?.cast<String>() ?? const <String>[];
    if (missing.isNotEmpty) {
      throw StateError('staged file lost — re-attach: ${missing.join(', ')}');
    }
    // Same path-reference contract as the app (agent_service.dart): the
    // text names each sandbox path so the agent reads the file with its
    // tools. The v2 prompt is text-only, so image attachments travel as
    // references too — there is no inline-image lane over the relay.
    final fullText = [
      for (final attachment in attachments)
        '[attached file: ${attachment.path} — read it with your tools]',
      if (text.trim().isNotEmpty) text.trim(),
    ].join('\n');
    _error = null;
    _append(fa_ui.FaChatMessage(role: 'user', content: fullText));
    _trajectoryAppend(UserMessage.text(fullText, timestamp: DateTime.now()));
    if (_running) {
      _transport.steer(fullText);
    } else {
      _transport.sendPrompt(
        'p-${DateTime.now().microsecondsSinceEpoch}-$_promptSeq',
        fullText,
      );
    }
  }

  @override
  Future<String> stageAttachment({
    required String name,
    required Uint8List bytes,
  }) async {
    // Pre-check BEFORE the base64 encode (review minor 2): an oversized
    // paste is refused with the SAME shared-core message the SW op would
    // throw, instead of wasting a 4/3 expansion before the refusal.
    if (bytes.length > kMaxStageUploadBytes) {
      throw StateError(stageUploadTooLargeError(bytes.length));
    }
    final result = await _extRequest('agent.stageUpload', {
      'name': name,
      'bytes': base64Encode(bytes),
    });
    final path = result['path'];
    if (path is! String || path.isEmpty) {
      throw StateError('the service worker returned no staged path');
    }
    return path;
  }

  @override
  Future<void> discardStagedAttachment(String path) async {
    if (!path.startsWith('$uploadsDirName/')) return;
    try {
      await _extRequest('agent.discardUpload', {'path': path});
    } on Object {
      // Best effort: a leftover file in uploads/ is harmless.
    }
  }

  /// One-shot id-matched `ext_request` round-trip. Throws [StateError]
  /// with the SW's message on `ok:false`; throws up front while the
  /// transport is not attached (scaffold checkout without sw/agent.js —
  /// the same named refusal the SW's agent-guarded ops give).
  Future<Map<String, dynamic>> _extRequest(
    String op,
    Map<String, dynamic> params,
  ) {
    if (!_transport.isReady) {
      throw StateError('agent not built (missing sw/agent.js)');
    }
    final id = 'ui-${DateTime.now().microsecondsSinceEpoch}-$_extSeq';
    _extSeq += 1;
    final pending = Completer<Map<String, dynamic>>();
    _pendingExt[id] = pending;
    _transport.dispatch(ExtRequestMsg(id: id, op: op, params: params));
    return pending.future;
  }

  @override
  void abort() => _transport.cancel();

  @override
  String transcriptMarkdown() {
    final buffer = StringBuffer();
    for (final message in _messages) {
      buffer
        ..write(_transcriptEntry(message))
        ..writeln();
    }
    return buffer.toString();
  }

  /// The markdown for one transcript row: role header + content for chat
  /// roles, one bullet for tool rows.
  static String _transcriptEntry(fa_ui.FaChatMessage message) {
    switch (message.role) {
      case 'user':
        return '## User\n${message.content}\n';
      case 'tool':
        return '- **${message.toolName ?? 'tool'}**: ${message.content}\n';
      default:
        return '## Assistant\n${message.content}\n';
    }
  }

  @override
  ApprovalPrompt? get approvalPromptHandler => _approvalHandler;
  @override
  set approvalPromptHandler(ApprovalPrompt? handler) =>
      _approvalHandler = handler;

  @override
  AskCallback? get askHandler => _askHandler;
  @override
  set askHandler(AskCallback? handler) => _askHandler = handler;

  @override
  RequestSecretCallback? get secretRequestHandler => _secretRequestHandler;
  @override
  set secretRequestHandler(RequestSecretCallback? handler) =>
      _secretRequestHandler = handler;
  @override
  PasswordPromptCallback? get passwordPromptHandler => _passwordPromptHandler;
  @override
  set passwordPromptHandler(PasswordPromptCallback? handler) =>
      _passwordPromptHandler = handler;

  @override
  void setApprovalMode(ApprovalMode mode) {
    // The selector's segments rebuild off this notifier — without it the
    // button reads as dead (the tap "does nothing"). The SW gate learns
    // the mode through settings_put (faApproval → reconfigure).
    approval.mode = mode;
    notifyListeners();
    _transport.dispatch(SettingsPutMsg(settings: {'faApproval': mode.label}));
  }

  @override
  Stream<TrajectorySnapshot> get trajectory => _trajectoryFeed.stream;

  @override
  void dispose() {
    _trajectoryFeed.dispose();
    super.dispose();
  }

  /// The panel-side trajectory ledger: the SW owns no session-record
  /// chain (its persistence is message-based chrome.storage), so the
  /// panel synthesizes records from the relay rows as they land — the
  /// same data the transcript renders, with the SW's real timestamps.
  final fa_ui.TrajectoryServiceFeed _trajectoryFeed =
      fa_ui.TrajectoryServiceFeed();
  String? _trajectoryLastId;
  int _trajectoryCounter = 0;

  /// Appends one synthesized record to the trajectory ledger, chained
  /// onto the previous row (the builder derives turns from the chain).
  void _trajectoryAppend(Message message) {
    final id = 'relay-${_trajectoryCounter++}';
    _trajectoryFeed.append(
      MessageRecord(
        id: id,
        parentId: _trajectoryLastId,
        timestamp: message.timestamp,
        message: message,
      ),
    );
    _trajectoryLastId = id;
  }

  /// The SW's `timestamp` field (messageToJs), with a receive-time
  /// fallback for rows from an older SW build.
  DateTime _rowTimestamp(Map<String, dynamic> row) =>
      DateTime.tryParse(row['timestamp'] as String? ?? '')?.toLocal() ??
      DateTime.now();

  /// Automatic CodeMie re-authorization — the CLI's proactive SSO restart,
  /// extension edition: an auth-expired turn opens the CodeMie login tab
  /// (the extension shares the browser cookie jar, so a plain tab sign-in
  /// refreshes the credential the SW's fetch carries), polls the jar back
  /// to life, then resends the failed prompt. The user watches the turn
  /// complete instead of babysitting a re-login button.
  bool _codemieReauthInFlight = false;
  String? _lastUserText;

  /// The raw composer texts awaiting their SW-side user message_done —
  /// the echo reconciliation that keeps composer sends single-bubble
  /// while host-initiated mail renders (issue #320). FIFO: several
  /// steers inside one boundary window each match their own SW copy,
  /// so no steered row double-renders.
  final List<String> _pendingEchoes = <String>[];

  /// Test seam: overrides the CodeMie sign-in poll (defaults to the
  /// real [pollCodeMieSignIn] over the extension fetch).
  @visibleForTesting
  static Future<List<String>?> Function({
    required Future<({int status, String body})> Function() probe,
    required void Function() openLoginPage,
  })?
  codemieSignInPollOverride;

  Future<void> _autoReauthCodemie() async {
    if (_codemieReauthInFlight) return;
    _codemieReauthInFlight = true;
    _append(
      fa_ui.FaChatMessage(
        role: 'system',
        content:
            'CodeMie session expired — a browser tab with the CodeMie '
            'login page is opening. Sign in there; the message resends '
            'automatically once the session is back.',
      ),
    );
    notifyListeners();
    try {
      final orgUrl = codeMieOrgUrl(_baseUrl);
      final probeUrl =
          '${codeMieApiBase(orgUrl)}/v1/llm_models?include_all=true';
      // Belt and braces (the caller already checks): a base URL that does
      // not yield an ABSOLUTE probe would resolve against the extension
      // origin and 404 the poll forever.
      if (!(Uri.tryParse(probeUrl)?.hasScheme ?? false)) return;
      final models = await (codemieSignInPollOverride ?? pollCodeMieSignIn)(
        probe: () async {
          final result = await extFetchString(probeUrl);
          // Not an extension host: the auth-expired card stays the
          // manual path — end the poll instead of spinning 5 minutes.
          if (result == null) throw StateError('not an extension host');
          return result;
        },
        openLoginPage: () => unawaited(extOpenTab('$orgUrl/login')),
      );
      if (models == null) {
        _append(
          fa_ui.FaChatMessage(
            role: 'system',
            content:
                'CodeMie re-authorization did not complete — use the '
                'Authorize button on the error above to try again.',
          ),
        );
        return;
      }
      final text = _lastUserText;
      _append(
        fa_ui.FaChatMessage(
          role: 'system',
          content: text != null
              ? 'CodeMie session refreshed — resending your message…'
              : 'CodeMie session refreshed — send your message again.',
        ),
      );
      // Resend straight to the transport: NOT sendText — the original
      // user bubble (and its trajectory record) already exists.
      if (text != null && !_running) {
        _transport.sendPrompt(
          'p-${DateTime.now().microsecondsSinceEpoch}-$_promptSeq',
          text,
        );
      }
    } finally {
      _codemieReauthInFlight = false;
      notifyListeners();
    }
  }

  /// Synthesizes the assistant message one trajectory record wraps: the
  /// relay row carries only text (+ error), so api/provider/usage are
  /// static stand-ins — the ledger renders text, roles and times.
  AssistantMessage _assistantRecord(
    String text, {
    required DateTime timestamp,
    StopReason stopReason = StopReason.stop,
    String? errorMessage,
  }) => AssistantMessage(
    content: [TextContent(text: text)],
    api: 'openai-completions',
    provider: 'relay',
    model: _modelId,
    usage: Usage.zero,
    stopReason: stopReason,
    errorMessage: errorMessage,
    timestamp: timestamp,
  );

  /// User-given session titles, backed by the SW settings channel
  /// (`faSessionNames`): a rename on ANY surface (panel, desktop app,
  /// another tab) round-trips `settings_put` and lands here via the
  /// snapshot broadcast — file-backed stores never saw cross-surface
  /// renames ("renamed to test, reopened — not applied").
  late final SessionNamesStore namesStore = SessionNamesStore.hosted(
    _RelaySessionNamesPersistence(this),
  );

  @override
  SessionNamesStore? get namesStoreOverride => namesStore;

  /// The names half of the last SW settings snapshot.
  Map<String, String> get swSessionNames => {
    if (_lastSwSettings?['faSessionNames'] is Map)
      for (final entry in (_lastSwSettings!['faSessionNames'] as Map).entries)
        if (entry.value is String && (entry.value as String).isNotEmpty)
          '${entry.key}': entry.value as String,
  };

  /// The last full settings snapshot (raw, as broadcast by the SW).
  Map<String, dynamic>? _lastSwSettings;

  /// Persists [names] through `settings_put`: the SW merges per id, so
  /// concurrent renames of DIFFERENT sessions from two surfaces both
  /// survive; ids the snapshot still holds but the writer cleared go out
  /// as empty-string tombstones (the SW merge deletes on empty).
  void putSessionNames(Map<String, String> names) {
    final previous = swSessionNames;
    _transport.dispatch(
      SettingsPutMsg(
        settings: {
          'faSessionNames': {
            ...names,
            for (final id in previous.keys.where(
              (id) => !names.containsKey(id),
            ))
              id: '',
          },
        },
      ),
    );
  }

  // -- FaChatConnection ------------------------------------------------------
  // Reflects the SW connection once its snapshot landed; falls back to the
  // idle local defaults before that (the boot screens render early).

  @override
  String get providerKind =>
      _baseUrl.isNotEmpty ? 'openai-completions' : super.providerKind;

  @override
  String get activeBaseUrl =>
      _baseUrl.isNotEmpty ? _baseUrl : super.activeBaseUrl;

  @override
  String? get activeProviderId => null;

  @override
  String get modelId => _modelId.isNotEmpty ? _modelId : super.modelId;

  /// The SW-side session id (from hello_ack/attached); '' before attached.
  String get relaySessionId => _sessionId;

  Completer<void>? _readyCompleter = Completer<void>();

  /// Completes once the SW handshake landed (attached + first settings
  /// snapshot) so callers seeding UI state read real values. Bounded by
  /// [readyTimeout]; never throws.
  Future<void> get ready {
    final c = _readyCompleter;
    if (c == null) return Future.value();
    return c.future.timeout(
      readyTimeout,
      onTimeout: () {
        debugPrint('[fah][relay] ready TIMEOUT after $readyTimeout');
      },
    );
  }

  static const readyTimeout = Duration(seconds: 5);

  /// The SW's stored provider snapshot (settings_result `faProvider`), or
  /// null before the first snapshot arrives. Seeds the panel's provider
  /// registry so the models screens reflect the SW configuration.
  Map<String, String>? get swProvider =>
      _swProvider == null ? null : Map<String, String>.of(_swProvider!);
  Map<String, String>? _swProvider;

  /// The SW agent's tool state (tools_state), keyed by tool name.
  final _swTools = <String, bool>{};

  // -- transport plumbing ----------------------------------------------------

  void _onTransportEvent(UiTransportEvent event) {
    switch (event) {
      case ProtocolMessageReceived(:final message):
        _onProtocolMessage(message);
      case StateChanged(:final state):
        if (state is TransportReconnecting) {
          _error = 'reconnecting…';
          notifyListeners();
        } else if (state is TransportStreaming && !_running) {
          // Optimistic turn start (sendPrompt flips the link before the
          // SW's status mirror lands). Never CLEARED here: link phases
          // flicker (message_done → attached → tool_result → streaming)
          // across approval/tool waits inside ONE turn, which killed the
          // typing indicator mid-turn — the SW's status events are the
          // turn's ground truth (set/cleared in _onHostEvent).
          _running = true;
          notifyListeners();
        }
      case Dropped():
        _running = false;
        _error = 'extension service worker disconnected';
        // Staging round-trips in flight can never answer now (AC4): fail
        // them so a pending paste surfaces a note instead of hanging.
        for (final pending in _pendingExt.values) {
          if (!pending.isCompleted) {
            pending.completeError(
              StateError('extension service worker disconnected'),
            );
          }
        }
        _pendingExt.clear();
        notifyListeners();
      case Reconnected():
        _error = null;
        notifyListeners();
    }
  }

  /// Protocol-message dispatch, one handler per message type (issue
  /// #486). `UiProtocolMessage` is a sealed family of `final class`es —
  /// the table below is the dispatch, keyed by exact runtime type (the
  /// family admits no subclasses), and an unmapped type (the UI→SW-only
  /// messages, raw hello frames) stays the old no-op.
  void _onProtocolMessage(UiProtocolMessage message) {
    final handler = _protocolMessageHandlers[message.runtimeType];
    if (handler != null) handler(message);
  }

  /// Per-type handlers for [_onProtocolMessage]; unmapped types no-op.
  /// Lives in a field so the one-line adapters never count against any
  /// method's complexity.
  late final Map<Type, void Function(UiProtocolMessage)>
  _protocolMessageHandlers = {
    HelloAckMsg: (message) =>
        _onHelloAckMsg((message as HelloAckMsg).sessionId),
    AttachedMsg: (message) {
      final msg = message as AttachedMsg;
      _onAttachedMsg(msg.sessionId, msg.replay);
    },
    MessageDoneMsg: (message) =>
        _onMessageDoneMsg((message as MessageDoneMsg).message),
    ApprovalRequestMsg: (message) {
      final msg = message as ApprovalRequestMsg;
      _onApprovalRequestMsg(msg.id, msg.call, msg.reason);
    },
    StreamMsg: (message) => _onHostEvent((message as StreamMsg).event),
    SettingsResultMsg: (message) =>
        _onSettingsResultMsg((message as SettingsResultMsg).settings),
    ToolsStateMsg: (message) =>
        _onToolsStateMsg((message as ToolsStateMsg).tools),
    SessionsResultMsg: (message) =>
        _onSessionsResultMsg((message as SessionsResultMsg).sessions),
    ExtResultMsg: (message) {
      final msg = message as ExtResultMsg;
      _onExtResultMsg(msg.id, msg.ok, msg.data, msg.error);
    },
    ErrorMsg: (message) => _onErrorMsg((message as ErrorMsg).message),
  };

  /// A tool call awaits the human's decision.
  void _onApprovalRequestMsg(
    String id,
    Map<String, dynamic> call,
    String reason,
  ) {
    unawaited(_decideApproval(id, call, reason));
  }

  /// Answer to `sessions_query`: complete the awaiting panel query.
  void _onSessionsResultMsg(List<Map<String, dynamic>> sessions) {
    _sessionsQuery?.complete(sessions);
  }

  /// SW → UI protocol error: surface it in the panel's error slot.
  void _onErrorMsg(String message) {
    _error = message;
    notifyListeners();
  }

  /// Hello (re)syncs after boot, panel reload and SW reconnect. The SW
  /// may have switched its live session while we were gone — a missed
  /// session_new/session_open broadcast leaves hostedLiveId pointing at
  /// a session that renders NOWHERE (the SW excludes the live row from
  /// archives, the slot still holds the old id) and every selection dot
  /// disappears. Re-broadcast like an attach.
  void _onHelloAckMsg(String? sessionId) {
    final previousHello = _sessionId;
    _sessionId = sessionId ?? _sessionId;
    if (sessionId != null &&
        sessionId.isNotEmpty &&
        sessionId != previousHello) {
      onLiveSessionIdChanged?.call(sessionId);
    }
  }

  void _onAttachedMsg(String sessionId, List<Map<String, dynamic>> replay) {
    final previous = _sessionId;
    _sessionId = sessionId;
    _rebuild(replay);
    debugPrint(
      '[fah][relay] attached: session=$sessionId replay=${replay.length}'
      '${previous.isNotEmpty && previous != sessionId ? ' (was $previous)' : ''}',
    );
    if (sessionId.isNotEmpty && sessionId != previous) {
      debugPrint(
        '[fah][relay] live session switched: $previous → $sessionId '
        '(session_new/session_open from this or another surface)',
      );
      onLiveSessionIdChanged?.call(sessionId);
    }
    // Pick up the SW's persisted provider/model (chrome.storage) so the
    // composer reflects reality; reconfigure() writes back the same way.
    _transport.dispatch(const SettingsQueryMsg());
    debugPrint('[fah][relay] settings_query sent');
  }

  void _onMessageDoneMsg(Map<String, dynamic> message) {
    if ((message['role'] as String? ?? 'assistant') == 'user') {
      // Composer sends were echoed locally at sendText time; the
      // matching live row is that echo's SW copy (consume, don't
      // render). A NON-matching row is host-initiated — inbound
      // hub/DAP/bridge mail — and must render at ARRIVAL with the
      // attributed text verbatim (issue #320; it used to be dropped
      // and the mail stayed invisible until a reload).
      final content = _stripTurnContext(message['text'] as String? ?? '');
      // FIFO consume: each steered send matches its own SW copy
      // (several steers may queue inside one boundary window).
      if (_pendingEchoes.remove(content)) {
        return;
      }
      _append(fa_ui.FaChatMessage(role: 'user', content: content));
      _trajectoryAppend(
        UserMessage.text(content, timestamp: _rowTimestamp(message)),
      );
      notifyListeners();
    } else {
      _finishAssistant(message);
    }
  }

  /// Settings snapshots complete `ready` once a live session is attached.
  void _onSettingsResultMsg(Map<String, dynamic> settings) {
    _applySwSettings(settings);
    final c = _readyCompleter;
    if (c != null && !_sessionId.isEmpty) {
      _readyCompleter = null;
      c.complete();
    }
  }

  void _onToolsStateMsg(List<UiToolState> tools) {
    _swTools
      ..clear()
      ..addEntries([for (final t in tools) MapEntry(t.name, t.enabled)]);
    notifyListeners();
  }

  void _onExtResultMsg(
    String id,
    bool ok,
    Map<String, dynamic>? data,
    String? error,
  ) {
    final pending = _pendingExt.remove(id);
    if (pending != null && !pending.isCompleted) {
      ok
          ? pending.complete(data ?? const <String, dynamic>{})
          : pending.completeError(StateError(error ?? 'ext op failed'));
    }
  }

  /// Replays the SW ring after (re)attach: full rebuild, oldest first.
  void _rebuild(List<Map<String, dynamic>> replay) {
    _messages.clear();
    _currentAssistant = null;
    _currentThinking = null;
    _pendingEchoes.clear();
    _pendingMailRow = null;
    // New session, new ledger — replay rows rebuild it record by record.
    _trajectoryFeed.reset();
    _trajectoryLastId = null;
    for (final entry in replay) {
      final event = entry['event'];
      // dartify() (the port transport decodes JS objects) yields
      // Map<Object?, Object?> for NESTED maps — a plain `is
      // Map<String, dynamic>` check silently dropped EVERY row and the
      // panel rendered "No messages yet" against a delivered replay.
      if (event is Map) {
        _onHostEvent(Map<String, dynamic>.from(event), silent: true);
      }
    }
    notifyListeners();
  }

  /// Host event dispatch. Events split into two families — streaming
  /// conversation content (delta/thinking_delta/message_done) and
  /// state/meta (everything else); each family dispatches to one handler
  /// per event type, and unknown types keep the old no-op-and-repaint.
  void _onHostEvent(Map<String, dynamic> event, {bool silent = false}) {
    switch (event['type']) {
      case 'delta':
      case 'thinking_delta':
      case 'message_done':
        _onHostStreamEvent(event, silent: silent);
      default:
        _onHostStateEvent(event, silent: silent);
    }
  }

  /// Streaming conversation content: assistant text deltas, reasoning
  /// deltas, and turn-final message_done. Always repaints when live.
  void _onHostStreamEvent(Map<String, dynamic> event, {bool silent = false}) {
    switch (event['type']) {
      case 'delta':
        _onHostDeltaEvent(event);
      case 'thinking_delta':
        _onHostThinkingDeltaEvent(event);
      case 'message_done':
        _onHostMessageDoneEvent(event, silent);
    }
    if (!silent) {
      notify(
        tailUpdate:
            event['type'] == 'delta' || event['type'] == 'thinking_delta',
      );
    }
  }

  /// Assistant text delta: append to the streaming partial (creating it
  /// on the first delta of the turn).
  void _onHostDeltaEvent(Map<String, dynamic> event) {
    _currentAssistant ??= _append(
      fa_ui.FaChatMessage(role: 'assistant', content: ''),
    );
    _currentAssistant!.content += event['text'] as String? ?? '';
  }

  /// Reasoning stream from the model: its own collapsible bubble (same
  /// shape the local AgentService renders), never merged into the
  /// assistant text. A new turn starts a fresh bubble — _finishAssistant
  /// clears the current one.
  void _onHostThinkingDeltaEvent(Map<String, dynamic> event) {
    _currentThinking ??= _append(
      fa_ui.FaChatMessage(role: 'thinking', content: ''),
    );
    _currentThinking!.content += event['text'] as String? ?? '';
  }

  /// Turn-final message_done: user echoes render only in replays (live
  /// sends were echoed locally — see [_onMessageDoneMsg]); everything
  /// else finalizes the assistant turn.
  void _onHostMessageDoneEvent(Map<String, dynamic> event, bool silent) {
    if ((event['role'] as String? ?? 'assistant') == 'user') {
      // The composer echo is reconciled in the live path; replay has no
      // local echo, so the copy is needed there.
      if (silent) {
        final content = _stripTurnContext(event['text'] as String? ?? '');
        _append(fa_ui.FaChatMessage(role: 'user', content: content));
        _trajectoryAppend(
          UserMessage.text(content, timestamp: _rowTimestamp(event)),
        );
      }
    } else {
      _finishAssistant(event, silent: silent);
    }
  }

  /// State/meta events: tool results, run status, routed mail, errors
  /// and SW diagnostics. Any unknown type falls through to the
  /// diagnostics handler, which ignores it — no-op plus repaint, exactly
  /// like the pre-split switch.
  void _onHostStateEvent(Map<String, dynamic> event, {bool silent = false}) {
    switch (event['type']) {
      case 'tool_result':
      case 'status':
        _onHostProgressEvent(event, silent: silent);
      case 'mail_routed':
        _onHostMailRoutedEvent(event, silent);
      case 'notice':
        _onHostNoticeEvent(event, silent);
      default:
        _onHostDiagnosticsEvent(event, silent: silent);
    }
  }

  /// gh-2059 (gh-1077 AC2 shape): a SW-side compaction receipt/failure —
  /// an in-chat system row, exactly like the app's own compaction
  /// notices. Live events repaint immediately; the SW's event ring
  /// replays them to the next attaching panel.
  void _onHostNoticeEvent(Map<String, dynamic> event, bool silent) {
    _append(
      fa_ui.FaChatMessage(
        role: 'system',
        content: event['text'] as String? ?? '',
      ),
    );
    if (!silent) notifyListeners();
  }

  /// Per-turn progress: the tool_result row and the running/provider
  /// status snapshot.
  void _onHostProgressEvent(Map<String, dynamic> event, {bool silent = false}) {
    if (event['type'] == 'tool_result') {
      _onHostToolResultEvent(event);
    } else {
      _onHostStatusEvent(event);
    }
    if (!silent) notifyListeners();
  }

  /// Tool result row: chat bubble with tool name/error marker plus its
  /// trajectory record.
  void _onHostToolResultEvent(Map<String, dynamic> event) {
    final toolText = event['text'] as String? ?? '';
    final toolName = event['toolName'] as String?;
    final toolIsError = event['isError'] as bool? ?? false;
    _append(
      fa_ui.FaChatMessage(
        role: 'tool',
        content: toolText,
        toolName: toolName,
        isError: toolIsError,
      ),
    );
    _trajectoryAppend(
      ToolResultMessage(
        toolCallId: '',
        toolName: toolName ?? 'tool',
        content: [TextContent(text: toolText)],
        isError: toolIsError,
        timestamp: _rowTimestamp(event),
      ),
    );
  }

  /// Run status snapshot: running flag, provider trio, pending mail.
  void _onHostStatusEvent(Map<String, dynamic> event) {
    _running = event['running'] as bool? ?? _running;
    final provider = event['provider'];
    if (provider is Map) {
      _modelId = provider['model'] as String? ?? _modelId;
      _baseUrl = provider['baseUrl'] as String? ?? _baseUrl;
    }
    _syncPendingMail(event['mail']);
  }

  /// Issue #320 AC4: the session binding re-pointed the live session for
  /// inbound mail — say so instead of silently moving the conversation
  /// out from under the user.
  void _onHostMailRoutedEvent(Map<String, dynamic> event, bool silent) {
    _append(
      fa_ui.FaChatMessage(
        role: 'system',
        content:
            'mail from ${event['from']} routed to session '
            '${event['sessionId']}',
      ),
    );
    // Paint NOW — _append alone does not notify, and the notice must not
    // wait for the routed turn's first delta.
    if (!silent) notifyListeners();
  }

  /// Errors and SW-side diagnostics (provider response/terminal events):
  /// the SW console is a separate DevTools window nobody opens, so the
  /// lines ride the relay into THIS console — visible next to the
  /// [fah][relay] lines when an empty turn needs a cause. Unknown event
  /// types land here too and are ignored.
  void _onHostDiagnosticsEvent(
    Map<String, dynamic> event, {
    bool silent = false,
  }) {
    if (event['type'] == 'error') {
      final errorText = event['error'] as String? ?? 'unknown relay error';
      _error = errorText;
      _pendingEchoes.clear();
      // gh-2796 AC4 (review PRT_kwDOTXdlLc7LEQxl): the error slot had no
      // renderer on the main panel chat — the "Connect a provider" turn
      // refusal (and every other host error) was invisible there,
      // indistinguishable from a hang. Surface it as a system row,
      // exactly like the notice path; the slot stays for the surfaces
      // that render it (voice chat panel).
      _append(fa_ui.FaChatMessage(role: 'system', content: errorText));
    } else if (event['type'] == 'debug') {
      debugPrint('[fah][sw] ${event['text']}');
    }
    if (!silent) notifyListeners();
  }

  /// Replaces the streaming partial (if any) with the finalized message.
  /// The SW's merged settings snapshot (settings_result): the provider
  /// trio feeds the models screens and the composer.
  void _applySwSettings(Map<String, dynamic> settings) {
    _lastSwSettings = settings;
    // Another surface's renames (or this one's echo) ride the snapshot —
    // sync the hosted names store (no-op when nothing changed).
    namesStore.syncFromSnapshot(swSessionNames);
    // The SW gate OWNS the approval mode: forward it so the mode selector
    // and the approval dialog's yolo checkbox render the real gate state
    // instead of the shell default (issue #380 AC5). Apply silently — a
    // settings_put back would just loop the broadcast.
    final mode = approvalModeFromLabel(settings['faApproval'] as String?);
    if (mode != null && mode != approval.mode) {
      approval.mode = mode;
      notifyListeners();
    }
    final provider = settings['faProvider'];
    debugPrint(
      '[fah][relay] settings snapshot: hasProvider=${provider != null} '
      'keys=${settings.keys.toList()}',
    );
    if (provider is Map) {
      _modelId = '${provider['model'] ?? ''}'.trim();
      _baseUrl = '${provider['baseUrl'] ?? ''}'.trim();
      debugPrint(
        '[fah][relay] snapshot applied: model=$_modelId baseUrl=$_baseUrl',
      );
      _swProvider = {
        'baseUrl': _baseUrl,
        'model': _modelId,
        'apiKey': '${provider['apiKey'] ?? ''}',
      };
      notifyListeners();
    }
  }

  /// The Tools section renders the SW agent's registry, not a local one:
  /// every SW tool is capability-present; the enabled flag is the SW's.
  @override
  Map<String, ResolvedToolAvailability> get toolAvailability => {
    // Host-bound family (issue #327 AC5): the extension never hosts
    // Office.js, so the outlook.* tools render as a gated row with the
    // add-in-only reason instead of staying silent.
    'outlook': const ResolvedToolAvailability(
      enabled: false,
      scope: ToolScope.builtin,
      capabilityPresent: false,
      reason: 'available in the Outlook add-in host only',
    ),
    for (final entry in _swTools.entries)
      entry.key: ResolvedToolAvailability(
        enabled: entry.value,
        scope: ToolScope.builtin,
        capabilityPresent: true,
      ),
  };

  /// Tool toggles travel as `tools_put`; the local map updates
  /// optimistically and the SW's tools_state confirms (or corrects).
  @override
  Future<void> setToolEnabled(String id, bool enabled) async {
    if (!_swTools.containsKey(id) || _swTools[id] == enabled) return;
    _swTools[id] = enabled;
    notifyListeners();
    _transport.dispatch(
      ToolsPutMsg(
        tools: [UiToolState(name: id, enabled: enabled)],
      ),
    );
  }

  /// Settings save from the panel UI goes over the wire as `settings_put`:
  /// the SW persists it to chrome.storage and reconfigures its agent. The
  /// local (idle) agent is deliberately never touched — the panel holds no
  /// provider state of its own in extension mode.
  ///
  /// gh-1044 I1: the same add-provider-flow refusal the base implements —
  /// a restore-shaped `settings_put` is dropped while an add flow is
  /// latched; the flow's own switch (`fromProviderAddFlow`) goes through.
  @override
  Future<void> reconfigure(
    AgentConfig config, {
    bool fromProviderAddFlow = false,
  }) async {
    // The shared predicate (the base owns the refusal rule — one shape,
    // no drift); the refusal itself is the shared guard seam's exception.
    if (reconfigureRefusedByAddFlow(fromProviderAddFlow)) {
      throwAddFlowRefusal(
        logPrefix: '[fah][relay]',
        depth: providerAddFlowDepth,
      );
    }
    // Issue #327: the same guard the local service runs in reconfigure -
    // the relay override dispatched settings_put blindly (the exact
    // surface where an OpenRouter-format model id rode a CodeMie
    // connection). Refuse BEFORE the SW ever sees the connection.
    final problem = providerConnectionProblem(
      providerRegistry,
      config,
      extensionHost: isExtensionHost(),
    );
    if (problem != null) {
      debugPrint('[fah][relay] reconfigure refused: $problem');
      _error = problem;
      notifyListeners();
      throw ProviderConnectionException(problem);
    }
    debugPrint(
      '[fah][relay] reconfigure -> settings_put: '
      'baseUrl=${config.baseUrl} model=${config.modelId} '
      'key.len=${config.apiKey.length}',
    );
    _modelId = config.modelId;
    _baseUrl = config.baseUrl;
    final k = config.apiKey;
    _transport.dispatch(
      SettingsPutMsg(
        settings: {
          'faProvider': {
            'baseUrl': config.baseUrl,
            'apiKey': k,
            'model': config.modelId,
          },
        },
      ),
    );
    notifyListeners();
  }

  void _finishAssistant(Map<String, dynamic> message, {bool silent = false}) {
    final role = message['role'] as String? ?? 'assistant';
    final text = message['text'] as String? ?? '';
    debugPrint('[fah][relay] message_done role=$role len=${text.length}');
    // The streaming partial is replaced by the finalized message.
    final partial = _currentAssistant;
    if (partial != null) _messages.remove(partial);
    _currentAssistant = null;
    // The finished thinking bubble stays on screen; the next turn's
    // reasoning opens a fresh one.
    _currentThinking = null;
    if (_finishAssistantError(message, role, silent: silent)) return;
    _finishAssistantContent(message, role, text);
    notifyListeners();
  }

  /// An errored turn (expired SSO session, gateway failure) carries its
  /// message in the `error` field with an EMPTY text — surface it as an
  /// error bubble (the [[auth-expired:…]] marker renders the
  /// re-authorize card), never as the "empty response" placeholder.
  /// Returns true when [message] WAS such an error row and is fully
  /// handled (the caller must stop processing).
  bool _finishAssistantError(
    Map<String, dynamic> message,
    String role, {
    required bool silent,
  }) {
    final errorText = message['error'] as String?;
    if (role != 'assistant' || errorText == null || errorText.isEmpty) {
      return false;
    }
    _append(
      fa_ui.FaChatMessage(role: 'assistant', content: errorText, isError: true),
    );
    _trajectoryAppend(
      _assistantRecord(
        errorText,
        timestamp: _rowTimestamp(message),
        stopReason: StopReason.error,
        errorMessage: errorText,
      ),
    );
    _maybeAutoReauthCodemie(errorText, silent: silent);
    notifyListeners();
    return true;
  }

  /// The CLI restarts CodeMie SSO the moment the saved cookie is expired;
  /// the extension does the same reactively — open the login tab and
  /// resend, no manual Authorize click needed. LIVE failures only: a
  /// replayed historical error row must not fire the flow at every boot
  /// (and `_baseUrl` may still be empty before the settings snapshot
  /// lands — a relative probe URL then resolves against the extension
  /// origin and 404s forever).
  void _maybeAutoReauthCodemie(String errorText, {required bool silent}) {
    if (!silent &&
        authExpiredProvider(errorText) == 'codemie' &&
        (Uri.tryParse(_baseUrl)?.hasScheme ?? false)) {
      unawaited(_autoReauthCodemie());
    }
  }

  /// Renders the finalized non-error row by role: tool rows carry the
  /// tool name, an empty assistant turn renders the "empty response"
  /// placeholder unless the turn made tool calls (see
  /// [_finishEmptyAssistant]), assistant text rows also append their
  /// trajectory record, and anything else appends verbatim.
  void _finishAssistantContent(
    Map<String, dynamic> message,
    String role,
    String text,
  ) {
    if (role == 'tool') {
      _append(
        fa_ui.FaChatMessage(
          role: 'tool',
          content: text,
          toolName: message['toolName'] as String?,
        ),
      );
      return;
    }
    if (role != 'assistant') {
      _append(fa_ui.FaChatMessage(role: role, content: text));
      return;
    }
    if (text.isEmpty) {
      _finishEmptyAssistant(message);
      return;
    }
    _append(fa_ui.FaChatMessage(role: role, content: text));
    _trajectoryAppend(
      _assistantRecord(text, timestamp: _rowTimestamp(message)),
    );
  }

  /// An assistant turn with no text: a tool-call-only turn legitimately
  /// has no text — the tool_result rows that follow tell the story; a
  /// placeholder here reads like a failure mid-flow (the approval dialog
  /// opens while the empty bubble is already on screen).
  void _finishEmptyAssistant(Map<String, dynamic> message) {
    final toolCalls = message['toolCalls'];
    final hasToolCalls = toolCalls is List && toolCalls.isNotEmpty;
    if (!hasToolCalls) {
      _append(
        fa_ui.FaChatMessage(
          content: fa_ui.emptyResponsePlaceholder,
          role: 'assistant',
        ),
      );
    }
  }

  fa_ui.FaChatMessage _append(fa_ui.FaChatMessage message) {
    _messages.add(message);
    return message;
  }

  /// The mid-run mail indicator (issue #320 AC3): one system row while
  /// inbound mail waits for the next step boundary, removed on the
  /// drain refresh that delivers it.
  fa_ui.FaChatMessage? _pendingMailRow;

  void _syncPendingMail(Object? mail) {
    final map = mail is Map ? mail : null;
    final pending = (map?['pending'] as num?)?.toInt() ?? 0;
    if (pending <= 0) {
      if (_pendingMailRow != null) {
        _messages.remove(_pendingMailRow);
        _pendingMailRow = null;
        notifyListeners();
      }
      return;
    }
    final senders = {
      for (final s in map?['senders'] as List? ?? const []) '$s',
    }.join(', ');
    final text =
        '$pending queued message${pending == 1 ? '' : 's'} from '
        '$senders — will land at the next step boundary';
    if (_pendingMailRow != null) {
      _pendingMailRow!.content = text;
    } else {
      _pendingMailRow = _append(
        fa_ui.FaChatMessage(role: 'system', content: text),
      );
    }
    notifyListeners();
  }

  /// Replay/live rows carry the SW's per-turn `[context] …` header; it
  /// is plumbing, not conversation — strip it for display and matching.
  static String _stripTurnContext(String raw) {
    final at = raw.indexOf('\n');
    return raw.startsWith('[context] ') && at > 0 ? raw.substring(at + 1) : raw;
  }

  Future<void> _decideApproval(
    String id,
    Map<String, dynamic> call,
    String reason,
  ) async {
    final handler = _approvalHandler;
    if (handler == null) {
      // No UI mounted: stay silent. The decision belongs to a surface that
      // can actually ask the human — another panel client (or the e2e
      // driver) may answer; the SW's 120s timeout is the conservative
      // backstop and denies with a note if nobody does. An instant deny
      // here once raced ahead of the real UI and recorded a denial the
      // user never chose.
      debugPrint(
        '[fah][relay] approval id=$id has no handler — leaving it unanswered',
      );
      return;
    }
    final summary = call['toolName'] as String? ?? 'tool';
    debugPrint('[fah][relay] approval dialog open id=$id tool=$summary');
    late final ApprovalDecision decision;
    try {
      decision = await handler(
        ApprovalRequest(
          toolName: summary,
          tier: ApprovalTier.exec,
          arguments: call,
          reason: reason,
        ),
      );
    } on Object catch (error) {
      // The surface owes an answer, but the caller is unawaited — a
      // rethrow would vanish into an unhandled async error. Log and deny.
      debugPrint(
        '[fah][relay] approval handler threw: $error — denying id=$id',
      );
      _transport.dispatch(ApprovalResponseMsg(id: id, decision: 'deny'));
      return;
    }
    debugPrint('[fah][relay] approval answered id=$id decision=$decision');
    _transport.dispatch(
      ApprovalResponseMsg(
        id: id,
        decision: decision == ApprovalDecision.deny ? 'deny' : 'allow',
      ),
    );
  }
}

/// [SessionNamesPersistence] over the relay's settings channel: reads the
/// names half of the last SW snapshot, writes through `settings_put`.
final class _RelaySessionNamesPersistence implements SessionNamesPersistence {
  _RelaySessionNamesPersistence(this._service);

  final RelayAgentService _service;

  @override
  Map<String, String> read() => _service.swSessionNames;

  @override
  Future<void> write(Map<String, String> names) async =>
      _service.putSessionNames(names);
}
