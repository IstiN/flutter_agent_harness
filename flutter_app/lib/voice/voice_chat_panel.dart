// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:math' as math;

import 'package:fa/l10n/app_localizations.dart';
import 'package:fa/l10n/l10n_ext.dart';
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
/// main session) and the shared call stage + shared microphone/transcript
/// controls. There is no selected agent — the call is group-wide.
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
        final anchor = agents.firstWhere(
          (agent) => agent.service.isActive,
          orElse: () => agents.first,
        );
        return LayoutBuilder(
          builder: (context, constraints) {
            final columns = agents.length == 1
                ? 1
                : constraints.maxWidth >= 640
                ? 3
                : constraints.maxWidth >= 300
                ? 2
                : 1;
            // Narrow surfaces swap labeled header buttons for icon-only
            // actions: FaButton labels never wrap, so a squeezed label
            // overflows (E2 — long Russian chrome must fit 390px).
            final compactHeader = constraints.maxWidth < 460;
            final stage = _VoiceAgentStage(
              key: const ValueKey('voice-stage'),
              entry: anchor,
              hub: hub,
              compactHeader: compactHeader,
              onStartGroupCall: hub.startGroupCall,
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
                              context.l10n.voiceChatAgentsHeading,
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
                            if (compactHeader)
                              FaIconButton(
                                key: const ValueKey('voice-agents-mute-all'),
                                onPressed: hub.toggleMuteAll,
                                tooltip: hub.allActiveMuted
                                    ? context.l10n.voicePanelUnmuteAll
                                    : context.l10n.voicePanelMuteAll,
                                icon: FaIconThemeData.of(context).resolve(
                                  hub.allActiveMuted
                                      ? FaSemanticIcon.mic
                                      : FaSemanticIcon.micOff,
                                ),
                              )
                            else
                              FaButton(
                                key: const ValueKey('voice-agents-mute-all'),
                                onPressed: hub.toggleMuteAll,
                                icon: FaIconThemeData.of(context).resolve(
                                  hub.allActiveMuted
                                      ? FaSemanticIcon.mic
                                      : FaSemanticIcon.micOff,
                                ),
                                label: hub.allActiveMuted
                                    ? context.l10n.voicePanelUnmuteAll
                                    : context.l10n.voicePanelMuteAll,
                                variant: FaButtonVariant.ghost,
                                dense: true,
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
              child: FaIcon(
                FaSemanticIcon.recordVoiceOver,
                size: 32,
                color: scheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              context.l10n.voiceChatAgentsTitle,
              key: const ValueKey('voiceChatEmptyTitle'),
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              context.l10n.voiceChatEmptyBody,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
                height: 1.35,
              ),
            ),
            if (onStartActiveVoice != null) ...[
              const SizedBox(height: 16),
              FaButton(
                key: const ValueKey('voiceChatStartActive'),
                onPressed: onStartActiveVoice,
                icon: FaIconThemeData.of(context).resolve(FaSemanticIcon.mic),
                label: context.l10n.voicePanelStartActive,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

String _agentStatus(AppLocalizations l10n, VoiceAgentEntry entry) {
  final service = entry.service;
  if (!service.isActive) {
    return service.needsModelSetup
        ? l10n.voiceChatStatusNeedsModels
        : l10n.voiceChatStatusIdle;
  }
  final runningTool = service.toolActivities
      .where((activity) => activity.running)
      .firstOrNull;
  if (service.playbackPaused) return l10n.voiceChatStatusPaused;
  if (runningTool != null) {
    return l10n.voiceChatStatusRunningTool(runningTool.name);
  }
  if (service.micSuspended && service.state == VoiceTurnState.listening) {
    return l10n.voiceChatStatusInCall;
  }
  return switch (service.state) {
    VoiceTurnState.idle => l10n.voiceChatStatusStarting,
    VoiceTurnState.listening => l10n.voiceChatStatusListening,
    VoiceTurnState.thinking => l10n.voiceChatStatusThinking,
    VoiceTurnState.speaking => l10n.voiceChatStatusSpeaking,
  };
}

class _VoiceAgentCard extends StatelessWidget {
  const _VoiceAgentCard({required this.entry, this.onSettings, this.onRemove});

  final VoiceAgentEntry entry;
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
    final titleColor = scheme.onSurface;
    final mutedColor = scheme.onSurfaceVariant;
    return Material(
      key: ValueKey('voice-agent-${entry.sessionId}'),
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.48),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                _AgentAvatar(active: service.isActive),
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
                            FaIcon(
                              FaSemanticIcon.folder,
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
                              _agentStatus(context.l10n, entry),
                              key: ValueKey(
                                'voice-agent-status-${entry.sessionId}',
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: service.isActive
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
                    tooltip: context.l10n.voicePanelRemoveFromCall,
                    icon: FaSemanticIcon.close,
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
                          key: ValueKey('voice-agent-wave-${entry.sessionId}'),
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
                    tooltip: context.l10n.voicePanelVoiceSettings,
                    icon: FaSemanticIcon.tune,
                    onPressed: onSettings!,
                  ),
                ],
                if (service.isActive) ...[
                  const SizedBox(width: 4),
                  _MiniCallAction(
                    key: ValueKey('voice-agent-pause-${entry.sessionId}'),
                    tooltip: service.playbackPaused
                        ? context.l10n.voicePanelResumePlayback
                        : context.l10n.voicePanelPausePlayback,
                    icon: service.playbackPaused
                        ? FaSemanticIcon.playArrow
                        : FaSemanticIcon.pause,
                    active: service.playbackPaused,
                    onPressed: () => unawaited(service.togglePlaybackPaused()),
                  ),
                  const SizedBox(width: 4),
                  _MiniCallAction(
                    key: ValueKey('voice-agent-stop-${entry.sessionId}'),
                    tooltip: context.l10n.voicePanelStopPlayback,
                    icon: FaSemanticIcon.stop,
                    onPressed: () => unawaited(service.stopPlayback()),
                  ),
                  const SizedBox(width: 4),
                  _MiniCallAction(
                    key: ValueKey('voice-agent-mute-${entry.sessionId}'),
                    tooltip: service.muted
                        ? context.l10n.voicePanelUnmute
                        : context.l10n.voicePanelMute,
                    icon: service.muted
                        ? FaSemanticIcon.micOff
                        : FaSemanticIcon.mic,
                    active: service.muted,
                    onPressed: service.toggleMute,
                  ),
                  const SizedBox(width: 4),
                  _MiniCallAction(
                    key: ValueKey('voice-agent-end-${entry.sessionId}'),
                    tooltip: context.l10n.voicePanelEndCall,
                    icon: FaSemanticIcon.callEnd,
                    destructive: true,
                    onPressed: () => unawaited(service.stop()),
                  ),
                ] else ...[
                  const SizedBox(width: 4),
                  _MiniCallAction(
                    key: ValueKey('voice-agent-start-${entry.sessionId}'),
                    tooltip: context.l10n.voicePanelStartCall,
                    icon: FaSemanticIcon.call,
                    onPressed: () => unawaited(service.toggle()),
                  ),
                ],
              ],
            ),
            if (runningTool != null)
              Row(
                children: [
                  FaIcon(FaSemanticIcon.build, size: 13, color: scheme.primary),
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
  final FaSemanticIcon icon;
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
            child: FaIcon(icon, size: 14, color: foreground),
          ),
        ),
      ),
    );
  }
}

class _AgentAvatar extends StatelessWidget {
  const _AgentAvatar({required this.active});

  final bool active;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CircleAvatar(
      radius: 14,
      backgroundColor: active ? scheme.primary : scheme.surfaceContainerHighest,
      child: FaIcon(
        active ? FaSemanticIcon.graphicEq : FaSemanticIcon.recordVoiceOver,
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
    this.tool,
  });

  final String sessionId;
  final String speaker;
  final String text;
  final bool isUser;
  final DateTime at;
  final bool live;
  final VoiceToolActivity? tool;
}

class _VoiceSharedTranscript extends StatelessWidget {
  const _VoiceSharedTranscript({
    required this.hub,
    required this.scheme,
    required this.theme,
  });

  final VoiceAgentsHub hub;
  final ColorScheme scheme;
  final ThemeData theme;

  List<_VoiceSharedLine> _lines(AppLocalizations l10n) {
    final lines = <_VoiceSharedLine>[];
    for (final entry in hub.agents) {
      _appendAgentLines(l10n, lines, entry);
      _appendToolLines(l10n, lines, entry);
    }
    lines.sort((a, b) {
      final byTime = a.at.compareTo(b.at);
      if (byTime != 0) return byTime;
      // Stable tie-break: messages before tools that share a timestamp,
      // so a tool never jumps above the utterance that triggered it.
      final aTool = a.tool != null ? 1 : 0;
      final bTool = b.tool != null ? 1 : 0;
      return aTool.compareTo(bTool);
    });
    return lines;
  }

  void _appendToolLines(
    AppLocalizations l10n,
    List<_VoiceSharedLine> lines,
    VoiceAgentEntry entry,
  ) {
    for (final activity in entry.service.toolActivities) {
      lines.add(
        _VoiceSharedLine(
          sessionId: entry.sessionId,
          speaker: l10n.voiceChatToolLabel,
          text: activity.name,
          isUser: false,
          at: activity.at ?? DateTime.now(),
          tool: activity,
        ),
      );
    }
  }

  void _appendAgentLines(
    AppLocalizations l10n,
    List<_VoiceSharedLine> lines,
    VoiceAgentEntry entry,
  ) {
    for (final line in entry.service.transcriptLines) {
      lines.add(
        _VoiceSharedLine(
          sessionId: entry.sessionId,
          speaker: line.role == 'user' ? l10n.voiceChatYou : entry.title,
          text: line.text,
          isUser: line.role == 'user',
          at: line.at,
        ),
      );
    }
    final live = _liveLineFor(l10n, entry, lines);
    if (live != null) lines.add(live);
  }

  _VoiceSharedLine? _liveLineFor(
    AppLocalizations l10n,
    VoiceAgentEntry entry,
    List<_VoiceSharedLine> lines,
  ) {
    final liveTranscript = entry.service.transcript.trim();
    if (!_showLiveLine(entry, liveTranscript)) return null;
    if (_hasLiveLine(lines, entry.sessionId, liveTranscript)) return null;
    return _VoiceSharedLine(
      sessionId: entry.sessionId,
      speaker: l10n.voiceChatYouToAgent(entry.title),
      text: liveTranscript,
      isUser: true,
      at: DateTime.now(),
      live: true,
    );
  }

  bool _showLiveLine(VoiceAgentEntry entry, String live) =>
      entry.service.isRecording && live.isNotEmpty;

  bool _hasLiveLine(
    List<_VoiceSharedLine> lines,
    String sessionId,
    String live,
  ) {
    for (final line in lines) {
      if (_sameLiveLine(line, sessionId, live)) return true;
    }
    return false;
  }

  bool _sameLiveLine(_VoiceSharedLine line, String sessionId, String live) =>
      line.sessionId == sessionId && line.isUser && line.text.trim() == live;

  @override
  Widget build(BuildContext context) {
    final lines = _lines(context.l10n);
    if (lines.isEmpty) {
      return Center(
        child: Text(
          context.l10n.voiceChatTranscriptEmpty,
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
        if (line.tool != null) {
          return _VoiceToolActivityList(
            sessionId: line.sessionId,
            activities: [line.tool!],
            chronological: true,
          );
        }
        final color = line.isUser ? scheme.onSurfaceVariant : scheme.tertiary;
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
    if (!_canReload()) return;
    _loading = true;
    try {
      final all = await _collectRecentSessions();
      _applyRecentSessions(all);
    } on Object {
      // Recent sessions are best-effort chrome; a failure just hides them.
    } finally {
      _loading = false;
    }
  }

  bool _canReload() => !_loading && mounted;

  Future<List<_VoiceRecentSession>> _collectRecentSessions() async {
    final all = <_VoiceRecentSession>[];
    for (final agent in widget.hub.agents) {
      await _appendAgentRecent(agent, all);
    }
    all.sort(_recentSort);
    return all;
  }

  Future<void> _appendAgentRecent(
    VoiceAgentEntry agent,
    List<_VoiceRecentSession> all,
  ) async {
    final rows = await agent.agentService.recentVoiceCallSessions(limit: 4);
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

  int _recentSort(_VoiceRecentSession a, _VoiceRecentSession b) =>
      (b.at ?? DateTime.fromMillisecondsSinceEpoch(0)).compareTo(
        a.at ?? DateTime.fromMillisecondsSinceEpoch(0),
      );

  void _applyRecentSessions(List<_VoiceRecentSession> all) {
    if (!mounted) return;
    setState(() {
      _sessions = all.take(6).toList(growable: false);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_sessions.isEmpty) return const SizedBox.shrink();
    return _buildPanel(context, Theme.of(context));
  }

  Widget _buildPanel(BuildContext context, ThemeData theme) {
    final scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
      child: Column(
        key: const ValueKey('voice-recent-sessions'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            context.l10n.voiceChatRecentSessionsHeading,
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
              itemBuilder: (context, index) =>
                  _buildChip(context, theme, scheme, index),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChip(
    BuildContext context,
    ThemeData theme,
    ColorScheme scheme,
    int index,
  ) {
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
        onTap: () => _openSession(session.sessionId),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              FaIcon(FaSemanticIcon.history, size: 14, color: scheme.primary),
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
  }

  void _openSession(String? sid) {
    if (sid != null && widget.onOpenSession != null) {
      widget.onOpenSession!(sid);
    }
  }
}

class _VoiceAgentStage extends StatefulWidget {
  const _VoiceAgentStage({
    super.key,
    required this.entry,
    required this.hub,
    this.compactHeader = false,
    this.onStartGroupCall,
    this.onOpenSlotSettings,
    this.onOpenModelsSettings,
  });

  final VoiceAgentEntry entry;
  final VoiceAgentsHub hub;

  /// Narrow-surface flag: swaps the labeled settings button for an
  /// icon-only action (FaButton labels never wrap — E2).
  final bool compactHeader;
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
  void didUpdateWidget(covariant _VoiceAgentStage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.sessionId != widget.entry.sessionId ||
        !identical(oldWidget.entry.agentService, _agent)) {
      oldWidget.entry.agentService.mediaModelsStore?.removeListener(
        _onMediaChanged,
      );
      _agent.mediaModelsStore?.addListener(_onMediaChanged);
      _syncPresets();
    }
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
    final plan = voicePresetPlan(
      slot: _agent.mediaModelsStore?.overrideFor(MediaSlot.audioTts),
      activeBaseUrl: _agent.activeBaseUrl,
    );
    if (plan == null) {
      _clearPresets();
      return;
    }
    _applyPresetPlan(plan);
  }

  void _clearPresets() {
    _presetsKey = null;
    _presets = const [];
  }

  void _applyPresetPlan(VoicePresetPlan plan) {
    if (_presetsKey == plan.key) return;
    _presetsKey = plan.key;
    _presets = plan.local;
    if (!plan.remote) return;
    _pendingKey = plan.key;
    unawaited(_loadRemotePresets(plan));
  }

  Future<void> _loadRemotePresets(VoicePresetPlan plan) async {
    final presets = await fetchRemoteVoicePresets(plan.baseUrl, plan.modelId);
    if (!mounted || _pendingKey != plan.key) return;
    _pendingKey = null;
    setState(() => _presets = presets);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final service = widget.entry.service;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) {
        final store = _agent.mediaModelsStore;
        final settings = store?.voiceSessionSettings(_sessionId);
        final effective = resolveVoiceEffectiveSettings(store, _sessionId);
        final editable = store != null;
        return Stack(
          children: [
            Positioned.fill(
              child: Column(
                children: [
                  Expanded(child: _buildStage(context, service)),
                  _buildControls(context),
                ],
              ),
            ),
            if (_showSettings)
              ..._buildSettingsOverlay(
                context,
                scheme,
                settings,
                effective,
                editable,
              ),
          ],
        );
      },
    );
  }

  List<Widget> _buildSettingsOverlay(
    BuildContext context,
    ColorScheme scheme,
    VoiceSessionSettings? settings,
    EffectiveVoiceSettings effective,
    bool editable,
  ) => [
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
              voice: effective.voice,
              voiceSpeed: effective.speed,
              voiceLanguage: effective.language,
              onVoiceChanged: _editableCallback(editable, _setVoice),
              onVoiceSpeedChanged: _editableCallback(editable, _setSpeed),
              onVoiceLanguageChanged: _editableCallback(editable, _setLanguage),
              onReset: _editableCallback(
                editable && settings != null,
                _resetSettings,
              ),
              onOpenModels: _editableCallback(
                widget.onOpenModelsSettings != null,
                _openModelsSettings,
              ),
            ),
          ),
        ),
      ),
    ),
  ];

  void _updateSessionSettings(
    VoiceSessionSettings Function(VoiceSessionSettings current) change,
  ) {
    final store = _agent.mediaModelsStore;
    if (store == null) return;
    final current =
        store.voiceSessionSettings(_sessionId) ?? const VoiceSessionSettings();
    unawaited(store.setVoiceSessionSettings(_sessionId, change(current)));
  }

  void _setVoice(String? voice) =>
      _updateSessionSettings((current) => current.copyWith(voice: voice));

  void _setSpeed(double speed) =>
      _updateSessionSettings((current) => current.copyWith(voiceSpeed: speed));

  void _setLanguage(String language) => _updateSessionSettings(
    (current) => current.copyWith(voiceLanguage: language),
  );

  void _resetSettings() {
    final store = _agent.mediaModelsStore;
    if (store == null) return;
    unawaited(store.setVoiceSessionSettings(_sessionId, null));
  }

  void _openModelsSettings() {
    setState(() => _showSettings = false);
    unawaited(widget.onOpenModelsSettings!(_agent));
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
                child: FaIcon(
                  FaSemanticIcon.forum,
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
                      context.l10n.voiceChatSharedTranscript,
                      key: const ValueKey('voice-chat-stage-title'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      context.l10n.voiceChatSharedTranscriptSubtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (widget.compactHeader)
                FaIconButton(
                  key: ValueKey('voice-chat-settings-$_sessionId'),
                  onPressed: () =>
                      setState(() => _showSettings = !_showSettings),
                  tooltip: context.l10n.voicePanelVoiceSettings,
                  icon: FaIconThemeData.of(
                    context,
                  ).resolve(FaSemanticIcon.tune),
                )
              else
                FaButton(
                  key: ValueKey('voice-chat-settings-$_sessionId'),
                  onPressed: () =>
                      setState(() => _showSettings = !_showSettings),
                  icon: FaIconThemeData.of(
                    context,
                  ).resolve(FaSemanticIcon.tune),
                  label: context.l10n.voicePanelVoiceSettings,
                  variant: FaButtonVariant.ghost,
                  dense: true,
                ),
            ],
          ),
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
                FaButton(
                  key: ValueKey('voice-chat-choose-asr-$_sessionId'),
                  onPressed: widget.onOpenSlotSettings == null
                      ? null
                      : () => unawaited(
                          widget.onOpenSlotSettings!(
                            _agent,
                            MediaSlot.transcription,
                          ),
                        ),
                  icon: FaIconThemeData.of(
                    context,
                  ).resolve(FaSemanticIcon.micNone),
                  label: context.l10n.voicePanelChooseAsr,
                  variant: FaButtonVariant.secondary,
                  dense: true,
                ),
                FaButton(
                  key: ValueKey('voice-chat-choose-tts-$_sessionId'),
                  onPressed: widget.onOpenSlotSettings == null
                      ? null
                      : () => unawaited(
                          widget.onOpenSlotSettings!(
                            _agent,
                            MediaSlot.audioTts,
                          ),
                        ),
                  icon: FaIconThemeData.of(
                    context,
                  ).resolve(FaSemanticIcon.volumeUp),
                  label: context.l10n.voicePanelChooseTts,
                  variant: FaButtonVariant.secondary,
                  dense: true,
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: _VoiceSharedTranscript(
              hub: widget.hub,
              scheme: scheme,
              theme: theme,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildControls(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final anyActive = widget.hub.anyActive;
    final anyPaused = widget.hub.anyPlaybackPaused;
    final muted = widget.hub.allActiveMuted;
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
      child: Column(
        children: [
          if (anyActive)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  FaIcon(
                    FaSemanticIcon.mic,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    context.l10n.voiceChatYou,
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
              if (anyActive) ...[
                _CallControl(
                  key: const ValueKey('voice-chat-pause'),
                  tooltip: anyPaused
                      ? context.l10n.voicePanelResumePlayback
                      : context.l10n.voicePanelPausePlayback,
                  icon: anyPaused
                      ? FaSemanticIcon.playArrow
                      : FaSemanticIcon.pause,
                  active: anyPaused,
                  onPressed: () => unawaited(widget.hub.togglePauseAll()),
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: const ValueKey('voice-chat-stop'),
                  tooltip: context.l10n.voicePanelStopPlayback,
                  icon: FaSemanticIcon.stop,
                  active: false,
                  onPressed: () => unawaited(widget.hub.stopPlaybackAll()),
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: const ValueKey('voice-chat-mute'),
                  tooltip: muted
                      ? context.l10n.voicePanelUnmuteAll
                      : context.l10n.voicePanelMuteAll,
                  icon: muted ? FaSemanticIcon.micOff : FaSemanticIcon.mic,
                  active: muted,
                  onPressed: widget.hub.toggleMuteAll,
                ),
                const SizedBox(width: 10),
                _CallControl(
                  key: const ValueKey('voice-chat-mic'),
                  tooltip: context.l10n.voicePanelSpeakInterrupt,
                  icon: FaSemanticIcon.graphicEq,
                  active: widget.hub.userMicActive,
                  onPressed: () => unawaited(widget.hub.onSharedMicTap()),
                ),
                const SizedBox(width: 10),
              ],
              if (anyActive)
                _CallControl(
                  key: const ValueKey('voice-chat-end'),
                  tooltip: context.l10n.voicePanelEndCall,
                  icon: FaSemanticIcon.callEnd,
                  active: false,
                  destructive: true,
                  onPressed: () => unawaited(widget.hub.endGroupCall()),
                )
              else
                FaButton(
                  key: const ValueKey('voice-chat-start'),
                  onPressed: () {
                    final group = widget.onStartGroupCall;
                    if (group != null) {
                      group();
                    } else {
                      widget.hub.startGroupCall();
                    }
                  },
                  icon: FaIconThemeData.of(
                    context,
                  ).resolve(FaSemanticIcon.call),
                  label: context.l10n.voicePanelStartCall,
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
  final List<Listenable> _meters = [];

  @override
  void initState() {
    super.initState();
    _bindMeters();
    widget.hub.addListener(_bindMeters);
  }

  @override
  void didUpdateWidget(covariant _VoiceUserWave oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hub != widget.hub) {
      oldWidget.hub.removeListener(_bindMeters);
      widget.hub.addListener(_bindMeters);
      _bindMeters();
    }
  }

  void _bindMeters() {
    for (final meter in _meters) {
      meter.removeListener(_onMeter);
    }
    _meters
      ..clear()
      ..addAll([
        for (final entry in widget.hub.agents) entry.service.meterTicks,
      ]);
    for (final meter in _meters) {
      meter.addListener(_onMeter);
    }
  }

  void _onMeter() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.hub.removeListener(_bindMeters);
    for (final meter in _meters) {
      meter.removeListener(_onMeter);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.hub.userMicActive;
    final level = active ? widget.hub.userMicLevel.clamp(0.0, 1.0) : 0.08;
    return RepaintBoundary(
      child: CustomPaint(
        key: const ValueKey('voice-user-wave'),
        painter: FaVoiceWaveformPainter(
          level: level,
          phase: widget.hub.userMicWavePhase,
          color: widget.color,
        ),
      ),
    );
  }
}

class _VoiceToolActivityList extends StatelessWidget {
  const _VoiceToolActivityList({
    required this.sessionId,
    required this.activities,
    this.chronological = false,
  });

  final String sessionId;
  final List<VoiceToolActivity> activities;

  /// When true, render [activities] in the given order with no cap.
  final bool chronological;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final shown = chronological
        ? activities
        : activities.reversed.take(3).toList();
    return Column(
      key: ValueKey('voice-chat-tools-$sessionId'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final activity in shown)
          _buildCard(context, theme, scheme, activity),
      ],
    );
  }

  Widget _buildCard(
    BuildContext context,
    ThemeData theme,
    ColorScheme scheme,
    VoiceToolActivity activity,
  ) {
    return Container(
      key: ValueKey('voice-chat-tool-$sessionId-${activity.id}'),
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: _activityBorder(scheme, activity)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: FaIcon(
              _activityIcon(activity),
              size: 16,
              color: _activityColor(scheme, activity),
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
                      _activityLabel(context.l10n, activity),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: _activityLabelColor(scheme, activity),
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
                        color: _activityResultColor(scheme, activity),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Color _activityBorder(ColorScheme scheme, VoiceToolActivity activity) {
  if (activity.running) return scheme.primary.withValues(alpha: 0.7);
  if (activity.isError) return scheme.error.withValues(alpha: 0.65);
  return scheme.outlineVariant;
}

FaSemanticIcon _activityIcon(VoiceToolActivity activity) {
  if (activity.running) return FaSemanticIcon.build;
  if (activity.isError) return FaSemanticIcon.errorOutline;
  return FaSemanticIcon.checkCircleOutline;
}

Color _activityColor(ColorScheme scheme, VoiceToolActivity activity) {
  if (activity.running) return scheme.primary;
  if (activity.isError) return scheme.error;
  return scheme.onSurfaceVariant;
}

String _activityLabel(AppLocalizations l10n, VoiceToolActivity activity) {
  if (activity.running) return l10n.voiceChatToolRunningLabel;
  if (activity.isError) return l10n.voiceChatToolFailedLabel;
  return l10n.voiceChatToolLabel;
}

Color _activityLabelColor(ColorScheme scheme, VoiceToolActivity activity) =>
    activity.running ? scheme.primary : scheme.onSurfaceVariant;

Color _activityResultColor(ColorScheme scheme, VoiceToolActivity activity) =>
    activity.isError ? scheme.error : scheme.onSurfaceVariant;

T? _editableCallback<T>(bool editable, T callback) =>
    editable ? callback : null;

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
    final plan = voicePresetPlan(
      slot: _agent.mediaModelsStore?.overrideFor(MediaSlot.audioTts),
      activeBaseUrl: _agent.activeBaseUrl,
    );
    if (plan == null) {
      _clearPresets();
      return;
    }
    _applyPresetPlan(plan);
  }

  void _clearPresets() {
    _presetsKey = null;
    _presets = const [];
  }

  void _applyPresetPlan(VoicePresetPlan plan) {
    if (_presetsKey == plan.key) return;
    _presetsKey = plan.key;
    _presets = plan.local;
    if (!plan.remote) return;
    _pendingKey = plan.key;
    unawaited(_loadRemotePresets(plan));
  }

  Future<void> _loadRemotePresets(VoicePresetPlan plan) async {
    final presets = await fetchRemoteVoicePresets(plan.baseUrl, plan.modelId);
    if (!mounted || _pendingKey != plan.key) return;
    _pendingKey = null;
    setState(() => _presets = presets);
  }

  @override
  Widget build(BuildContext context) {
    final store = _agent.mediaModelsStore;
    final settings = store?.voiceSessionSettings(_sessionId);
    final effective = resolveVoiceEffectiveSettings(store, _sessionId);
    final editable = store != null;
    return FaVoiceSettingsPopover(
      presets: _presets,
      voice: effective.voice,
      voiceSpeed: effective.speed,
      voiceLanguage: effective.language,
      onVoiceChanged: _editableCallback(editable, _setVoice),
      onVoiceSpeedChanged: _editableCallback(editable, _setSpeed),
      onVoiceLanguageChanged: _editableCallback(editable, _setLanguage),
      onReset: _editableCallback(editable && settings != null, _resetSettings),
      onOpenModels: _editableCallback(
        widget.onOpenModelsSettings != null,
        _openModelsSettings,
      ),
    );
  }

  void _updateSessionSettings(
    VoiceSessionSettings Function(VoiceSessionSettings current) change,
  ) {
    final store = _agent.mediaModelsStore;
    if (store == null) return;
    final current =
        store.voiceSessionSettings(_sessionId) ?? const VoiceSessionSettings();
    unawaited(store.setVoiceSessionSettings(_sessionId, change(current)));
  }

  void _setVoice(String? voice) =>
      _updateSessionSettings((current) => current.copyWith(voice: voice));

  void _setSpeed(double speed) =>
      _updateSessionSettings((current) => current.copyWith(voiceSpeed: speed));

  void _setLanguage(String language) => _updateSessionSettings(
    (current) => current.copyWith(voiceLanguage: language),
  );

  void _resetSettings() {
    final store = _agent.mediaModelsStore;
    if (store == null) return;
    unawaited(store.setVoiceSessionSettings(_sessionId, null));
  }

  void _openModelsSettings() {
    widget.onClose();
    unawaited(widget.onOpenModelsSettings!(_agent));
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
  final FaSemanticIcon icon;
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
            child: FaIcon(icon, size: 20, color: foreground),
          ),
        ),
      ),
    );
  }
}
