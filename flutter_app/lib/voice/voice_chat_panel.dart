// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;

import 'package:fa/services/agent_service.dart';
import 'package:fa/services/voice_live_service.dart';
import 'package:fa/voice/voice_agents_hub.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;

/// Opens the shared ASR/TTS model picker for a voice agent's service.
typedef VoiceSlotSettingsOpener =
    Future<void> Function(AgentService service, String slot);

/// Opens the shared Voice-chat model settings page for a voice agent.
typedef VoiceModelsSettingsOpener = Future<void> Function(AgentService service);

/// The Voice Chat panel's content: a call roster of voice agents (one per
/// main session) and the selected agent's Teams/Zoom-style call stage with
/// its own controls and per-session settings popover.
class VoiceChatPanelView extends StatelessWidget {
  /// Creates the view.
  const VoiceChatPanelView({
    super.key,
    required this.hub,
    this.onOpenSlotSettings,
    this.onOpenModelsSettings,
    this.onStartActiveVoice,
    this.onOpenSession,
  });

  /// Voice agents registry.
  final VoiceAgentsHub hub;

  /// Opens a media-slot model picker for a service.
  final VoiceSlotSettingsOpener? onOpenSlotSettings;

  /// Opens the Voice chat model settings page.
  final VoiceModelsSettingsOpener? onOpenModelsSettings;

  /// Starts voice on the active session (empty state CTA).
  final VoidCallback? onStartActiveVoice;

  /// Opens a persisted voice-call child session (recent sessions list).
  final ValueChanged<String>? onOpenSession;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: hub,
      builder: (context, _) {
        final agents = hub.agents;
        final scheme = Theme.of(context).colorScheme;
        if (agents.isEmpty) {
          return _VoiceEmptyState(onStartActiveVoice: onStartActiveVoice);
        }
        final selected = hub.selected ?? agents.first;
        return LayoutBuilder(
          builder: (context, constraints) {
            final columns = agents.length == 1
                ? 1
                : constraints.maxWidth >= 640
                ? 3
                : constraints.maxWidth >= 300
                ? 2
                : 1;
            final stage = _VoiceAgentStage(
              key: ValueKey('voice-stage-${selected.sessionId}'),
              entry: selected,
              hub: hub,
              onStartGroupCall: agents.length > 1 ? hub.startGroupCall : null,
              onOpenSlotSettings: onOpenSlotSettings,
              onOpenModelsSettings: onOpenModelsSettings,
            );
            return Container(
              color: scheme.surface,
              child: Column(
                children: [
                  ...[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 8, 0),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'VOICE AGENTS',
                              key: const ValueKey('voiceAgentsHeading'),
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    letterSpacing: 0.9,
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onSurfaceVariant,
                                  ),
                            ),
                          ),
                          if (agents.any((agent) => agent.service.isActive))
                            TextButton.icon(
                              key: const ValueKey('voice-agents-mute-all'),
                              onPressed: hub.toggleMuteAll,
                              icon: Icon(
                                hub.allActiveMuted
                                    ? Icons.mic_rounded
                                    : Icons.mic_off_rounded,
                                size: 15,
                              ),
                              label: Text(
                                hub.allActiveMuted ? 'Unmute all' : 'Mute all',
                              ),
                              style: TextButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                textStyle: Theme.of(context)
                                    .textTheme
                                    .labelSmall
                                    ?.copyWith(fontWeight: FontWeight.w600),
                              ),
                            ),
                        ],
                      ),
                    ),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: constraints.maxHeight * 0.4,
                      ),
                      child: GridView.builder(
                        key: const ValueKey('voiceAgentsGrid'),
                        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
                        shrinkWrap: true,
                        primary: false,
                        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                          crossAxisCount: columns,
                          crossAxisSpacing: 8,
                          mainAxisSpacing: 8,
                          mainAxisExtent: 104,
                        ),
                        itemCount: agents.length,
                        itemBuilder: (context, index) {
                          final agent = agents[index];
                          return _VoiceAgentCard(
                            entry: agent,
                            selected: agent.sessionId == selected.sessionId,
                            onTap: () => hub.select(agent.sessionId),
                            onSettings: () => unawaited(
                              _showVoiceSettingsDialog(
                                context,
                                agent,
                                onOpenSlotSettings: onOpenSlotSettings,
                                onOpenModelsSettings: onOpenModelsSettings,
                              ),
                            ),
                            onRemove: () {
                              if (agent.service.isActive) {
                                unawaited(agent.service.stop());
                              }
                              hub.remove(agent.sessionId);
                            },
                          );
                        },
                      ),
                    ),
                    Divider(height: 1, color: scheme.outlineVariant),
                    _VoiceRecentSessions(
                      hub: hub,
                      onOpenSession: onOpenSession,
                    ),
                  ],
                  Expanded(child: stage),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _VoiceEmptyState extends StatelessWidget {
  const _VoiceEmptyState({this.onStartActiveVoice});

  final VoidCallback? onStartActiveVoice;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 34,
              backgroundColor: scheme.primaryContainer,
              child: Icon(
                Icons.record_voice_over_rounded,
                size: 32,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'Voice agents',
              key: const ValueKey('voiceChatEmptyTitle'),
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Start a voice call from any chat session — it opens here as '
              'its own voice agent, bound to that session.',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
            if (onStartActiveVoice != null) ...[
              const SizedBox(height: 16),
              FilledButton.icon(
                key: const ValueKey('voiceChatStartActive'),
                onPressed: onStartActiveVoice,
                icon: const Icon(Icons.mic_rounded, size: 18),
                label: const Text('Start on active session'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _agentStatus(VoiceAgentEntry entry) {
  final service = entry.service;
  if (!service.isActive) {
    return service.needsModelSetup ? 'Needs models' : 'Idle';
  }
  final runningTool = service.toolActivities
      .where((activity) => activity.running)
      .firstOrNull;
  if (service.playbackPaused) return 'Paused';
  if (runningTool != null) return 'Running ${runningTool.name}…';
  if (service.micSuspended && service.state == VoiceTurnState.listening) {
    return 'In call';
  }
  return switch (service.state) {
    VoiceTurnState.idle => 'Starting…',
    VoiceTurnState.listening => 'Listening…',
    VoiceTurnState.thinking => 'Thinking…',
    VoiceTurnState.speaking => 'Speaking',
  };
}

class _VoiceAgentCard extends StatelessWidget {
  const _VoiceAgentCard({
    required this.entry,
    required this.selected,
    required this.onTap,
    this.onSettings,
    this.onRemove,
  });

  final VoiceAgentEntry entry;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback? onSettings;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final service = entry.service;
    final runningTool = service.toolActivities
        .where((activity) => activity.running)
        .firstOrNull;
    final titleColor = selected ? scheme.onPrimaryContainer : scheme.onSurface;
    final mutedColor = selected
        ? scheme.onPrimaryContainer.withValues(alpha: 0.8)
        : scheme.onSurfaceVariant;
    return Material(
      color: selected
          ? scheme.primaryContainer.withValues(alpha: 0.58)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.48),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: selected ? scheme.primary : scheme.outlineVariant,
          width: selected ? 1.5 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('voice-agent-${entry.sessionId}'),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _AgentAvatar(active: service.isActive, selected: selected),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          entry.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: titleColor,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Row(
                          children: [
                            if (entry.folder.isNotEmpty &&
                                entry.folder != entry.title) ...[
                              Icon(
                                Icons.folder_outlined,
                                size: 12,
                                color: mutedColor,
                              ),
                              const SizedBox(width: 3),
                              Flexible(
                                child: Text(
                                  entry.folder,
                                  key: ValueKey(
                                    'voice-agent-folder-${entry.sessionId}',
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: mutedColor,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '·',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: mutedColor,
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                            Flexible(
                              child: Text(
                                _agentStatus(entry),
                                key: ValueKey(
                                  'voice-agent-status-${entry.sessionId}',
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: selected
                                      ? scheme.onPrimaryContainer
                                      : service.isActive
                                      ? scheme.primary
                                      : scheme.onSurfaceVariant,
                                  fontWeight: service.isActive
                                      ? FontWeight.w600
                                      : null,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (onRemove != null) ...[
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-remove-${entry.sessionId}'),
                      tooltip: 'Remove from call',
                      icon: Icons.close_rounded,
                      destructive: true,
                      onPressed: onRemove!,
                    ),
                  ],
                ],
              ),
              const Spacer(),
              Row(
                children: [
                  Expanded(
                    child: service.isActive
                        ? SizedBox(
                            key: ValueKey(
                              'voice-agent-wave-${entry.sessionId}',
                            ),
                            height: 24,
                            child: _AgentWave(
                              service: service,
                              color: scheme.primary,
                            ),
                          )
                        : const SizedBox(height: 24),
                  ),
                  if (onSettings != null) ...[
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-settings-${entry.sessionId}'),
                      tooltip: 'Voice settings',
                      icon: Icons.tune_rounded,
                      onPressed: onSettings!,
                    ),
                  ],
                  if (service.isActive) ...[
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-pause-${entry.sessionId}'),
                      tooltip: service.playbackPaused
                          ? 'Resume playback'
                          : 'Pause playback',
                      icon: service.playbackPaused
                          ? Icons.play_arrow_rounded
                          : Icons.pause_rounded,
                      active: service.playbackPaused,
                      onPressed: () =>
                          unawaited(service.togglePlaybackPaused()),
                    ),
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-stop-${entry.sessionId}'),
                      tooltip: 'Stop playback',
                      icon: Icons.stop_rounded,
                      onPressed: () => unawaited(service.stopPlayback()),
                    ),
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-mute-${entry.sessionId}'),
                      tooltip: service.muted ? 'Unmute' : 'Mute',
                      icon: service.muted
                          ? Icons.mic_off_rounded
                          : Icons.mic_rounded,
                      active: service.muted,
                      onPressed: service.toggleMute,
                    ),
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-end-${entry.sessionId}'),
                      tooltip: 'End call',
                      icon: Icons.call_end_rounded,
                      destructive: true,
                      onPressed: () => unawaited(service.stop()),
                    ),
                  ] else ...[
                    const SizedBox(width: 4),
                    _MiniCallAction(
                      key: ValueKey('voice-agent-start-${entry.sessionId}'),
                      tooltip: 'Start call',
                      icon: Icons.call_rounded,
                      onPressed: () => unawaited(service.toggle()),
                    ),
                  ],
                ],
              ),
              if (runningTool != null)
                Row(
                  children: [
                    Icon(Icons.build_rounded, size: 13, color: scheme.primary),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Text(
                        runningTool.name,
                        key: ValueKey('voice-agent-tool-${entry.sessionId}'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.primary,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MiniCallAction extends StatelessWidget {
  const _MiniCallAction({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.active = false,
    this.destructive = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final bool active;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = destructive
        ? scheme.error
        : active
        ? scheme.primary
        : scheme.surfaceContainerHigh;
    final foreground = destructive
        ? scheme.onError
        : active
        ? scheme.onPrimary
        : scheme.onSurfaceVariant;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: background,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox(
            width: 26,
            height: 26,
            child: Icon(icon, size: 14, color: foreground),
          ),
        ),
      ),
    );
  }
}

class _AgentAvatar extends StatelessWidget {
  const _AgentAvatar({required this.active, required this.selected});

  final bool active;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CircleAvatar(
      radius: 14,
      backgroundColor: active ? scheme.primary : scheme.surfaceContainerHighest,
      child: Icon(
        active ? Icons.graphic_eq_rounded : Icons.record_voice_over_rounded,
        size: 15,
        color: active ? scheme.onPrimary : scheme.onSurfaceVariant,
      ),
    );
  }
}

class _VoiceSharedLine {
  const _VoiceSharedLine({
    required this.sessionId,
    required this.speaker,
    required this.text,
    required this.isUser,
    required this.at,
    this.live = false,
  });

  final String sessionId;
  final String speaker;
  final String text;
  final bool isUser;
  final DateTime at;
  final bool live;
}

class _VoiceSharedTranscript extends StatelessWidget {
  const _VoiceSharedTranscript({
    required this.hub,
    required this.selected,
    required this.scheme,
    required this.theme,
  });

  final VoiceAgentsHub hub;
  final VoiceAgentEntry selected;
  final ColorScheme scheme;
  final ThemeData theme;

  List<_VoiceSharedLine> _lines() {
    final lines = <_VoiceSharedLine>[];
    for (final entry in hub.agents) {
      final service = entry.service;
      for (final line in service.transcriptLines) {
        lines.add(
          _VoiceSharedLine(
            sessionId: entry.sessionId,
            speaker: line.role == 'user' ? 'You' : entry.title,
            text: line.text,
            isUser: line.role == 'user',
            at: line.at,
          ),
        );
      }
      final liveTranscript = service.transcript.trim();
      if (service.isRecording &&
          liveTranscript.isNotEmpty &&
          !lines.any(
            (l) =>
                l.sessionId == entry.sessionId &&
                l.isUser &&
                l.text.trim() == liveTranscript,
          )) {
        lines.add(
          _VoiceSharedLine(
            sessionId: entry.sessionId,
            speaker: 'You → ${entry.title}',
            text: liveTranscript,
            isUser: true,
            at: DateTime.now(),
            live: true,
          ),
        );
      }
    }
    lines.sort((a, b) => a.at.compareTo(b.at));
    return lines;
  }

  @override
  Widget build(BuildContext context) {
    final lines = _lines();
    if (lines.isEmpty) {
      return Center(
        child: Text(
          'Call transcript will appear here — the shared dialogue of '
          'all voice agents in this call.',
          key: const ValueKey('voice-chat-transcript-empty'),
          textAlign: TextAlign.center,
          style: theme.textTheme.bodySmall?.copyWith(
            color: scheme.onSurfaceVariant,
          ),
        ),
      );
    }
    return ListView.builder(
      key: const ValueKey('voice-chat-shared-transcript'),
      reverse: true,
      padding: const EdgeInsets.only(top: 4, bottom: 4),
      itemCount: lines.length,
      itemBuilder: (context, index) {
        final lineIndex = lines.length - 1 - index;
        final line = lines[lineIndex];
        final color = line.isUser
            ? scheme.onSurfaceVariant
            : line.sessionId == selected.sessionId
            ? scheme.primary
            : scheme.tertiary;
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Container(
                  key: ValueKey(
                    'voice-chat-shared-${line.sessionId}-$lineIndex',
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: line.isUser
                        ? scheme.surface.withValues(alpha: 0.55)
                        : scheme.surfaceContainerHighest.withValues(alpha: 0.7),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: line.live
                          ? scheme.primary.withValues(alpha: 0.5)
                          : scheme.outlineVariant.withValues(alpha: 0.6),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${line.speaker} · '
                        '${line.at.toLocal().hour.toString().padLeft(2, '0')}:'
                        '${line.at.toLocal().minute.toString().padLeft(2, '0')}',
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: color,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(line.text, style: theme.textTheme.bodySmall),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _VoiceRecentSession {
  const _VoiceRecentSession({
    required this.agentTitle,
    required this.title,
    required this.duration,
    required this.sessionId,
    required this.at,
  });

  final String agentTitle;
  final String title;
  final Duration duration;
  final String? sessionId;
  final DateTime? at;
}

class _VoiceRecentSessions extends StatefulWidget {
  const _VoiceRecentSessions({required this.hub, this.onOpenSession});

  final VoiceAgentsHub hub;
  final ValueChanged<String>? onOpenSession;

  @override
  State<_VoiceRecentSessions> createState() => _VoiceRecentSessionsState();
}

class _VoiceRecentSessionsState extends State<_VoiceRecentSessions> {
  List<_VoiceRecentSession> _sessions = const [];
  var _loading = false;
  Timer? _reloadTimer;

  @override
  void initState() {
    super.initState();
    widget.hub.addListener(_scheduleReload);
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(covariant _VoiceRecentSessions oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.hub, widget.hub)) {
      oldWidget.hub.removeListener(_scheduleReload);
      widget.hub.addListener(_scheduleReload);
      unawaited(_reload());
    }
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    widget.hub.removeListener(_scheduleReload);
    super.dispose();
  }

  void _scheduleReload() {
    _reloadTimer?.cancel();
    _reloadTimer = Timer(const Duration(milliseconds: 700), () {
      if (mounted) unawaited(_reload());
    });
  }

  Future<void> _reload() async {
    if (_loading || !mounted) return;
    _loading = true;
    try {
      final all = <_VoiceRecentSession>[];
      for (final agent in widget.hub.agents) {
        final service = agent.agentService;
        final rows = await service.recentVoiceCallSessions(limit: 4);
        for (final row in rows) {
          all.add(
            _VoiceRecentSession(
              agentTitle: agent.title,
              title: row.title,
              duration: row.duration,
              sessionId: row.sessionId,
              at: row.at,
            ),
          );
        }
      }
      all.sort(
        (a, b) => (b.at ?? DateTime.fromMillisecondsSinceEpoch(0)).compareTo(
          a.at ?? DateTime.fromMillisecondsSinceEpoch(0),
        ),
      );
      if (!mounted) return;
      setState(() {
        _sessions = all.take(6).toList(growable: false);
      });
    } on Object {
      // Recent sessions are best-effort chrome; a failure just hides them.
    } finally {
      _loading = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_sessions.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
      child: Column(
        key: const ValueKey('voice-recent-sessions'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'RECENT VOICE SESSIONS',
            style: theme.textTheme.labelSmall?.copyWith(
              letterSpacing: 0.9,
              fontWeight: FontWeight.w700,
              color: scheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          SizedBox(
            height: 34,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _sessions.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, index) {
                final session = _sessions[index];
                final minutes = session.duration.inMinutes;
                final seconds = session.duration.inSeconds % 60;
                return Material(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.6),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(color: scheme.outlineVariant),
                  ),
                  child: InkWell(
                    key: ValueKey('voice-recent-session-$index'),
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      final sid = session.sessionId;
                      if (sid != null && widget.onOpenSession != null) {
                        widget.onOpenSession!(sid);
                      } else {
                        final agent = widget.hub.agents
                            .where((a) => a.title == session.agentTitle)
                            .firstOrNull;
                        if (agent != null) widget.hub.select(agent.sessionId);
                      }
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.history_rounded,
                            size: 14,
                            color: scheme.primary,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            '${session.agentTitle}: ${session.title} '
                            '($minutes:${seconds.toString().padLeft(2, '0')})',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelSmall,
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _VoiceAgentStage extends StatefulWidget {
  const _VoiceAgentStage({
    super.key,
    required this.entry,
    required this.hub,
    this.onStartGroupCall,
    this.onOpenSlotSettings,
    this.onOpenModelsSettings,
  });

  final VoiceAgentEntry entry;
  final VoiceAgentsHub hub;
  final VoidCallback? onStartGroupCall;
  final VoiceSlotSettingsOpener? onOpenSlotSettings;
  final VoiceModelsSettingsOpener? onOpenModelsSettings;

  @override
  State<_VoiceAgentStage> createState() => _VoiceAgentStageState();
}

class _VoiceAgentStageState extends State<_VoiceAgentStage> {
  List<FaVoicePreset> _presets = const [];
  String? _presetsKey;
  String? _pendingKey;
  bool _showSettings = false;

  AgentService get _agent => widget.entry.agentService;
  String get _sessionId => widget.entry.sessionId;

  @override
  void initState() {
    super.initState();
    _agent.mediaModelsStore?.addListener(_onMediaChanged);
    _syncPresets();
  }

  @override
  void dispose() {
    _agent.mediaModelsStore?.removeListener(_onMediaChanged);
    super.dispose();
  }

  void _onMediaChanged() {
    _syncPresets();
    if (mounted) setState(() {});
  }

  void _syncPresets() {
    final slot = _agent.mediaModelsStore?.overrideFor(MediaSlot.audioTts);
    if (slot == null || slot.useMainConnection || slot.unsupported) {
      _presetsKey = null;
      _presets = const [];
      return;
    }
    final baseUrl = slot.baseUrl.isEmpty ? _agent.activeBaseUrl : slot.baseUrl;
    final key = '$baseUrl|${slot.modelId}';
    if (_presetsKey == key) return;
    _presetsKey = key;
    final local = faVoicePresetsFor(baseUrl: baseUrl, modelId: slot.modelId);
    if (local.isNotEmpty) {
      _presets = local;
      return;
    }
    _presets = const [];
    if (!isAiinSpeechModelId(slot.modelId)) return;
    _pendingKey = key;
    unawaited(
      faFetchAiinVoicePresets(baseUrl: baseUrl, modelId: slot.modelId).then((
        presets,
      ) {
        if (!mounted || _pendingKey != key) return;
        _pendingKey = null;
        setState(() => _presets = presets);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final service = widget.entry.service;
    final store = _agent.mediaModelsStore;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final ttsSlot = store?.overrideFor(MediaSlot.audioTts);
        final settings = store?.voiceSessionSettings(_sessionId);
        final effectiveVoice =
            (settings?.voice != null && settings!.voice!.isNotEmpty)
            ? settings.voice
            : ttsSlot?.voice;
        final effectiveSpeed =
            settings?.voiceSpeed ?? ttsSlot?.voiceSpeed ?? 1.0;
        final sessionLanguage = settings?.voiceLanguage;
        final globalLanguage = ttsSlot?.voiceLanguage;
        final effectiveLanguage =
            (sessionLanguage != null && sessionLanguage.isNotEmpty)
            ? sessionLanguage
            : (globalLanguage != null && globalLanguage.isNotEmpty)
            ? globalLanguage
            : 'auto';
        final editable = store != null;
        return Stack(
          children: [
            Positioned.fill(
              child: Column(
                children: [
                  Expanded(child: _buildStage(context, service)),
                  _buildControls(context, service),
                ],
              ),
            ),
            if (_showSettings) ...[
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _showSettings = false),
                  child: ColoredBox(color: scheme.scrim.withValues(alpha: .12)),
                ),
              ),
              Positioned(
                left: 8,
                right: 8,
                top: 8,
                child: Align(
                  alignment: Alignment.topRight,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: SingleChildScrollView(
                      child: FaVoiceSettingsPopover(
                        presets: _presets,
                        voice: effectiveVoice,
                        voiceSpeed: effectiveSpeed,
                        voiceLanguage: effectiveLanguage,
                        onVoiceChanged: editable
                            ? (voice) {
                                final current =
                                    store.voiceSessionSettings(_sessionId) ??
                                    const VoiceSessionSettings();
                                unawaited(
                                  store.setVoiceSessionSettings(
                                    _sessionId,
                                    current.copyWith(voice: voice),
                                  ),
                                );
                              }
                            : null,
                        onVoiceSpeedChanged: editable
                            ? (speed) {
                                final current =
                                    store.voiceSessionSettings(_sessionId) ??
                                    const VoiceSessionSettings();
                                unawaited(
                                  store.setVoiceSessionSettings(
                                    _sessionId,
                                    current.copyWith(voiceSpeed: speed),
                                  ),
                                );
                              }
                            : null,
                        onVoiceLanguageChanged: editable
                            ? (language) {
                                final current =
                                    store.voiceSessionSettings(_sessionId) ??
                                    const VoiceSessionSettings();
                                unawaited(
                                  store.setVoiceSessionSettings(
                                    _sessionId,
                                    current.copyWith(voiceLanguage: language),
                                  ),
                                );
                              }
                            : null,
                        onReset: editable && settings != null
                            ? () => unawaited(
                                store.setVoiceSessionSettings(_sessionId, null),
                              )
                            : null,
                        onOpenModels: widget.onOpenModelsSettings == null
                            ? null
                            : () {
                                setState(() => _showSettings = false);
                                unawaited(widget.onOpenModelsSettings!(_agent));
                              },
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildStage(BuildContext context, VoiceLiveService service) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final active = service.isActive;
    final setupNeeded = service.needsAsrModel || service.needsTtsModel;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            scheme.surfaceContainerHighest.withValues(alpha: 0.95),
            scheme.primaryContainer.withValues(alpha: 0.55),
          ],
        ),
        border: Border.all(
          color: active ? scheme.primary : scheme.outlineVariant,
          width: active ? 1.4 : 1,
        ),
      ),
      child: Column(
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 20,
                backgroundColor: scheme.surfaceContainerHighest,
                child: Icon(
                  Icons.forum_rounded,
                  size: 20,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Shared transcript',
                      key: const ValueKey('voice-chat-stage-title'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      'All voice agents in this call',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TextButton.icon(
                key: ValueKey('voice-chat-settings-$_sessionId'),
                onPressed: () => setState(() => _showSettings = !_showSettings),
                icon: const Icon(Icons.tune_rounded, size: 16),
                label: const Text('Voice settings'),
                style: TextButton.styleFrom(
                  foregroundColor: _showSettings
                      ? scheme.primary
                      : scheme.onSurfaceVariant,
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
              ),
            ],
          ),
          if (service.toolActivities.isNotEmpty) ...[
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 132),
              child: SingleChildScrollView(
                child: _VoiceToolActivityList(
                  sessionId: _sessionId,
                  activities: service.toolActivities,
                ),
              ),
            ),
          ],
          if (service.error != null && service.error!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: scheme.errorContainer.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                service.error!,
                key: ValueKey('voice-chat-error-$_sessionId'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onErrorContainer,
                ),
              ),
            ),
          ],
          if (setupNeeded) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  key: ValueKey('voice-chat-choose-asr-$_sessionId'),
                  onPressed: widget.onOpenSlotSettings == null
                      ? null
                      : () => unawaited(
                          widget.onOpenSlotSettings!(
                            _agent,
                            MediaSlot.transcription,
                          ),
                        ),
                  icon: const Icon(Icons.mic_none_rounded, size: 16),
                  label: const Text('Choose ASR model'),
                ),
                OutlinedButton.icon(
                  key: ValueKey('voice-chat-choose-tts-$_sessionId'),
                  onPressed: widget.onOpenSlotSettings == null
                      ? null
                      : () => unawaited(
                          widget.onOpenSlotSettings!(
                            _agent,
                            MediaSlot.audioTts,
                          ),
                        ),
                  icon: const Icon(Icons.volume_up_rounded, size: 16),
                  label: const Text('Choose TTS model'),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: _VoiceSharedTranscript(
              hub: widget.hub,
              selected: widget.entry,
              scheme: scheme,
              theme: theme,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControls(BuildContext context, VoiceLiveService service) {
    final active = service.isActive;
    final scheme = Theme.of(context).colorScheme;
    final anyActive = widget.hub.agents.any((entry) => entry.service.isActive);
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
      child: Column(
        children: [
          if (anyActive)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  Icon(
                    Icons.mic_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'You',
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: SizedBox(
                      height: 30,
                      child: _VoiceUserWave(
                        hub: widget.hub,
                        color: scheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (active) ...[
                _CallControl(
                  key: ValueKey('voice-chat-pause-$_sessionId'),
                  tooltip: service.playbackPaused
                      ? 'Resume playback'
                      : 'Pause playback',
                  icon: service.playbackPaused
                      ? Icons.play_arrow_rounded
                      : Icons.pause_rounded,
                  active: service.playbackPaused,
                  onPressed: () => unawaited(service.togglePlaybackPaused()),
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: ValueKey('voice-chat-stop-$_sessionId'),
                  tooltip: 'Stop playback',
                  icon: Icons.stop_rounded,
                  active: false,
                  onPressed: () => unawaited(service.stopPlayback()),
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: ValueKey('voice-chat-mute-$_sessionId'),
                  tooltip: service.muted ? 'Unmute' : 'Mute',
                  icon: service.muted
                      ? Icons.mic_off_rounded
                      : Icons.mic_rounded,
                  active: service.muted,
                  onPressed: service.toggleMute,
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: ValueKey('voice-chat-mic-$_sessionId'),
                  tooltip: 'Speak / interrupt',
                  icon: Icons.graphic_eq_rounded,
                  active: service.isRecording,
                  onPressed: () => unawaited(service.onMicTap()),
                ),
                const SizedBox(width: 10),
              ],
              if (active)
                _CallControl(
                  key: ValueKey('voice-chat-end-$_sessionId'),
                  tooltip: 'End call',
                  icon: Icons.call_end_rounded,
                  active: false,
                  destructive: true,
                  onPressed: () => unawaited(widget.hub.endGroupCall()),
                )
              else
                FilledButton.icon(
                  key: ValueKey('voice-chat-start-$_sessionId'),
                  onPressed: () {
                    final group = widget.onStartGroupCall;
                    if (group != null) {
                      group();
                    } else {
                      unawaited(service.toggle());
                    }
                  },
                  icon: const Icon(Icons.call_rounded, size: 18),
                  label: const Text('Start call'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Live waveform for one agent tile: animates while the agent speaks,
/// reflects the user's microphone level while it records.
class _AgentWave extends StatefulWidget {
  const _AgentWave({required this.service, required this.color});

  final VoiceLiveService service;
  final Color color;

  @override
  State<_AgentWave> createState() => _AgentWaveState();
}

class _AgentWaveState extends State<_AgentWave>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant _AgentWave oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  void _syncAnimation() {
    final speaking =
        widget.service.isActive &&
        widget.service.state == VoiceTurnState.speaking;
    if (speaking) {
      if (!_controller.isAnimating) _controller.repeat();
    } else if (_controller.isAnimating) {
      _controller.stop();
      _controller.value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final speaking =
            widget.service.isActive &&
            widget.service.state == VoiceTurnState.speaking;
        final recording = widget.service.isRecording && !widget.service.muted;
        final wave = math.sin(_controller.value * math.pi * 2) * 0.5 + 0.5;
        final level = speaking
            ? 0.45 + 0.4 * wave
            : recording
            ? widget.service.meterLevel
            : 0.08;
        return CustomPaint(
          painter: FaVoiceWaveformPainter(
            level: level.clamp(0.0, 1.0),
            phase: _controller.value,
            color: widget.color,
          ),
        );
      },
    );
  }
}

/// The shared input waveform at the bottom: reacts to the user's microphone
/// level from whichever agent currently holds the recorder.
class _VoiceUserWave extends StatefulWidget {
  const _VoiceUserWave({required this.hub, required this.color});

  final VoiceAgentsHub hub;
  final Color color;

  @override
  State<_VoiceUserWave> createState() => _VoiceUserWaveState();
}

class _VoiceUserWaveState extends State<_VoiceUserWave> {
  @override
  Widget build(BuildContext context) {
    final active = widget.hub.userMicActive;
    final level = active ? widget.hub.userMicLevel.clamp(0.0, 1.0) : 0.08;
    return CustomPaint(
      key: const ValueKey('voice-user-wave'),
      painter: FaVoiceWaveformPainter(
        level: level,
        phase: widget.hub.userMicWavePhase,
        color: widget.color,
      ),
    );
  }
}

class _VoiceToolActivityList extends StatelessWidget {
  const _VoiceToolActivityList({
    required this.sessionId,
    required this.activities,
  });

  final String sessionId;
  final List<VoiceToolActivity> activities;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Column(
      key: ValueKey('voice-chat-tools-$sessionId'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final activity in activities.reversed.take(3))
          Container(
            key: ValueKey('voice-chat-tool-$sessionId-${activity.id}'),
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            decoration: BoxDecoration(
              color: scheme.surface.withValues(alpha: 0.72),
              borderRadius: BorderRadius.circular(11),
              border: Border.all(
                color: activity.running
                    ? scheme.primary.withValues(alpha: 0.7)
                    : activity.isError
                    ? scheme.error.withValues(alpha: 0.65)
                    : scheme.outlineVariant,
              ),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    activity.running
                        ? Icons.build_rounded
                        : activity.isError
                        ? Icons.error_outline_rounded
                        : Icons.check_circle_outline_rounded,
                    size: 16,
                    color: activity.running
                        ? scheme.primary
                        : activity.isError
                        ? scheme.error
                        : scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            activity.running
                                ? 'Running tool'
                                : activity.isError
                                ? 'Tool failed'
                                : 'Tool',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: activity.running
                                  ? scheme.primary
                                  : scheme.onSurfaceVariant,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              activity.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                      if (activity.summary.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            activity.summary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                            ),
                          ),
                        ),
                      if (!activity.running && activity.result.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            activity.result,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: activity.isError
                                  ? scheme.error
                                  : scheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

Future<void> _showVoiceSettingsDialog(
  BuildContext context,
  VoiceAgentEntry entry, {
  VoiceSlotSettingsOpener? onOpenSlotSettings,
  VoiceModelsSettingsOpener? onOpenModelsSettings,
}) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(8),
          child: _VoiceSettingsDialogBody(
            entry: entry,
            onOpenSlotSettings: onOpenSlotSettings,
            onOpenModelsSettings: onOpenModelsSettings,
            onClose: () => Navigator.of(dialogContext).pop(),
          ),
        ),
      ),
    ),
  );
}

class _VoiceSettingsDialogBody extends StatefulWidget {
  const _VoiceSettingsDialogBody({
    required this.entry,
    required this.onClose,
    this.onOpenSlotSettings,
    this.onOpenModelsSettings,
  });

  final VoiceAgentEntry entry;
  final VoidCallback onClose;
  final VoiceSlotSettingsOpener? onOpenSlotSettings;
  final VoiceModelsSettingsOpener? onOpenModelsSettings;

  @override
  State<_VoiceSettingsDialogBody> createState() =>
      _VoiceSettingsDialogBodyState();
}

class _VoiceSettingsDialogBodyState extends State<_VoiceSettingsDialogBody> {
  List<FaVoicePreset> _presets = const [];
  String? _presetsKey;
  String? _pendingKey;

  AgentService get _agent => widget.entry.agentService;
  String get _sessionId => widget.entry.sessionId;

  @override
  void initState() {
    super.initState();
    _agent.mediaModelsStore?.addListener(_onMediaChanged);
    _syncPresets();
  }

  @override
  void dispose() {
    _agent.mediaModelsStore?.removeListener(_onMediaChanged);
    super.dispose();
  }

  void _onMediaChanged() {
    _syncPresets();
    if (mounted) setState(() {});
  }

  void _syncPresets() {
    final slot = _agent.mediaModelsStore?.overrideFor(MediaSlot.audioTts);
    if (slot == null || slot.useMainConnection || slot.unsupported) {
      _presetsKey = null;
      _presets = const [];
      return;
    }
    final baseUrl = slot.baseUrl.isEmpty ? _agent.activeBaseUrl : slot.baseUrl;
    final key = '$baseUrl|${slot.modelId}';
    if (_presetsKey == key) return;
    _presetsKey = key;
    final local = faVoicePresetsFor(baseUrl: baseUrl, modelId: slot.modelId);
    if (local.isNotEmpty) {
      _presets = local;
      return;
    }
    _presets = const [];
    if (!isAiinSpeechModelId(slot.modelId)) return;
    _pendingKey = key;
    unawaited(
      faFetchAiinVoicePresets(baseUrl: baseUrl, modelId: slot.modelId).then((
        presets,
      ) {
        if (!mounted || _pendingKey != key) return;
        _pendingKey = null;
        setState(() => _presets = presets);
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = _agent.mediaModelsStore;
    final ttsSlot = store?.overrideFor(MediaSlot.audioTts);
    final settings = store?.voiceSessionSettings(_sessionId);
    final effectiveVoice =
        (settings?.voice != null && settings!.voice!.isNotEmpty)
        ? settings.voice
        : ttsSlot?.voice;
    final effectiveSpeed = settings?.voiceSpeed ?? ttsSlot?.voiceSpeed ?? 1.0;
    final sessionLanguage = settings?.voiceLanguage;
    final globalLanguage = ttsSlot?.voiceLanguage;
    final effectiveLanguage =
        (sessionLanguage != null && sessionLanguage.isNotEmpty)
        ? sessionLanguage
        : (globalLanguage != null && globalLanguage.isNotEmpty)
        ? globalLanguage
        : 'auto';
    final editable = store != null;
    return FaVoiceSettingsPopover(
      presets: _presets,
      voice: effectiveVoice,
      voiceSpeed: effectiveSpeed,
      voiceLanguage: effectiveLanguage,
      onVoiceChanged: editable
          ? (voice) {
              final current =
                  store.voiceSessionSettings(_sessionId) ??
                  const VoiceSessionSettings();
              unawaited(
                store.setVoiceSessionSettings(
                  _sessionId,
                  current.copyWith(voice: voice),
                ),
              );
            }
          : null,
      onVoiceSpeedChanged: editable
          ? (speed) {
              final current =
                  store.voiceSessionSettings(_sessionId) ??
                  const VoiceSessionSettings();
              unawaited(
                store.setVoiceSessionSettings(
                  _sessionId,
                  current.copyWith(voiceSpeed: speed),
                ),
              );
            }
          : null,
      onVoiceLanguageChanged: editable
          ? (language) {
              final current =
                  store.voiceSessionSettings(_sessionId) ??
                  const VoiceSessionSettings();
              unawaited(
                store.setVoiceSessionSettings(
                  _sessionId,
                  current.copyWith(voiceLanguage: language),
                ),
              );
            }
          : null,
      onReset: editable && settings != null
          ? () => unawaited(store.setVoiceSessionSettings(_sessionId, null))
          : null,
      onOpenModels: widget.onOpenModelsSettings == null
          ? null
          : () {
              widget.onClose();
              unawaited(widget.onOpenModelsSettings!(_agent));
            },
    );
  }
}

class _CallControl extends StatelessWidget {
  const _CallControl({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.active,
    required this.onPressed,
    this.destructive = false,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final bool destructive;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final background = destructive
        ? scheme.error
        : active
        ? scheme.primary
        : scheme.surfaceContainerHighest;
    final foreground = destructive
        ? scheme.onError
        : active
        ? scheme.onPrimary
        : scheme.onSurfaceVariant;
    return Tooltip(
      message: tooltip,
      child: Material(
        color: background,
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox(
            width: 42,
            height: 42,
            child: Icon(icon, size: 20, color: foreground),
          ),
        ),
      ),
    );
  }
}
