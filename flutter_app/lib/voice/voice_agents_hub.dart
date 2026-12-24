// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:flutter/foundation.dart';

/// Panel/app id of the built-in native Voice Chat app.
const String voiceChatPanelAppId = 'voice_chat';

/// One live voice agent: bound to one MAIN session (`sessionId`), with its
/// own [VoiceLiveService] (its `main` = that session, its own call history,
/// mailbox `<sessionId>/voice` and per-session voice settings).
class VoiceAgentEntry {
  VoiceAgentEntry({
    required this.sessionId,
    required this.title,
    required this.service,
    required this.agentService,
    this.folder = '',
  });

  /// Main session this voice agent belongs to.
  final String sessionId;

  /// Display title of the main session (the agent's call tile label).
  String title;

  /// Project folder basename the main session is bound to, when known.
  String folder;

  /// Shell-owned live voice controller for this session.
  final VoiceLiveService service;

  /// The session's [AgentService] (media store, active session binding).
  final AgentService agentService;
}

/// The shell's voice-agent registry: one entry per main session whose voice
/// agent exists, the currently selected agent (the Voice Chat panel's
/// roster navigation) and change notifications for the panel and rail.
///
/// Listens to every [VoiceLiveService] so the panel/rail re-render on
/// listening/speaking/transcript changes without owning or disposing the
/// controllers (the shell owns their lifetime).
class VoiceAgentsHub extends ChangeNotifier {
  final Map<String, VoiceAgentEntry> _entries = {};
  final Map<String, VoidCallback> _serviceListeners = {};
  String? _selectedSessionId;

  /// All known voice agents, in registration order.
  List<VoiceAgentEntry> get agents => List.unmodifiable(_entries.values);

  /// The selected agent (falls back to the first registered agent).
  VoiceAgentEntry? get selected {
    final id = _selectedSessionId;
    final byId = id == null ? null : _entries[id];
    if (byId != null) return byId;
    if (_entries.isEmpty) return null;
    return _entries.values.first;
  }

  /// Currently selected main-session id, when set.
  String? get selectedSessionId => _selectedSessionId;

  /// The agent entry for [sessionId], when it exists.
  VoiceAgentEntry? entry(String sessionId) => _entries[sessionId];

  /// Registers (or updates) the voice agent for [sessionId]. Returns the
  /// entry; re-registering a new service disposes the old listener binding
  /// (the shell owns disposal of the service itself).
  VoiceAgentEntry register({
    required String sessionId,
    required String title,
    required VoiceLiveService service,
    required AgentService agentService,
    String folder = '',
  }) {
    service.setRoomIdentity(title: title, folder: folder);
    final previous = _entries[sessionId];
    if (previous != null && identical(previous.service, service)) {
      previous.title = title;
      previous.folder = folder;
      _syncMicOwnership();
      notifyListeners();
      return previous;
    }
    final oldListener = _serviceListeners.remove(sessionId);
    if (previous != null && oldListener != null) {
      previous.service.removeListener(oldListener);
    }
    final entry = VoiceAgentEntry(
      sessionId: sessionId,
      title: title,
      service: service,
      agentService: agentService,
      folder: folder,
    );
    _entries[sessionId] = entry;
    void onServiceChanged() {
      _syncMicOwnership();
      notifyListeners();
    }

    _serviceListeners[sessionId] = onServiceChanged;
    service.addListener(onServiceChanged);
    if (_selectedSessionId == null ||
        !_entries.containsKey(_selectedSessionId)) {
      _selectedSessionId = sessionId;
    }
    _syncMicOwnership();
    notifyListeners();
    return entry;
  }

  /// Exactly one voice agent owns the call microphone: the selected agent
  /// when it is on the call, otherwise the first active agent. Other live
  /// agents stay parked (they still hear peer turns and speak, but never
  /// open a competing recorder — this also keeps a single AIN realtime STT
  /// stream on the wire).
  void _syncMicOwnership() {
    final selected = _entries[_selectedSessionId];
    String? ownerId;
    if (selected != null && selected.service.isActive) {
      ownerId = selected.sessionId;
    } else {
      for (final entry in _entries.values) {
        if (entry.service.isActive) {
          ownerId = entry.sessionId;
          break;
        }
      }
    }
    for (final entry in _entries.values) {
      entry.service.setMicSuspended(entry.sessionId != ownerId);
    }
  }

  /// Whether every active voice agent is currently muted (false when no
  /// agent is active).
  bool get allActiveMuted {
    final active = _entries.values.where((entry) => entry.service.isActive);
    if (active.isEmpty) return false;
    return active.every((entry) => entry.service.muted);
  }

  /// Mute-all / unmute-all: if any active agent is unmuted, mute every
  /// active agent; otherwise unmute all of them.
  void toggleMuteAll() {
    final active = _entries.values
        .where((entry) => entry.service.isActive)
        .toList();
    if (active.isEmpty) return;
    final target = active.any((entry) => !entry.service.muted);
    for (final entry in active) {
      entry.service.setMuted(target);
    }
    notifyListeners();
  }

  /// Starts every idle voice agent (the central Start call button when the
  /// panel has more than one agent). Individual calls stay on the tile
  /// phone buttons.
  void startGroupCall() {
    for (final entry in _entries.values) {
      final service = entry.service;
      if (!service.isActive) {
        // start() refreshes the model-setup flags itself; do not skip an
        // agent here — the central Start call must (re)start everyone.
        unawaited(service.start());
      }
    }
    _syncMicOwnership();
    notifyListeners();
  }

  /// Selects the agent for [sessionId] (roster navigation).
  void select(String sessionId) {
    if (!_entries.containsKey(sessionId)) return;
    if (_selectedSessionId == sessionId) return;
    _selectedSessionId = sessionId;
    _syncMicOwnership();
    notifyListeners();
  }

  /// Removes the agent for [sessionId] (its main session was closed).
  void remove(String sessionId) {
    final entry = _entries.remove(sessionId);
    if (entry == null) return;
    _unbindService(sessionId);
    if (_selectedSessionId == sessionId) {
      _selectedSessionId = _entries.keys.firstOrNull;
    }
    _syncMicOwnership();
    notifyListeners();
  }

  void _unbindService(String sessionId) {
    final entry = _entries[sessionId];
    final listener = _serviceListeners.remove(sessionId);
    if (entry != null && listener != null) {
      entry.service.removeListener(listener);
    }
  }

  /// Drops listeners without disposing the services (the shell disposes
  /// them; a hub teardown must not touch the audio graph).
  void detach() {
    for (final id in _serviceListeners.keys.toList()) {
      _unbindService(id);
    }
    _entries.clear();
    _selectedSessionId = null;
  }

  @override
  void dispose() {
    detach();
    super.dispose();
  }
}
