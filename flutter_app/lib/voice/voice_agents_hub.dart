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
/// agent exists and change notifications for the panel and rail. There is
/// no selected agent: the call is shared (one microphone fan-out + one
/// shared transcript), so panel controls act on the whole group.
///
/// Listens to every [VoiceLiveService] so the panel/rail re-render on
/// listening/speaking/transcript changes without owning or disposing the
/// controllers (the shell owns their lifetime).
class VoiceAgentsHub extends ChangeNotifier {
  final Map<String, VoiceAgentEntry> _entries = {};
  final Map<String, VoidCallback> _serviceListeners = {};

  /// All known voice agents, in registration order.
  List<VoiceAgentEntry> get agents => List.unmodifiable(_entries.values);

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
    void onServiceChanged() => notifyListeners();
    _serviceListeners[sessionId] = onServiceChanged;
    service.addListener(onServiceChanged);
    notifyListeners();
    return entry;
  }

  /// The active agent currently holding the shared microphone, if any.
  VoiceAgentEntry? get _recordingEntry => _entries.values
      .where(
        (entry) =>
            entry.service.isActive &&
            entry.service.isRecording &&
            !entry.service.muted,
      )
      .firstOrNull;

  /// Shared user microphone level (0..1) for the bottom input waveform.
  double get userMicLevel => _recordingEntry?.service.meterLevel ?? 0.0;

  /// Whether the user microphone is actively capturing speech right now.
  bool get userMicActive => _recordingEntry != null;

  /// Animation phase of the shared microphone waveform.
  double get userMicWavePhase => _recordingEntry?.service.wavePhase ?? 0.0;

  /// Whether every active voice agent is currently muted (false when no
  /// agent is active).
  bool get allActiveMuted {
    final active = _entries.values.where((entry) => entry.service.isActive);
    if (active.isEmpty) return false;
    return active.every((entry) => entry.service.muted);
  }

  /// Whether any voice agent currently has an active call.
  bool get anyActive => _entries.values.any((entry) => entry.service.isActive);

  /// Whether any active agent is paused.
  bool get anyPlaybackPaused => _entries.values.any(
    (entry) => entry.service.isActive && entry.service.playbackPaused,
  );

  /// Pauses every active agent if any is playing; otherwise resumes all.
  Future<void> togglePauseAll() async {
    final active = _entries.values
        .where((entry) => entry.service.isActive)
        .toList(growable: false);
    if (active.isEmpty) return;
    final pause = active.any((entry) => !entry.service.playbackPaused);
    await Future.wait(
      active.map(
        (entry) => pause
            ? entry.service.pausePlayback()
            : entry.service.resumePlayback(),
      ),
    );
    notifyListeners();
  }

  /// Stops playback on every active agent without ending the calls.
  Future<void> stopPlaybackAll() async {
    final active = _entries.values
        .where((entry) => entry.service.isActive)
        .toList(growable: false);
    await Future.wait(active.map((entry) => entry.service.stopPlayback()));
    notifyListeners();
  }

  /// Speaks/interrupts through whichever agent currently owns the shared
  /// microphone (falls back to the first active agent).
  Future<void> onSharedMicTap() async {
    final entry =
        _recordingEntry ??
        _entries.values.where((entry) => entry.service.isActive).firstOrNull;
    if (entry == null) return;
    await entry.service.onMicTap();
    notifyListeners();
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
    notifyListeners();
  }

  /// Ends the call for every active agent (the central End-call control):
  /// all of them stop listening/speaking and return to idle.
  Future<void> endGroupCall() async {
    final active = _entries.values
        .where((entry) => entry.service.isActive)
        .toList(growable: false);
    await Future.wait(active.map((entry) => entry.service.stop()));
    notifyListeners();
  }

  /// Removes the agent for [sessionId] (its main session was closed).
  void remove(String sessionId) {
    final entry = _entries.remove(sessionId);
    if (entry == null) return;
    _unbindService(sessionId);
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
  }

  @override
  void dispose() {
    detach();
    super.dispose();
  }
}
