// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;

/// What a [FaVoiceLiveOverlay] header says for each [VoiceTurnState].
String faVoiceLiveStateLabel(VoiceTurnState state) => switch (state) {
  VoiceTurnState.idle => 'Idle',
  VoiceTurnState.listening => 'Listening…',
  VoiceTurnState.thinking => 'Thinking…',
  VoiceTurnState.speaking => 'Speaking',
};

/// A Gemini-Live-style voice session surface rendered OVER the active chat.
///
/// Deterministic: every visual input (state, meter level, text) is supplied
/// by the caller — no wall-clock animation — so widget tests and goldens are
/// pixel-stable while hosts may drive [meterLevel] from their audio edge.
class FaVoiceLiveOverlay extends StatelessWidget {
  /// Creates a live voice overlay.
  const FaVoiceLiveOverlay({
    super.key,
    required this.state,
    this.transcript = '',
    this.assistantText = '',
    this.error,
    this.meterLevel = 0,
    this.muted = false,
    this.onClose,
    this.onMicTap,
    this.onMute,
    this.compact = false,
  });

  /// Current turn state.
  final VoiceTurnState state;

  /// Recognised user transcript (live chip).
  final String transcript;

  /// Latest agent answer text while speaking.
  final String assistantText;

  /// Optional error shown inline (permission denied, STT/TTS failure).
  final String? error;

  /// Normalized audio level 0..1 for the waveform.
  final double meterLevel;

  /// Whether the microphone is muted.
  final bool muted;

  /// Closes / stops the live voice session.
  final VoidCallback? onClose;

  /// Push-to-talk / barge-in affordance.
  final VoidCallback? onMicTap;

  /// Toggles mute.
  final VoidCallback? onMute;

  /// Compact header-only form for narrow surfaces.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final active =
        state == VoiceTurnState.listening || state == VoiceTurnState.speaking;
    return Semantics(
      label: 'Voice live session',
      child: Material(
        type: MaterialType.transparency,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                scheme.surfaceContainerHighest.withValues(alpha: 0.96),
                scheme.primaryContainer.withValues(alpha: 0.92),
              ],
            ),
            border: Border.all(
              color: active
                  ? scheme.primary.withValues(alpha: 0.7)
                  : scheme.outlineVariant,
              width: 1.5,
            ),
            boxShadow: [
              BoxShadow(
                color: scheme.primary.withValues(alpha: active ? 0.28 : 0.10),
                blurRadius: active ? 28 : 16,
                spreadRadius: active ? 2 : 0,
              ),
            ],
          ),
          padding: EdgeInsets.all(compact ? 12 : 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _LivePill(active: active, theme: theme),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      faVoiceLiveStateLabel(state),
                      key: const ValueKey('voice-live-state'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  if (onMute != null)
                    IconButton(
                      tooltip: muted ? 'Unmute' : 'Mute',
                      key: const ValueKey('voice-live-mute'),
                      onPressed: onMute,
                      icon: Icon(
                        muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                        size: 20,
                      ),
                    ),
                  if (onClose != null)
                    IconButton(
                      tooltip: 'Close voice mode',
                      key: const ValueKey('voice-live-close'),
                      onPressed: onClose,
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                ],
              ),
              if (!compact) ...[
                const SizedBox(height: 8),
                Center(
                  child: CustomPaint(
                    key: const ValueKey('voice-live-waveform'),
                    size: const Size(280, 64),
                    painter: FaVoiceWaveformPainter(
                      level: meterLevel.clamp(0.0, 1.0),
                      color: active ? scheme.primary : scheme.outline,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                if (onMicTap != null)
                  Center(
                    child: Semantics(
                      button: true,
                      label: 'Voice input',
                      child: InkWell(
                        key: const ValueKey('voice-live-mic'),
                        customBorder: const CircleBorder(),
                        onTap: onMicTap,
                        child: Container(
                          width: 54,
                          height: 54,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: active
                                ? scheme.primary
                                : scheme.surfaceContainerHighest,
                            border: Border.all(
                              color: scheme.primary.withValues(alpha: 0.55),
                              width: 2,
                            ),
                          ),
                          child: Icon(
                            muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                            color: active
                                ? scheme.onPrimary
                                : scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
              if (transcript.trim().isNotEmpty) ...[
                const SizedBox(height: 10),
                _TranscriptChip(
                  key: const ValueKey('voice-live-transcript'),
                  text: transcript.trim(),
                  theme: theme,
                ),
              ],
              if (assistantText.trim().isNotEmpty && !compact) ...[
                const SizedBox(height: 8),
                Text(
                  assistantText.trim(),
                  key: const ValueKey('voice-live-answer'),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurface,
                    height: 1.25,
                  ),
                ),
              ],
              if (error != null && error!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(
                  error!,
                  key: const ValueKey('voice-live-error'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.error,
                  ),
                ),
              ],
              if (!compact) ...[
                const SizedBox(height: 8),
                Text(
                  'Voice is steered into the active chat session — speak to '
                  'interrupt',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _LivePill extends StatelessWidget {
  const _LivePill({required this.active, required this.theme});

  final bool active;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    final color = active
        ? theme.colorScheme.primary
        : theme.colorScheme.outline;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.6)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            'LIVE',
            style: theme.textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

class _TranscriptChip extends StatelessWidget {
  const _TranscriptChip({super.key, required this.text, required this.theme});

  final String text;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(
        '“$text”',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurface,
          fontStyle: FontStyle.italic,
        ),
      ),
    );
  }
}

/// Deterministic waveform bars derived from a normalized [level].
class FaVoiceWaveformPainter extends CustomPainter {
  /// Creates a waveform painter.
  const FaVoiceWaveformPainter({required this.level, required this.color});

  /// Normalized 0..1 audio level.
  final double level;

  /// Bar colour.
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const bars = 28;
    final width = size.width / bars;
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = math.max(2, width * 0.45);
    final center = size.height / 2;
    for (var i = 0; i < bars; i++) {
      final phase = (i / (bars - 1)) * math.pi;
      final base = (math.sin(phase) * 0.75 + 0.25).clamp(0.0, 1.0);
      final flutter = 0.55 + 0.45 * math.sin(i * 1.7 + level * 6.0);
      final h = math.max(3.0, base * flutter * size.height * (0.35 + level));
      final x = width * (i + 0.5);
      canvas.drawLine(
        Offset(x, center - h / 2),
        Offset(x, center + h / 2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant FaVoiceWaveformPainter oldDelegate) =>
      oldDelegate.level != level || oldDelegate.color != color;
}
