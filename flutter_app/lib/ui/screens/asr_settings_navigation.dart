// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/services/agent_service.dart';
import 'package:fa/services/analytics.dart';
import 'package:fa/services/last_connection.dart';
import 'package:fa/services/provider_registry.dart';
import 'package:fa/ui/screens/settings.dart';
import 'package:fa/ui/screens/settings_navigation.dart';
import 'package:fa_ui/fa_ui.dart' as fa_ui;
import 'package:flutter/widgets.dart';

/// Opens the existing model configuration flow for a media slot.
///
/// A mounted [fa_ui.MediaModelsScope] goes straight to the slot's
/// provider/model editor and persists the result in that same store.
/// Lightweight embedders without a media store still land on the Providers &
/// Models settings surface rather than a dead Settings button.
Future<void> openMediaSlotSettings(
  BuildContext context, {
  required AgentService service,
  required String slot,
  ProviderRegistry? registry,
  LastConnectionStore? lastConnectionStore,
}) async {
  final isTts = slot == fa_ui.MediaSlot.audioTts;
  AppAnalytics.instance.screenOpened(
    isTts ? 'tts_audio_settings' : 'asr_transcription_settings',
  );
  final store = fa_ui.MediaModelsScope.maybeOf(context);
  if (store == null) {
    await fa_ui.pushFaPage<void>(
      context,
      SettingsScreen(
        service: service,
        env: service.env,
        registry: registry,
        lastConnectionStore: lastConnectionStore,
        categorized: true,
        category: SettingsCategory.providersModels,
      ),
      dialogMaxWidth: 840,
    );
    return;
  }

  final slotLabel = isTts
      ? context.l10n.mediaModelsSlotAudioTts
      : context.l10n.mediaModelsSlotTranscription;
  final result = await fa_ui.pushFaPage<fa_ui.MediaSlotEditorResult>(
    context,
    fa_ui.MediaSlotProviderPickerPage(
      slot: slot,
      title: context.l10n.mediaModelsEditTitle(slotLabel),
      initial: store.overrideFor(slot),
      mainBaseUrl: service.activeBaseUrl,
      registry: registry,
      connectedOnly: true,
    ),
  );
  if (result == null) return;
  await store.setOverride(slot, result.cleared ? null : result.override);
}

/// Opens the existing transcription-model configuration flow.
Future<void> openAsrTranscriptionSettings(
  BuildContext context, {
  required AgentService service,
  ProviderRegistry? registry,
  LastConnectionStore? lastConnectionStore,
}) => openMediaSlotSettings(
  context,
  service: service,
  slot: fa_ui.MediaSlot.transcription,
  registry: registry,
  lastConnectionStore: lastConnectionStore,
);

/// Opens the existing speech-synthesis-model configuration flow.
Future<void> openTtsAudioSettings(
  BuildContext context, {
  required AgentService service,
  ProviderRegistry? registry,
  LastConnectionStore? lastConnectionStore,
}) => openMediaSlotSettings(
  context,
  service: service,
  slot: fa_ui.MediaSlot.audioTts,
  registry: registry,
  lastConnectionStore: lastConnectionStore,
);
