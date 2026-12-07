// The gh-1788 G2/G5 request-build gate: the AgentCli STATE ADAPTER half of
// the model-switch coherence check. The pure decision core lives in
// `model_switch_coherence.dart` (a standalone library — hosts reuse it
// without the CLI); this library owns the CLI-side wiring only: reading
// the live quadruple (wiring kind, keys, headers) out of the [AgentCli]
// state and turning a refusal into the terminal-visible [ErrorEvent].
// Kept out of provider_commands.dart to hold that file under the repo's
// 2800-line size gate. A facade library importing `agent_cli.dart`, so
// the extension reaches the class's public/@internal surface with no
// other change.
library;

import 'package:meta/meta.dart';

import '../agent/agent_loop.dart';
import '../event_stream.dart';
import '../exceptions.dart';
import '../model.dart';
import '../model_roles/model_roles.dart';
import '../model_roles/provider_model_binding.dart';
import '../providers/provider_common.dart' show ProviderStreamState;
import '../types.dart';

import 'agent_cli.dart';
import 'custom_providers.dart';
import 'model_switch_coherence.dart';

/// The gh-1788 G2/G5 request-build gate wiring (naming only: an unnamed
/// extension is library-private and cannot cross the partless boundary).
extension AgentCliModelCoherence on AgentCli {
  /// [catalogStreamFunction] with the G2 gate wrapped around it (see its
  /// kdoc): the live model's quadruple is judged at call time, and a mixed
  /// triple surfaces the refusal as an [ErrorEvent] INSTEAD of the request
  /// (nothing leaves the process). The roles-chain and provider-queue paths
  /// never flow through here: they assemble model+key+stream from one
  /// [ModelRef] each, coherent by construction.
  @internal
  StreamFunction gateCatalogStream(StreamFunction inner) {
    return (model, context, {cancelToken}) {
      final refusal = _requestBuildRefusal(model);
      if (refusal != null) {
        // gh-2493 AC5: the repair wording is selected by the SURFACE —
        // `fa -p` has no slash surface, so its terminal error names the
        // CLI flags / FA_PROVIDER_* env declaration instead. Interactive
        // text keeps the refusal's own slash-command repair verbatim.
        final message = headlessMode
            ? refusal.messageWithRepair(_headlessRepair(refusal, model))
            : refusal.message;
        // Terminal error stop (the pushStreamErrorEvent house contract):
        // the default StopReason.stop would classify the refused turn as a
        // clean empty completion and fire the one-shot continue nudge — a
        // second refusal cycle instead of the terminal stop (gh-1788).
        final state = ProviderStreamState(model)
          ..stopReason = StopReason.error
          ..errorMessage = message;
        final stream = AssistantMessageEventStream();
        stream.push(
          ErrorEvent(
            reason: StopReason.error,
            error: state.snapshot(finalize: true),
          ),
        );
        stream.end();
        return stream;
      }
      return inner(model, context, cancelToken: cancelToken);
    };
  }

  /// The gh-2493 headless remedy for [refusal] on [model]: a `--provider`
  /// spelling the CLI ACCEPTS — the identity's adapter kind, falling back
  /// to the session's own wiring kind when the identity does not resolve
  /// at all (the probe's `fa: unknown provider: openai` came from
  /// suggesting an unresolvable alias) — plus the model id and endpoint,
  /// and — for key mismatches — the request endpoint's own key env name
  /// when a wire-compatible catalog family owns that endpoint. Never a
  /// slash command, never a key value.
  String _headlessRepair(ModelCoherenceRefusal refusal, Model model) {
    final kind = resolveCliProviderSpec(model.provider)?.kind ?? providerKind;
    return headlessCoherenceRepair(
      providerSpelling: kind,
      modelId: model.id,
      baseUrl: model.baseUrl,
      keyMismatch: refusal.fields.contains('key'),
      keyEnvName: _endpointKeyEnvName(model.baseUrl, kind),
    );
  }

  /// The first catalog env name of the WIRE-COMPATIBLE family whose
  /// default endpoint is [baseUrl] — the key env the headless remedy
  /// names. Null when no enabled family owns the endpoint (a custom
  /// endpoint's key env is its own declaration's business — the remedy
  /// asks for the `apiKeyEnvVar` ref without guessing a name).
  String? _endpointKeyEnvName(String baseUrl, String? kind) {
    if (kind == null || baseUrl.isEmpty) return null;
    for (final candidate in enabledProviders()) {
      if (candidate.kind != kind) continue;
      if (candidate.defaultBaseUrl.isEmpty) continue;
      if (!sameEndpoint(candidate.defaultBaseUrl, baseUrl)) continue;
      return candidate.apiKeyEnvNames.firstOrNull;
    }
    return null;
  }

  /// The G2 request-build verdict for [model] under the CURRENT wiring:
  /// null = coherent, the request may be built. Conservative by design —
  /// only provable mixtures refuse (an unresolvable provider identity, a
  /// wire mismatch, a rejected binding, or a key that provably belongs to
  /// a DIFFERENT configured family while this endpoint's own family
  /// resolves a different value). Keys that match no configured family at
  /// all (session-only explicit tokens, OAuth blobs, synthetic test keys)
  /// and header-auth wiring never refuse.
  ModelCoherenceRefusal? _requestBuildRefusal(Model model) {
    final spec = resolveCliProviderSpec(model.provider);
    if (spec == null) {
      return requestCoherenceRefusal(
        RequestCoherenceInput(
          modelProviderName: model.provider,
          modelId: model.id,
          baseUrl: model.baseUrl,
          identityKind: null,
          wiringKind: providerKind,
          mismatch: (
            problem:
                'model claims provider "${model.provider}" which does not '
                'resolve to a configured provider record',
            fields: ['provider'],
          ),
          wiringKeyPresent: false,
          explicitToken: false,
          headerAuth: false,
          activeFamilyResolvesSameKey: false,
          foreignFamilyResolvesSameKey: false,
        ),
      );
    }
    final identityKind = spec.kind;
    String? bindingError;
    try {
      ProviderModelBinding.resolve(
        providerKind: identityKind,
        modelId: model.id,
        baseUrl: model.baseUrl,
        provenance: BindingProvenance.command,
      );
    } on ConfigException catch (error) {
      bindingError = error.message;
    }
    final headerAuth = model.headers?.containsKey('cookie') ?? false;
    var activeFamilyResolvesSameKey = false;
    var foreignFamilyResolvesSameKey = false;
    if (!headerAuth &&
        !explicitToken &&
        apiKey.isNotEmpty &&
        bindingError == null) {
      final activeKey = providerKeyFor(spec, model.baseUrl);
      activeFamilyResolvesSameKey = activeKey != null && activeKey == apiKey;
      if (!activeFamilyResolvesSameKey) {
        // gh-2493: the endpoint-aware active-binding verdict. The
        // legacy-alias boot (`provider: openai` over OpenRouter's default
        // URL) misses the name-keyed check above, but the endpoint's OWN
        // wire-compatible family resolves the same session key through
        // the same chain that serves the request — that key is ACTIVE,
        // not foreign. Catalog env names stay endpoint-bound: no family
        // whose default endpoint differs from model.baseUrl matches, so
        // a catalog key can never hijack a custom endpoint.
        activeFamilyResolvesSameKey = endpointFamilyResolvesKey(
          key: apiKey,
          baseUrl: model.baseUrl,
          identityKind: identityKind,
          families: [
            for (final candidate in enabledProviders())
              (
                kind: candidate.kind,
                defaultBaseUrl: candidate.defaultBaseUrl,
                key: providerKeyFor(candidate, candidate.defaultBaseUrl),
              ),
          ],
          sameEndpoint: sameEndpoint,
        );
      }
      if (!activeFamilyResolvesSameKey) {
        foreignFamilyResolvesSameKey = _foreignFamilyHoldsKey(
          apiKey,
          model.provider,
        );
      }
    }
    return requestCoherenceRefusal(
      RequestCoherenceInput(
        modelProviderName: model.provider,
        modelId: model.id,
        baseUrl: model.baseUrl,
        identityKind: identityKind,
        wiringKind: providerKind,
        bindingError: bindingError,
        wiringKeyPresent: apiKey.isNotEmpty,
        explicitToken: explicitToken,
        headerAuth: headerAuth,
        activeFamilyResolvesSameKey: activeFamilyResolvesSameKey,
        foreignFamilyResolvesSameKey: foreignFamilyResolvesSameKey,
      ),
    );
  }

  /// Whether any OTHER configured provider family (catalog env names on
  /// their default endpoints, saved entries' own key slots) resolves
  /// exactly [key] — the incident's tell that the wiring key came from a
  /// foreign family. Values only, never names: the refusal text never
  /// enumerates the machine's keys.
  bool _foreignFamilyHoldsKey(String key, String activeProviderName) {
    for (final candidate in enabledProviders()) {
      if (candidate.name == activeProviderName) continue;
      if (providerKeyFor(candidate, candidate.defaultBaseUrl) == key) {
        return true;
      }
    }
    final registry = config.customProviders;
    for (final entry in registry?.entries ?? const <CustomProviderEntry>[]) {
      if (sameProviderIdentity(
        entry.name,
        activeProviderName,
        activeCustomName,
      )) {
        continue;
      }
      final keyName = entry.keyName;
      final token = keyName == null
          ? null
          : (config.secureKeys?.available ?? false
                ? config.secureKeys?.read(keyName)
                : null);
      if (token == key) return true;
    }
    return false;
  }
}
