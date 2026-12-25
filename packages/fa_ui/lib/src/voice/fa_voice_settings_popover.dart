// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../providers/voice_presets.dart';

/// Grok-style per-session voice settings popover shown above the live voice
/// bar: Speed slider, two-column voice cards (with sample previews when the
/// preset publishes one), a Language selector and the reset/models links.
///
/// Every value is session-scoped — the callbacks write this session's
/// `VoiceSessionSettings` in the media store; global defaults stay untouched.
class FaVoiceSettingsPopover extends StatefulWidget {
  /// Creates the settings popover.
  const FaVoiceSettingsPopover({
    super.key,
    required this.presets,
    this.voice,
    this.voiceSpeed = 1.0,
    this.voiceLanguage = 'auto',
    this.onVoiceChanged,
    this.onVoiceSpeedChanged,
    this.onVoiceLanguageChanged,
    this.onReset,
    this.onOpenModels,
  });

  /// Voices available for the session's TTS model.
  final List<FaVoicePreset> presets;

  /// Currently effective voice id (session override, else global default).
  final String? voice;

  /// Currently effective speaking speed (0.5–2.0).
  final double voiceSpeed;

  /// Currently effective language hint (`auto` or a locale code).
  final String voiceLanguage;

  /// Saves the picked voice as this session's override.
  final ValueChanged<String>? onVoiceChanged;

  /// Saves the picked speed as this session's override.
  final ValueChanged<double>? onVoiceSpeedChanged;

  /// Saves the picked language as this session's override.
  final ValueChanged<String>? onVoiceLanguageChanged;

  /// Clears this session's overrides back to global defaults.
  final VoidCallback? onReset;

  /// Opens the shared model settings (ASR/TTS model pickers).
  final VoidCallback? onOpenModels;

  @override
  State<FaVoiceSettingsPopover> createState() => _FaVoiceSettingsPopoverState();
}

class _FaVoiceSettingsPopoverState extends State<FaVoiceSettingsPopover> {
  AudioPlayer? _player;
  StreamSubscription<void>? _completeSubscription;
  String? _playingId;

  @override
  void dispose() {
    unawaited(_completeSubscription?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _togglePreview(FaVoicePreset preset) async {
    final url = preset.sampleUrl;
    if (url == null || url.isEmpty) return;
    if (_playingId == preset.id) {
      await _stopPreview();
      return;
    }
    setState(() => _playingId = preset.id);
    try {
      final player = _player ??= AudioPlayer();
      _completeSubscription ??= player.onPlayerComplete.listen((_) {
        if (mounted) setState(() => _playingId = null);
      });
      await player.play(UrlSource(url));
    } on Object {
      if (mounted) setState(() => _playingId = null);
    }
  }

  Future<void> _stopPreview() async {
    try {
      await _player?.stop();
    } on Object {
      // Ignored — the state resets either way.
    }
    if (mounted) setState(() => _playingId = null);
  }

  List<String> _languages() {
    const languages = [
      'auto',
      'en',
      'ru',
      'es',
      'fr',
      'de',
      'pt',
      'it',
      'zh',
      'ja',
    ];
    final current = widget.voiceLanguage;
    return languages.contains(current) ? languages : [...languages, current];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final speed = widget.voiceSpeed.clamp(0.5, 2.0).toDouble();
    return Material(
      type: MaterialType.transparency,
      child: Container(
        key: const ValueKey('voice-live-voice-settings'),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: scheme.outlineVariant),
          boxShadow: [
            BoxShadow(
              color: scheme.shadow.withValues(alpha: 0.28),
              blurRadius: 24,
              offset: const Offset(0, 8),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  'Speed',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Slider(
                    key: const ValueKey('voice-live-voice-speed'),
                    value: speed,
                    min: 0.5,
                    max: 2.0,
                    divisions: 30,
                    onChanged: widget.onVoiceSpeedChanged,
                  ),
                ),
                SizedBox(
                  width: 44,
                  child: Text(
                    '${speed.toStringAsFixed(1)}x',
                    key: const ValueKey('voice-live-voice-speed-value'),
                    textAlign: TextAlign.end,
                    style: theme.textTheme.labelLarge?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            if (widget.presets.isNotEmpty) ...[
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 290),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final cardWidth = (constraints.maxWidth - 8) / 2;
                    return SingleChildScrollView(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final preset in widget.presets)
                            SizedBox(
                              width: cardWidth,
                              child: _VoiceChoiceCard(
                                preset: preset,
                                selected: _sameVoice(widget.voice, preset.id),
                                playing: _playingId == preset.id,
                                onSelect: () =>
                                    widget.onVoiceChanged?.call(preset.id),
                                onPreview: preset.sampleUrl == null
                                    ? null
                                    : () => unawaited(_togglePreview(preset)),
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
            const SizedBox(height: 8),
            Row(
              children: [
                Text(
                  'Language',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                DropdownButton<String>(
                  key: const ValueKey('voice-live-voice-language'),
                  value: widget.voiceLanguage,
                  underline: const SizedBox.shrink(),
                  items: [
                    for (final language in _languages())
                      DropdownMenuItem(
                        value: language,
                        child: Text(_languageLabel(language)),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null) return;
                    widget.onVoiceLanguageChanged?.call(value);
                  },
                ),
              ],
            ),
            if (widget.onReset != null || widget.onOpenModels != null) ...[
              const SizedBox(height: 2),
              Row(
                children: [
                  if (widget.onOpenModels != null)
                    TextButton.icon(
                      key: const ValueKey('voice-live-open-models'),
                      onPressed: widget.onOpenModels,
                      icon: const Icon(Icons.tune_rounded, size: 16),
                      label: const Text('Voice models'),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  const Spacer(),
                  if (widget.onReset != null)
                    TextButton(
                      key: const ValueKey('voice-live-voice-reset'),
                      onPressed: widget.onReset,
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      child: const Text('Reset'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  static bool _sameVoice(String? a, String b) =>
      a != null && a.toLowerCase() == b.toLowerCase();

  static String _languageLabel(String language) => switch (language) {
    'auto' => 'Auto-detect',
    'en' => 'English',
    'ru' => 'Русский',
    'es' => 'Español',
    'fr' => 'Français',
    'de' => 'Deutsch',
    'pt' => 'Português',
    'it' => 'Italiano',
    'zh' => '中文',
    'ja' => '日本語',
    _ => language,
  };
}

class _VoiceChoiceCard extends StatelessWidget {
  const _VoiceChoiceCard({
    required this.preset,
    required this.selected,
    required this.playing,
    required this.onSelect,
    required this.onPreview,
  });

  final FaVoicePreset preset;
  final bool selected;
  final bool playing;
  final VoidCallback onSelect;
  final VoidCallback? onPreview;

  String get _initial {
    final label = preset.label.trim();
    if (label.isEmpty) return '?';
    return label.characters.first.toUpperCase();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return SizedBox(
      height: 58,
      child: Material(
        color: selected
            ? scheme.primaryContainer.withValues(alpha: 0.68)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.42),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: selected ? scheme.primary : scheme.outlineVariant,
            width: selected ? 1.4 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('voice-live-voice-${preset.id}'),
          borderRadius: BorderRadius.circular(14),
          onTap: onSelect,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(9, 6, 6, 6),
            child: Row(
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    CircleAvatar(
                      radius: 14,
                      backgroundColor: selected
                          ? scheme.primary
                          : scheme.surfaceContainerHigh,
                      child: Text(
                        _initial,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: selected
                              ? scheme.onPrimary
                              : scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (selected)
                      Positioned(
                        right: -3,
                        bottom: -3,
                        child: Container(
                          decoration: BoxDecoration(
                            color: scheme.surface,
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            Icons.check_circle_rounded,
                            size: 14,
                            color: scheme.primary,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        preset.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (preset.trait != null && preset.trait!.isNotEmpty)
                        Text(
                          preset.trait!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (onPreview != null)
                  IconButton(
                    key: ValueKey('voice-live-voice-play-${preset.id}'),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints.tightFor(
                      width: 26,
                      height: 26,
                    ),
                    iconSize: 17,
                    tooltip: 'Preview voice',
                    color: selected ? scheme.primary : scheme.onSurfaceVariant,
                    icon: Icon(
                      playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
                    ),
                    onPressed: onPreview,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
