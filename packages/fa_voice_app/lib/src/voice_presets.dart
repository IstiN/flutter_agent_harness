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
  final language = _effectiveLanguage(
    settings?.voiceLanguage,
    ttsSlot?.voiceLanguage,
  );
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

bool _looksLikeAiinHost(String baseUrl) {
  final url = baseUrl.toLowerCase();
  return url.contains('aiin.by') || url.contains('api.aiin');
}

/// Builds the sync plan for [slot], or null when presets are not editable.
VoicePresetPlan? voicePresetPlan({
  required MediaSlotOverride? slot,
  required String activeBaseUrl,
}) {
  if (slot != null && slot.unsupported) return null;
  // "Same as main connection" and a missing slot still speak through the
  // active AIIN connection on aiin.by. Those rows have no model id, so the
  // voice list used to stay empty.
  final followsMain =
      slot == null || slot.useMainConnection || slot.modelId.trim().isEmpty;
  final baseUrl = (slot == null || slot.baseUrl.isEmpty)
      ? activeBaseUrl
      : slot.baseUrl;
  final modelId = followsMain && _looksLikeAiinHost(baseUrl)
      ? 'aiin/aiin_tts'
      : (slot?.modelId ?? '');
  if (modelId.trim().isEmpty) return null;
  final local = faVoicePresetsFor(baseUrl: baseUrl, modelId: modelId);
  return (
    key: '$baseUrl|$modelId',
    baseUrl: baseUrl,
    modelId: modelId,
    local: local,
    remote: local.isEmpty && isAiinSpeechModelId(modelId),
  );
}

/// Fetches remote AIIN presets for [baseUrl]/[modelId].
Future<List<FaVoicePreset>> fetchRemoteVoicePresets(
  String baseUrl,
  String modelId,
) => faFetchAiinVoicePresets(baseUrl: baseUrl, modelId: modelId);
