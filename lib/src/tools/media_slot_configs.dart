/// Media-slot → tool-config adapters (gh-1984 AC5/AC8): the persisted
/// `models:` slots (`vision`, `transcription`) are the ONE source of truth
/// every host reads — the app writes them (its media-models store shares
/// the slot schema, see [MediaSlotModelConfig]), the CLI settings flow
/// writes them (`/models set vision <id>`, `/settings` → Media models),
/// and these resolvers turn them into the tool configs the plain CLI and
/// headless hosts register `inspect_image`/`transcribe_audio` with.
///
/// Precedence lives at the executable (`bin/fah.dart`): an explicit
/// `--vision-model`/`--transcribe-model` flag stays the override; without
/// one the persisted slot serves. Resolution runs per read/tool call via
/// the host's live resolver closures, so `/models set` edits (and a key
/// landing in the secure store) apply without a restart.
///
/// A `useMainConnection: true` slot resolves to null here BY DESIGN: the
/// main connection's model is the chat model — riding it would inspect
/// images with the very model that cannot see them (or with itself when it
/// can: redundant). The media generation tools (image/TTS/video) keep
/// their own explicit main-connection opt-in semantics.
library;

import '../model_roles/media_model_slots.dart';
import '../model_roles/models_config.dart';
import 'availability.dart';
import 'generate_image.dart' show MediaKeyResolver, resolveMediaSlotKey;
import 'inspect_image.dart';
import 'transcribe_audio.dart';

/// The `vision` slot as an [InspectImageConfig], or null when the slot is
/// unconfigured (no `models.slots.vision` override, or the
/// main-connection opt-in — see the library docs). An unresolvable key
/// still builds the config with an empty key: the slot IS configured (the
/// tool registers, /tools says so), and the call fails with the provider's
/// auth error — the read auto-route degrades to the omission note + reason
/// (gh-1984 AC6) instead of hiding the misconfiguration.
Future<InspectImageConfig?> resolveVisionSlotInspectConfig(
  ModelsConfig? modelsConfig, {
  required MediaKeyResolver resolveKey,
  String mainBaseUrl = '',
  String mainApiKey = '',
}) async {
  final override = modelsConfig?.slots['vision'];
  // Issue #2085: an unsupported slot removes the capability — null keeps
  // the tool unregistered exactly like the main-connection opt-in.
  if (override == null ||
      override.isMainConnectionOptIn ||
      override.unsupported) {
    return null;
  }
  final key = await resolveMediaSlotKey(
    override,
    mainBaseUrl: mainBaseUrl,
    mainApiKey: mainApiKey,
    resolveKey: resolveKey,
  );
  return InspectImageConfig(
    modelId: override.modelId,
    apiKey: key,
    baseUrl: override.baseUrl,
    providerKind: override.providerKind,
  );
}

/// The `transcription` slot as a [TranscribeAudioConfig], or null when the
/// slot is unconfigured (same rules as [resolveVisionSlotInspectConfig]).
/// The adapter family stays unset — the transcribe tool infers it from the
/// endpoint host (openai / groq / custom).
Future<TranscribeAudioConfig?> resolveTranscriptionSlotConfig(
  ModelsConfig? modelsConfig, {
  required MediaKeyResolver resolveKey,
  String mainBaseUrl = '',
  String mainApiKey = '',
}) async {
  final override = modelsConfig?.slots['transcription'];
  // Issue #2085: an unsupported slot removes the capability — null keeps
  // the tool unregistered exactly like the main-connection opt-in.
  if (override == null ||
      override.isMainConnectionOptIn ||
      override.unsupported) {
    return null;
  }
  final key = await resolveMediaSlotKey(
    override,
    mainBaseUrl: mainBaseUrl,
    mainApiKey: mainApiKey,
    resolveKey: resolveKey,
  );
  return TranscribeAudioConfig(
    modelId: override.modelId,
    apiKey: key,
    baseUrl: override.baseUrl,
    wire: override.wire,
  );
}

/// Builds the plain CLI host's live vision resolver (gh-1984 AC5/AC8): the
/// explicit `--vision-model` flag ([flagModel], with [flagBaseUrl]) is the
/// hard override — its boot config is built once by [flagConfig] (the
/// flag's own key resolution, unchanged); WITHOUT a flag the persisted
/// `models.slots.vision` serves, read LIVE from [modelsConfig] — the SAME
/// instance the host's `/models set` flow mutates, so a mid-session slot
/// edit (on a fresh install's empty fallback config included) applies
/// without a restart (review thread 6) — with the main connection in
/// scope ([mainBaseUrl]/[mainApiKey]) for the gh-184 same-host key reuse:
/// one rule with `generate_image`/`generate_video`, so the flagship
/// `/models set vision <id>` flow (no `apiKeyName`, main endpoint)
/// authenticates with the main key instead of an empty one (review
/// thread 2).
///
/// The main connection arrives as LIVE accessors (review thread 10): the
/// media generation tools ride `MediaToolServices(mainApiKey: () => ...)`
/// — `AgentCli._apiKey`, which a `/provider` switch updates — so the
/// same-host key/base match re-points with the CURRENT connection instead
/// of pinning the boot one. The accessors are read inside the returned
/// closure, at every resolution.
Future<InspectImageConfig?> Function() cliVisionSlotResolver({
  String? flagModel,
  String? flagBaseUrl,
  required ModelsConfig modelsConfig,
  required MediaKeyResolver resolveKey,
  required String Function() mainBaseUrl,
  required String Function() mainApiKey,
  required InspectImageConfig Function(String modelId, String? baseUrl)
  flagConfig,
}) {
  return () async {
    if (flagModel != null) return flagConfig(flagModel, flagBaseUrl);
    return resolveVisionSlotInspectConfig(
      modelsConfig,
      resolveKey: resolveKey,
      mainBaseUrl: mainBaseUrl(),
      mainApiKey: mainApiKey(),
    );
  };
}

/// Builds the plain CLI host's live transcription resolver — the
/// transcription twin of [cliVisionSlotResolver] (same flag override, same
/// live persisted slot, same live main-connection accessors).
Future<TranscribeAudioConfig?> Function() cliTranscriptionSlotResolver({
  String? flagModel,
  String? flagBaseUrl,
  required ModelsConfig modelsConfig,
  required MediaKeyResolver resolveKey,
  required String Function() mainBaseUrl,
  required String Function() mainApiKey,
  required TranscribeAudioConfig Function(String modelId, String? baseUrl)
  flagConfig,
}) {
  return () async {
    if (flagModel != null) return flagConfig(flagModel, flagBaseUrl);
    return resolveTranscriptionSlotConfig(
      modelsConfig,
      resolveKey: resolveKey,
      mainBaseUrl: mainBaseUrl(),
      mainApiKey: mainApiKey(),
    );
  };
}

/// The availability capability for one media GENERATION slot (GOAL #28,
/// issue #2416): present iff the slot override is set and not marked
/// unsupported (#2085) — a pure configuration check. The async endpoint
/// resolvers (`resolveImageGenerationEndpoint`/`resolveVideoGenerationEndpoint`)
/// keep resolving keys at call time; no secret is ever read for a
/// manifest decision (#2416 security model).
ToolCapability mediaGenerationSlotCapability(
  ModelsConfig? modelsConfig,
  String slotId,
) {
  final override = modelsConfig?.slots[slotId];
  if (override == null) {
    return ToolCapability.absent(
      'no $slotId slot configured — set models.slots.$slotId '
      '(/settings → Media models) or models.slots.$slotId.'
      'useMainConnection: true',
    );
  }
  if (override.unsupported) {
    return ToolCapability.absent(
      'the $slotId slot is marked unsupported — clear '
      'models.slots.$slotId.unsupported (/settings → Media models) '
      'to re-enable',
    );
  }
  return const ToolCapability.available();
}
