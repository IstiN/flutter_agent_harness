// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../chat/fa_glyphs.dart' show FaAiAvatar;
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show VoiceTurnState;

import '../providers/voice_presets.dart';
import '../strings/fa_ui_strings.dart';
import 'fa_voice_settings_popover.dart';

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
    this.wavePhase = 0,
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
    this.voiceLanguage = 'auto',
    this.onVoiceChanged,
    this.onVoiceSpeedChanged,
    this.onVoiceLanguageChanged,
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

  /// Normalized 0..1 animation phase for the listening waveform (the host's
  /// mic-meter poll advances it — no wall-clock ticker, so tests stay
  /// deterministic and the wave still travels while listening).
  final double wavePhase;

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

  /// Currently effective language hint for this session (`auto` default).
  final String voiceLanguage;

  /// Saves the picked language as THIS session's override.
  final ValueChanged<String>? onVoiceLanguageChanged;

  /// Clears this session's voice overrides (back to global defaults). Null
  /// hides the reset affordance (no session override active).
  final VoidCallback? onResetVoiceSettings;

  @override
  Widget build(BuildContext context) => _FaVoiceLiveOverlayBody(overlay: this);
}

class _FaVoiceLiveOverlayBody extends StatefulWidget {
  const _FaVoiceLiveOverlayBody({required this.overlay});

  final FaVoiceLiveOverlay overlay;

  @override
  State<_FaVoiceLiveOverlayBody> createState() =>
      _FaVoiceLiveOverlayBodyState();
}

class _FaVoiceLiveOverlayBodyState extends State<_FaVoiceLiveOverlayBody> {
  FaVoiceLiveOverlay get _o => widget.overlay;

  VoiceTurnState get state => _o.state;
  String get transcript => _o.transcript;
  String get assistantText => _o.assistantText;
  String? get error => _o.error;
  double get meterLevel => _o.meterLevel;
  double get wavePhase => _o.wavePhase;
  bool get muted => _o.muted;
  VoidCallback? get onClose => _o.onClose;
  VoidCallback? get onMicTap => _o.onMicTap;
  VoidCallback? get onMute => _o.onMute;
  VoidCallback? get onChooseAsrModel => _o.onChooseAsrModel;
  VoidCallback? get onChooseTtsModel => _o.onChooseTtsModel;
  VoidCallback? get onChooseModels => _o.onChooseModels;
  bool get needsAsrModel => _o.needsAsrModel;
  bool get needsTtsModel => _o.needsTtsModel;
  bool get compact => _o.compact;
  Duration get elapsed => _o.elapsed;
  List<FaVoicePreset> get voicePresets => _o.voicePresets;
  String? get voice => _o.voice;
  double get voiceSpeed => _o.voiceSpeed;
  String get voiceLanguage => _o.voiceLanguage;
  ValueChanged<String>? get onVoiceChanged => _o.onVoiceChanged;
  ValueChanged<double>? get onVoiceSpeedChanged => _o.onVoiceSpeedChanged;
  ValueChanged<String>? get onVoiceLanguageChanged => _o.onVoiceLanguageChanged;
  VoidCallback? get onResetVoiceSettings => _o.onResetVoiceSettings;

  bool _showSettings = false;

  bool get _hasVoiceSettings =>
      voicePresets.isNotEmpty ||
      onVoiceChanged != null ||
      onVoiceSpeedChanged != null ||
      onVoiceLanguageChanged != null;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final strings = FaUiStrings.of(context);
    final setupNeeded = needsAsrModel || needsTtsModel;
    final active =
        !setupNeeded &&
        (state == VoiceTurnState.listening || state == VoiceTurnState.speaking);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!compact && _showSettings) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Align(
              alignment: Alignment.centerRight,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: FaVoiceSettingsPopover(
                  presets: voicePresets,
                  voice: voice,
                  voiceSpeed: voiceSpeed,
                  voiceLanguage: voiceLanguage,
                  onVoiceChanged: onVoiceChanged,
                  onVoiceSpeedChanged: onVoiceSpeedChanged,
                  onVoiceLanguageChanged: onVoiceLanguageChanged,
                  onReset: onResetVoiceSettings,
                  onOpenModels: onChooseModels == null
                      ? null
                      : () {
                          setState(() => _showSettings = false);
                          onChooseModels!();
                        },
                ),
              ),
            ),
          ),
        ],
        Semantics(
          label: strings.voiceLiveSemanticsTitle,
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
                    color: scheme.primary.withValues(
                      alpha: active ? 0.28 : 0.10,
                    ),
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
                              ? strings.voiceLiveChooseModels
                              : strings.voiceLiveStateLabel(state),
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
                      if (onChooseModels != null || _hasVoiceSettings)
                        IconButton(
                          tooltip: strings.voiceLiveSettingsTooltip,
                          key: const ValueKey('voice-live-models'),
                          onPressed: () {
                            if (_hasVoiceSettings && !compact) {
                              setState(() => _showSettings = !_showSettings);
                            } else {
                              onChooseModels?.call();
                            }
                          },
                          icon: Icon(
                            _showSettings
                                ? Icons.tune_rounded
                                : Icons.settings_outlined,
                            size: 20,
                          ),
                        ),
                      if (onMute != null)
                        IconButton(
                          tooltip: muted
                              ? strings.voiceLiveUnmuteTooltip
                              : strings.voiceLiveMuteTooltip,
                          key: const ValueKey('voice-live-mute'),
                          onPressed: onMute,
                          icon: Icon(
                            muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                            size: 20,
                          ),
                        ),
                      if (onClose != null)
                        IconButton(
                          tooltip: strings.voiceLiveEndTooltip,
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
                        strings: strings,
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
                              size: const Size(double.infinity, 48),
                              painter: FaVoiceWaveformPainter(
                                level: meterLevel.clamp(0.0, 1.0),
                                phase: wavePhase,
                                color: active ? scheme.primary : scheme.outline,
                              ),
                            ),
                          ),
                          if (onMicTap != null) ...[
                            const SizedBox(width: 10),
                            Semantics(
                              button: true,
                              label: strings.voiceLiveVoiceInputSemantics,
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
                                      color: scheme.primary.withValues(
                                        alpha: 0.55,
                                      ),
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
                          ? strings.voiceLiveFooterSetup
                          : strings.voiceLiveFooterListening,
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
        ),
      ],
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
            FaUiStrings.of(context).voiceLiveBadge,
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

/// Listening waveform in the style of YoLoIT's assistant arms: a stack of
/// smooth glowing sine curves fading to transparent at the edges, amplitude
/// driven by the normalized mic [level] and travelling with [phase]. Purely
/// deterministic (no ticker) so goldens stay pixel-stable; the host advances
/// [phase] from the mic-meter poll.
class FaVoiceWaveformPainter extends CustomPainter {
  /// Creates a waveform painter.
  const FaVoiceWaveformPainter({
    required this.level,
    required this.color,
    this.phase = 0,
  });

  /// Normalized 0..1 audio level.
  final double level;

  /// Base colour of the glowing curves.
  final Color color;

  /// Normalized 0..1 animation phase.
  final double phase;

  /// Catmull-Rom → cubic bezier smooth path through sampled points.
  static Path _smoothPath(List<Offset> pts) {
    final path = Path();
    if (pts.isEmpty) return path;
    path.moveTo(pts[0].dx, pts[0].dy);
    for (var i = 0; i < pts.length - 1; i++) {
      final p0 = pts[i > 0 ? i - 1 : 0];
      final p1 = pts[i];
      final p2 = pts[i + 1];
      final p3 = pts[i + 2 < pts.length ? i + 2 : i + 1];
      path.cubicTo(
        p1.dx + (p2.dx - p0.dx) / 6,
        p1.dy + (p2.dy - p0.dy) / 6,
        p2.dx - (p3.dx - p1.dx) / 6,
        p2.dy - (p3.dy - p1.dy) / 6,
        p2.dx,
        p2.dy,
      );
    }
    return path;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final cy = size.height / 2;
    final t = phase * 2 * math.pi;
    // Never fully silent: yoloit-style idle floor keeps the arms alive.
    final amplitude = 0.15 + level.clamp(0.0, 1.0) * 0.85;
    final scale = math.max(0.55, size.height / 80);
    final light = Color.lerp(color, Colors.white, 0.35)!;
    final accent = Color.lerp(color, Colors.lightBlueAccent, 0.5)!;
    final warm = Color.lerp(color, Colors.deepPurpleAccent, 0.35)!;
    final defs = <(double, Color, double, double, double, double)>[
      (1.00, color, 1.6, 14.0, 0.65, 0.00),
      (0.90, light, 1.2, 11.0, 0.55, 0.90),
      (0.78, accent, 1.0, 9.0, 0.50, 1.80),
      (0.65, Color.lerp(light, color, 0.45)!, 0.9, 8.0, 0.45, 2.75),
      (0.52, Color.lerp(light, warm, 0.18)!, 0.8, 7.0, 0.40, 3.70),
      (0.40, Color.lerp(accent, light, 0.10)!, 0.7, 6.0, 0.35, 4.70),
      (0.28, Color.lerp(light, accent, 0.55)!, 0.6, 5.0, 0.28, 5.60),
    ];
    const steps = 64;
    for (final (coeff, waveColor, strokeW, glowW, alpha, offset) in defs) {
      final pts = <Offset>[];
      for (var i = 0; i <= steps; i++) {
        final frac = i / steps;
        // Bright in the middle, fading to transparent at both edges.
        final distance = (frac - 0.5).abs() * 2;
        final env = math.cos(distance * math.pi / 2);
        final wave =
            math.sin(t + frac * math.pi * 2.5 + offset) * 0.65 +
            math.sin(t * 2.0 + frac * math.pi * 4.5 + offset * 1.3) * 0.35;
        final yOff = wave * size.height * 0.42 * amplitude * coeff * env;
        pts.add(Offset(frac * size.width, cy + yOff));
      }
      final path = _smoothPath(pts);
      final sw = strokeW * scale;
      final gw = glowW * scale;
      Shader shader(double a) => ui.Gradient.linear(
        Offset(0, cy),
        Offset(size.width, cy),
        [
          waveColor.withValues(alpha: 0),
          waveColor.withValues(alpha: a),
          waveColor.withValues(alpha: 0),
        ],
        const [0.0, 0.5, 1.0],
      );
      // Wide outer glow.
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = gw
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..shader = shader(alpha * 0.20)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 8),
      );
      // Mid bloom.
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = gw * 0.45
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..shader = shader(alpha * 0.45)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 2.5),
      );
      // Sharp core line.
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(0.8, sw)
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..shader = shader(alpha),
      );
    }
  }

  @override
  bool shouldRepaint(covariant FaVoiceWaveformPainter oldDelegate) =>
      oldDelegate.level != level ||
      oldDelegate.color != color ||
      oldDelegate.phase != phase;
}

/// Setup card shown inside the overlay when ASR/TTS models are missing.
class _VoiceSetupCard extends StatelessWidget {
  const _VoiceSetupCard({
    required this.theme,
    required this.strings,
    required this.needsAsrModel,
    required this.needsTtsModel,
    this.onChooseAsrModel,
    this.onChooseTtsModel,
  });

  final ThemeData theme;
  final FaUiStrings strings;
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
                  strings.voiceLiveSetupTitle,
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
            strings.voiceLiveSetupBody,
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.25,
            ),
          ),
          if (needsAsrModel) ...[
            const SizedBox(height: 10),
            _VoiceModelChoice(
              label: strings.voiceLiveAsrLabel,
              buttonLabel: strings.voiceLiveAsrAction,
              buttonKey: const ValueKey('voice-live-choose-asr'),
              icon: Icons.mic_none_rounded,
              onPressed: onChooseAsrModel,
              theme: theme,
            ),
          ],
          if (needsTtsModel) ...[
            const SizedBox(height: 10),
            _VoiceModelChoice(
              label: strings.voiceLiveTtsLabel,
              buttonLabel: strings.voiceLiveTtsAction,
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
