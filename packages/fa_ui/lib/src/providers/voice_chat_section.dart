// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart'
    show ModelsEndpointFetcher;

import 'package:fa_ui/src/providers/media_models_section.dart';
import 'package:fa_ui/src/providers/task_models_section.dart';
import 'package:fa_ui/src/stores/media_models_store.dart';
import 'package:fa_ui/src/stores/provider_registry.dart';
import 'package:fa_ui/src/stores/task_models_store.dart';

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
      ],
    );
  }
}
