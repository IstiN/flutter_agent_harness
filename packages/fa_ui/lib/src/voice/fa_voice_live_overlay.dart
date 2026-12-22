// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../chat/fa_glyphs.dart' show FaAiAvatar;
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;

import '../providers/voice_presets.dart';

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
    this.onChooseAsrModel,
    this.onChooseTtsModel,
    this.onChooseModels,
    this.needsAsrModel = false,
    this.needsTtsModel = false,
    this.compact = false,
    this.elapsed = Duration.zero,
    this.voicePresets = const [],
    this.voice,
    this.voiceSpeed = 1.0,
    this.onVoiceChanged,
    this.onVoiceSpeedChanged,
    this.onResetVoiceSettings,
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

  /// Opens the ASR (`transcription`) model picker.
  final VoidCallback? onChooseAsrModel;

  /// Opens the TTS (`audioTts`) model picker.
  final VoidCallback? onChooseTtsModel;

  /// Opens the voice/model settings surface.
  final VoidCallback? onChooseModels;

  /// Whether the ASR model is missing and must be chosen.
  final bool needsAsrModel;

  /// Whether the TTS model is missing and must be chosen.
  final bool needsTtsModel;

  /// Compact header-only form for narrow surfaces.
  final bool compact;

  /// Elapsed call time shown in the call bar (zero when idle/unknown).
  final Duration elapsed;

  /// Voices available for THIS session's voice agent (the global TTS slot's
  /// catalog). Empty hides the per-session voice picker.
  final List<FaVoicePreset> voicePresets;

  /// Currently effective voice for this session (session override, else the
  /// global `audioTts` voice).
  final String? voice;

  /// Currently effective speaking speed for this session (session override,
  /// else the global `audioTts` speed, 1.0 default).
  final double voiceSpeed;

  /// Saves the picked voice as THIS session's override.
  final ValueChanged<String>? onVoiceChanged;

  /// Saves the picked speed as THIS session's override.
  final ValueChanged<double>? onVoiceSpeedChanged;

  /// Clears this session's voice overrides (back to global defaults). Null
  /// hides the reset affordance (no session override active).
  final VoidCallback? onResetVoiceSettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final setupNeeded = needsAsrModel || needsTtsModel;
    final active =
        !setupNeeded &&
        (state == VoiceTurnState.listening || state == VoiceTurnState.speaking);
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
                  const FaAiAvatar(size: 26),
                  const SizedBox(width: 8),
                  _LivePill(active: active, theme: theme),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      setupNeeded
                          ? 'Choose voice models'
                          : faVoiceLiveStateLabel(state),
                      key: const ValueKey('voice-live-state'),
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Text(
                    _formatElapsed(elapsed),
                    key: const ValueKey('voice-live-duration'),
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (onChooseModels != null)
                    IconButton(
                      tooltip: 'Voice chat settings',
                      key: const ValueKey('voice-live-models'),
                      onPressed: onChooseModels,
                      icon: const Icon(Icons.settings_outlined, size: 20),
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
                      tooltip: 'End voice chat',
                      key: const ValueKey('voice-live-close'),
                      onPressed: onClose,
                      icon: Icon(
                        Icons.call_end_rounded,
                        size: 20,
                        color: scheme.error,
                      ),
                    ),
                ],
              ),
              if (!compact) ...[
                const SizedBox(height: 8),
                if (setupNeeded)
                  _VoiceSetupCard(
                    theme: theme,
                    needsAsrModel: needsAsrModel,
                    needsTtsModel: needsTtsModel,
                    onChooseAsrModel: onChooseAsrModel,
                    onChooseTtsModel: onChooseTtsModel,
                  )
                else
                  Row(
                    children: [
                      Expanded(
                        child: CustomPaint(
                          key: const ValueKey('voice-live-waveform'),
                          size: const Size(double.infinity, 36),
                          painter: FaVoiceWaveformPainter(
                            level: meterLevel.clamp(0.0, 1.0),
                            color: active ? scheme.primary : scheme.outline,
                          ),
                        ),
                      ),
                      if (onMicTap != null) ...[
                        const SizedBox(width: 10),
                        Semantics(
                          button: true,
                          label: 'Voice input',
                          child: InkWell(
                            key: const ValueKey('voice-live-mic'),
                            customBorder: const CircleBorder(),
                            onTap: onMicTap,
                            child: Container(
                              width: 40,
                              height: 40,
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
                                muted
                                    ? Icons.mic_off_rounded
                                    : Icons.mic_rounded,
                                size: 20,
                                color: active
                                    ? scheme.onPrimary
                                    : scheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
              ],
              if (!compact &&
                  voicePresets.isNotEmpty &&
                  onVoiceChanged != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Text(
                      'Voice',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FaVoicePresetPicker(
                        key: const ValueKey('voice-live-voice-picker'),
                        presets: voicePresets,
                        value: voice,
                        onChanged: onVoiceChanged!,
                      ),
                    ),
                    if (onResetVoiceSettings != null)
                      IconButton(
                        tooltip: 'Use global voice defaults',
                        key: const ValueKey('voice-live-voice-reset'),
                        onPressed: onResetVoiceSettings,
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.restart_alt_rounded, size: 18),
                      ),
                  ],
                ),
              ],
              if (!compact && onVoiceSpeedChanged != null) ...[
                const SizedBox(height: 2),
                Row(
                  children: [
                    Text(
                      'Speed',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    Expanded(
                      child: Slider(
                        key: const ValueKey('voice-live-voice-speed'),
                        value: voiceSpeed.clamp(0.5, 2.0),
                        min: 0.5,
                        max: 2.0,
                        divisions: 30,
                        onChanged: onVoiceSpeedChanged,
                      ),
                    ),
                    Text(
                      '${voiceSpeed.clamp(0.5, 2.0).toStringAsFixed(1)}x',
                      key: const ValueKey('voice-live-voice-speed-value'),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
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
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: scheme.errorContainer.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: scheme.error.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline_rounded,
                        size: 18,
                        color: scheme.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          error!,
                          key: const ValueKey('voice-live-error'),
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: scheme.onErrorContainer,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              if (!compact) ...[
                const SizedBox(height: 8),
                Text(
                  setupNeeded
                      ? 'Choose ASR and TTS models to go live — voice is '
                            'steered into the active chat session'
                      : 'Voice chat subagent is listening — heavy tasks go '
                            'to the main agent',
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

String _formatElapsed(Duration duration) {
  final minutes = duration.inMinutes;
  final seconds = duration.inSeconds % 60;
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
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

/// Setup card shown inside the overlay when ASR/TTS models are missing.
class _VoiceSetupCard extends StatelessWidget {
  const _VoiceSetupCard({
    required this.theme,
    required this.needsAsrModel,
    required this.needsTtsModel,
    this.onChooseAsrModel,
    this.onChooseTtsModel,
  });

  final ThemeData theme;
  final bool needsAsrModel;
  final bool needsTtsModel;
  final VoidCallback? onChooseAsrModel;
  final VoidCallback? onChooseTtsModel;

  @override
  Widget build(BuildContext context) {
    final scheme = theme.colorScheme;
    return Container(
      key: const ValueKey('voice-live-setup'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: scheme.primary.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.tune_rounded, size: 20, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Voice needs models',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Pick a speech-to-text model for your voice and a text-to-speech '
            'model for spoken replies. Voice is steered into the active chat '
            'session.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.25,
            ),
          ),
          if (needsAsrModel) ...[
            const SizedBox(height: 10),
            _VoiceModelChoice(
              label: 'Speech-to-text (ASR)',
              buttonLabel: 'Choose ASR model',
              buttonKey: const ValueKey('voice-live-choose-asr'),
              icon: Icons.mic_none_rounded,
              onPressed: onChooseAsrModel,
              theme: theme,
            ),
          ],
          if (needsTtsModel) ...[
            const SizedBox(height: 10),
            _VoiceModelChoice(
              label: 'Text-to-speech (TTS)',
              buttonLabel: 'Choose TTS model',
              buttonKey: const ValueKey('voice-live-choose-tts'),
              icon: Icons.record_voice_over_outlined,
              onPressed: onChooseTtsModel,
              theme: theme,
            ),
          ],
        ],
      ),
    );
  }
}

class _VoiceModelChoice extends StatelessWidget {
  const _VoiceModelChoice({
    required this.label,
    required this.buttonLabel,
    required this.buttonKey,
    required this.icon,
    required this.theme,
    this.onPressed,
  });

  final String label;
  final String buttonLabel;
  final Key buttonKey;
  final IconData icon;
  final VoidCallback? onPressed;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.labelLarge?.copyWith(
                color: scheme.onSurface,
              ),
            ),
          ),
          if (onPressed != null)
            FilledButton.tonal(
              key: buttonKey,
              onPressed: onPressed,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                textStyle: theme.textTheme.labelSmall,
              ),
              child: Text(buttonLabel),
            ),
        ],
      ),
    );
  }
}
