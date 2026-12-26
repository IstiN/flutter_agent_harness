/// Shared helpers for the voice panel's TTS presets and effective settings.
library;

import 'package:fa_ui/fa_ui.dart';

/// Effective per-session voice settings resolved for the panel controls.
typedef EffectiveVoiceSettings = ({
  String? voice,
  double speed,
  String language,
});

/// Resolves the effective voice/speed/language for [sessionId] from the
/// session override and the global audioTts slot.
EffectiveVoiceSettings resolveVoiceEffectiveSettings(
  MediaModelsStore? store,
  String sessionId,
) {
  final ttsSlot = store?.overrideFor(MediaSlot.audioTts);
  final settings = store?.voiceSessionSettings(sessionId);
  final voice = (settings?.voice != null && settings!.voice!.isNotEmpty)
      ? settings.voice
      : ttsSlot?.voice;
  final speed = settings?.voiceSpeed ?? ttsSlot?.voiceSpeed ?? 1.0;
  final language = _effectiveLanguage(settings?.voiceLanguage, ttsSlot?.voiceLanguage);
  return (voice: voice, speed: speed, language: language);
}

String _effectiveLanguage(String? session, String? global) {
  if (session != null && session.isNotEmpty) return session;
  if (global != null && global.isNotEmpty) return global;
  return 'auto';
}

/// One preset-sync plan for the audioTts slot.
typedef VoicePresetPlan = ({
  String key,
  String baseUrl,
  String modelId,
  List<FaVoicePreset> local,
  bool remote,
});

/// Builds the sync plan for [slot], or null when presets are not editable.
VoicePresetPlan? voicePresetPlan({
  required MediaSlotOverride? slot,
  required String activeBaseUrl,
}) {
  if (slot == null || slot.useMainConnection || slot.unsupported) return null;
  final baseUrl = slot.baseUrl.isEmpty ? activeBaseUrl : slot.baseUrl;
  final local = faVoicePresetsFor(baseUrl: baseUrl, modelId: slot.modelId);
  return (
    key: '$baseUrl|${slot.modelId}',
    baseUrl: baseUrl,
    modelId: slot.modelId,
    local: local,
    remote: local.isEmpty && isAiinSpeechModelId(slot.modelId),
  );
}

/// Fetches remote AIIN presets for [baseUrl]/[modelId].
Future<List<FaVoicePreset>> fetchRemoteVoicePresets(
  String baseUrl,
  String modelId,
) => faFetchAiinVoicePresets(baseUrl: baseUrl, modelId: modelId);
