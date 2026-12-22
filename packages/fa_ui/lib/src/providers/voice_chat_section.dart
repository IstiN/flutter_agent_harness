// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show ModelsEndpointFetcher;

import 'package:fa_ui/src/providers/media_models_section.dart';
import 'package:fa_ui/src/providers/task_models_section.dart';
import 'package:fa_ui/src/providers/voice_presets.dart';
import 'package:fa_ui/src/stores/media_models_store.dart';
import 'package:fa_ui/src/stores/provider_registry.dart';
import 'package:fa_ui/src/stores/task_models_store.dart';

/// Fetches the remote voice presets for [modelId] (AIIN catalog).
typedef VoicePresetsFetcher =
    Future<List<FaVoicePreset>> Function({
      required String? baseUrl,
      required String modelId,
    });

/// The dedicated "Voice chat" settings section: the voice-chat subagent's
/// routing model, TTS voice model, and ASR transcription model — all chosen
/// with the SAME provider→model flow the other model settings use.
///
/// The routing row edits `task_models.json`'s `voice` role; the TTS and
/// transcription rows edit `media_models.json`'s `audioTts` and
/// `transcription` slots (including "Same as main connection", which enables
/// direct audio chat). Each row is omitted when its store is unavailable.
class VoiceChatSection extends StatelessWidget {
  /// Creates the voice-chat settings section.
  const VoiceChatSection({
    super.key,
    this.taskStore,
    this.mediaStore,
    this.mainBaseUrl = '',
    this.mainModelId = '',
    this.registry,
    this.modelsFetcher,
    this.onSlotEditorOpened,
    this.onSlotOverrideSaved,
    this.sessionId,
    this.voicePresetsFetcher,
  });

  /// Routing-model store; falls back to the nearest [TaskModelsScope].
  final TaskModelsStore? taskStore;

  /// Media model store; falls back to the nearest [MediaModelsScope].
  final MediaModelsStore? mediaStore;

  /// Main connection base URL for the pickers.
  final String mainBaseUrl;

  /// Main model id shown as the fallback subtitle.
  final String mainModelId;

  /// Saved providers listed in the pickers.
  final ProviderRegistry? registry;

  /// `/models` fetch override (tests).
  final ModelsEndpointFetcher? modelsFetcher;

  /// Host hooks forwarded to the media-slot editor.
  final void Function(String slot)? onSlotEditorOpened;
  final void Function(String slot)? onSlotOverrideSaved;

  /// Main-session id when the settings are opened for a concrete voice
  /// agent: enables per-session voice overrides (global settings stay the
  /// defaults). Null hides the session section.
  final String? sessionId;

  /// Remote voice-catalog fetch override (tests); null uses the AIIN
  /// `/audio/speech/models` fetch.
  final VoicePresetsFetcher? voicePresetsFetcher;

  @override
  Widget build(BuildContext context) {
    final tasks = taskStore ?? TaskModelsScope.maybeOf(context);
    final media = mediaStore ?? MediaModelsScope.maybeOf(context);
    if (tasks == null && media == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
          child: Text(
            'Voice chat', // l10n:ignore
            style: theme.textTheme.labelMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Text(
            'The live voice-chat subagent uses these models. The routing '
            'model only speaks and forwards heavy tasks to the main agent; '
            'transcription = Same as main sends audio directly.',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
        ),
        if (tasks != null)
          TaskModelsSection(
            store: tasks,
            roles: const [TaskRole.voice],
            mainBaseUrl: mainBaseUrl,
            mainModelId: mainModelId,
            registry: registry,
            modelsFetcher: modelsFetcher,
          ),
        if (tasks != null && media != null) const SizedBox(height: 8),
        if (media != null)
          MediaModelsSection(
            store: media,
            slots: const [MediaSlot.audioTts, MediaSlot.transcription],
            showHeader: false,
            mainBaseUrl: mainBaseUrl,
            registry: registry,
            modelsFetcher: modelsFetcher,
            onSlotEditorOpened: onSlotEditorOpened,
            onSlotOverrideSaved: onSlotOverrideSaved,
          ),
        if (media != null)
          AnimatedBuilder(
            animation: media,
            builder: (_, _) => _VoiceTuningPanel(
              store: media,
              sessionId: sessionId,
              presetsFetcher: voicePresetsFetcher,
            ),
          ),
      ],
    );
  }
}

/// Voice appearance/tuning below the model pickers: speaking speed, a
/// two-column voice-card grid with preview play, and the language hint.
/// Values persist on the `audioTts` slot override.
class _VoiceTuningPanel extends StatefulWidget {
  const _VoiceTuningPanel({
    required this.store,
    this.sessionId,
    this.presetsFetcher,
  });

  final MediaModelsStore store;
  final String? sessionId;
  final VoicePresetsFetcher? presetsFetcher;

  @override
  State<_VoiceTuningPanel> createState() => _VoiceTuningPanelState();
}

class _VoiceTuningPanelState extends State<_VoiceTuningPanel> {
  AudioPlayer? _player;
  StreamSubscription<void>? _done;
  String? _playing;
  double? _draggingSpeed;
  String? _remotePresetsKey;
  List<FaVoicePreset> _remotePresets = const [];

  @override
  void initState() {
    super.initState();
    _scheduleRemotePresets();
  }

  @override
  void didUpdateWidget(covariant _VoiceTuningPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleRemotePresets();
  }

  void _scheduleRemotePresets() {
    final override = widget.store.overrideFor(MediaSlot.audioTts);
    if (override == null) return;
    if (faVoicePresetsFor(
      baseUrl: override.baseUrl,
      modelId: override.modelId,
    ).isNotEmpty) {
      return;
    }
    if (!isAiinSpeechModelId(override.modelId)) return;
    final key = '${override.baseUrl}|${override.modelId}';
    if (_remotePresetsKey == key) return;
    _remotePresetsKey = key;
    unawaited(_loadRemotePresets(override, key));
  }

  Future<void> _loadRemotePresets(
    MediaSlotOverride override,
    String key,
  ) async {
    final fetcher = widget.presetsFetcher;
    final presets = fetcher != null
        ? await fetcher(baseUrl: override.baseUrl, modelId: override.modelId)
        : await faFetchAiinVoicePresets(
            baseUrl: override.baseUrl,
            modelId: override.modelId,
          );
    if (!mounted || _remotePresetsKey != key) return;
    setState(() => _remotePresets = presets);
  }

  @override
  void dispose() {
    unawaited(_done?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _togglePreview(String url) async {
    if (_playing == url) {
      await _player?.stop();
      if (mounted) setState(() => _playing = null);
      return;
    }
    try {
      final player = _player ??= AudioPlayer();
      _done ??= player.onPlayerComplete.listen((_) {
        if (mounted) setState(() => _playing = null);
      });
      await player.play(UrlSource(url));
      if (mounted) setState(() => _playing = url);
    } on Object {
      if (mounted) setState(() => _playing = null);
    }
  }

  Future<void> _save(MediaSlotOverride current, MediaSlotOverride next) =>
      widget.store.setOverride(MediaSlot.audioTts, next);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final override = widget.store.overrideFor(MediaSlot.audioTts);
    if (override == null ||
        override.useMainConnection ||
        override.unsupported) {
      return const SizedBox.shrink();
    }
    final localPresets = faVoicePresetsFor(
      baseUrl: override.baseUrl,
      modelId: override.modelId,
    );
    final presets = localPresets.isNotEmpty ? localPresets : _remotePresets;
    final cards = presets.isNotEmpty
        ? presets
        : <FaVoicePreset>[
            FaVoicePreset(
              id: override.voice ?? 'default',
              label: override.voice ?? 'Default',
            ),
          ];
    final selected = override.voice;
    final speed = _draggingSpeed ?? override.voiceSpeed;
    final language =
        (override.voiceLanguage == null || override.voiceLanguage!.isEmpty)
        ? 'auto'
        : override.voiceLanguage!;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: Text('Speed', style: theme.textTheme.labelLarge)),
              Text(
                '${speed.toStringAsFixed(1)}x',
                key: const ValueKey('voice-speed-value'),
                style: theme.textTheme.labelMedium,
              ),
            ],
          ),
          Slider(
            key: const ValueKey('voice-speed-slider'),
            value: speed.clamp(0.5, 2.0),
            min: 0.5,
            max: 2.0,
            divisions: 30,
            onChanged: (value) => setState(() => _draggingSpeed = value),
            onChangeEnd: (value) {
              setState(() => _draggingSpeed = null);
              unawaited(
                _save(
                  override,
                  override.copyWithVoiceTuning(voiceSpeed: value),
                ),
              );
            },
          ),
          const SizedBox(height: 4),
          LayoutBuilder(
            builder: (context, constraints) {
              final width = (constraints.maxWidth - 8) / 2;
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final preset in cards)
                    SizedBox(
                      width: width,
                      child: _VoiceCard(
                        preset: preset,
                        selected: selected == preset.id,
                        playing: _playing == preset.sampleUrl,
                        onSelect: () => unawaited(
                          _save(
                            override,
                            override.copyWithVoiceTuning(voice: preset.id),
                          ),
                        ),
                        onPreview: preset.sampleUrl == null
                            ? null
                            : () =>
                                  unawaited(_togglePreview(preset.sampleUrl!)),
                      ),
                    ),
                ],
              );
            },
          ),
          if (widget.sessionId != null && widget.sessionId!.isNotEmpty) ...[
            const Divider(height: 24),
            _VoiceSessionOverride(
              store: widget.store,
              sessionId: widget.sessionId!,
              globalOverride: override,
              presets: presets,
            ),
            const SizedBox(height: 12),
          ] else
            const SizedBox(height: 12),
          Row(
            children: [
              const Expanded(child: Text('Language')),
              DropdownButton<String>(
                key: const ValueKey('voice-language'),
                value: language,
                underline: const SizedBox.shrink(),
                items: const [
                  DropdownMenuItem(value: 'auto', child: Text('Auto-detect')),
                  DropdownMenuItem(value: 'en', child: Text('English')),
                  DropdownMenuItem(value: 'ru', child: Text('Русский')),
                  DropdownMenuItem(value: 'es', child: Text('Español')),
                  DropdownMenuItem(value: 'fr', child: Text('Français')),
                  DropdownMenuItem(value: 'de', child: Text('Deutsch')),
                  DropdownMenuItem(value: 'pt', child: Text('Português')),
                  DropdownMenuItem(value: 'it', child: Text('Italiano')),
                  DropdownMenuItem(value: 'zh', child: Text('中文')),
                  DropdownMenuItem(value: 'ja', child: Text('日本語')),
                ],
                onChanged: (value) {
                  if (value == null) return;
                  unawaited(
                    _save(
                      override,
                      override.copyWithVoiceTuning(
                        voiceLanguage: value == 'auto' ? '' : value,
                      ),
                    ),
                  );
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Per-voice-agent voice selection bound to [sessionId]; the global
/// `audioTts` voice stays the default until the user picks one here.
class _VoiceSessionOverride extends StatelessWidget {
  const _VoiceSessionOverride({
    required this.store,
    required this.sessionId,
    required this.globalOverride,
    required this.presets,
  });

  final MediaModelsStore store;
  final String sessionId;
  final MediaSlotOverride globalOverride;
  final List<FaVoicePreset> presets;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final settings = store.voiceSessionSettings(sessionId);
    final globalVoice = globalOverride.voice;
    final currentVoice = (settings?.voice?.isNotEmpty ?? false)
        ? settings!.voice
        : globalVoice;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'This voice agent (session)',
                style: theme.textTheme.labelLarge,
              ),
            ),
            if (settings != null)
              TextButton(
                key: const ValueKey('voice-session-reset'),
                onPressed: () =>
                    unawaited(store.setVoiceSessionSettings(sessionId, null)),
                child: const Text('Use global defaults'),
              ),
          ],
        ),
        Text(
          'Defaults: '
          '${globalVoice == null || globalVoice.isEmpty ? 'auto' : globalVoice}',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            const Text('Voice for this session'),
            const SizedBox(width: 12),
            Expanded(
              child: FaVoicePresetPicker(
                key: const ValueKey('voice-session-picker'),
                presets: presets,
                value: currentVoice,
                onChanged: (voice) => unawaited(
                  store.setVoiceSessionSettings(
                    sessionId,
                    (settings ?? const VoiceSessionSettings()).copyWith(
                      voice: voice,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _VoiceCard extends StatelessWidget {
  const _VoiceCard({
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Material(
      color: selected
          ? scheme.primaryContainer
          : scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? scheme.primary : scheme.outlineVariant,
        ),
      ),
      child: InkWell(
        key: ValueKey('voice-card-${preset.id}'),
        borderRadius: BorderRadius.circular(12),
        onTap: onSelect,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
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
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                key: ValueKey('voice-card-play-${preset.id}'),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 32,
                ),
                iconSize: 18,
                icon: Icon(
                  playing ? Icons.stop_rounded : Icons.play_arrow_rounded,
                ),
                onPressed: onPreview,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
