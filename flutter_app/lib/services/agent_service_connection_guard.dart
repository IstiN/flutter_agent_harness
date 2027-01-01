import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:fa/boot/host_connection_resolver.dart';
import 'package:fa/l10n/l10n_ext.dart' show processL10n;
import 'package:fa_ui/fa_ui.dart'
    show
        ProviderPreset,
        hostedProviderKeyName,
        hostedProviderPresets,
        providerForBaseUrl,
        providerKindForEntry;
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'relay/ext_runtime.dart';

import 'package:fa/services/provider_registry.dart';

import 'agent_service.dart';

// Part of agent_service (issue #327): the provider connection guard -
// model/auth must resolve from the SAME registry row - plus the auth
// error decoration that names the row a 401 went out with. Extracted to
// keep agent_service.dart under the 2800-line gate.

/// the adapter skips `Authorization: Bearer` when the key is empty.
bool isCodeMieProvider(String baseUrl) =>
    baseUrl.contains('/code-assistant-api/');

/// Thrown when a would-be connection assembles model and auth from
/// DIFFERENT provider rows, or rides a hosted/CodeMie endpoint with no
/// resolvable credential on this surface (issue #327). The message is
/// user-facing: it names the owning rows so the fix is obvious.
class ProviderConnectionException implements Exception {
  ProviderConnectionException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// gh-2796 E6: the structured busy rejection a relay New-session/open
/// carries while a turn runs — the shell surfaces it as a visible reason
/// (never a silent no-op, never a local-clone fall-through). Lives on the
/// connection-guard seam (exported through `agent_service.dart`) so UI
/// surfaces catch it without importing the relay file.
final class RelaySessionBusyError implements Exception {
  @override
  String toString() =>
      'a turn is running — finish or cancel it before switching sessions';
}

/// Hosted-preset display names (data table, issue #1713); unmapped
/// presets fall back to the enum name.
const Map<ProviderPreset, String> _presetDisplayNames = {
  ProviderPreset.openrouter: 'OpenRouter',
  ProviderPreset.ollamaCloud: 'Ollama Cloud',
  ProviderPreset.gemini: 'Google Gemini',
  ProviderPreset.aiin: 'AIIN',
  ProviderPreset.dial: 'DIAL',
  ProviderPreset.minimax: 'MiniMax',
};

String _presetDisplayName(ProviderPreset preset) =>
    _presetDisplayNames[preset] ?? preset.name;

/// The display name of the row serving [baseUrl]: the custom registry
/// entry, else the built-in hosted preset (name capitalized), else null.
String? connectionDisplayName(ProviderRegistry? registry, String baseUrl) {
  final provider = providerForBaseUrl(baseUrl, registry);
  if (provider == null) return null;
  return switch (provider) {
    ProviderPreset preset => _presetDisplayName(preset),
    final CustomProvider custom => custom.name,
    _ => provider.toString(),
  };
}

/// gh-2796 AC2/UT-2: the add-flow latch refusal is a REJECTED outcome —
/// it throws the connection-guard exception so no upper layer can report
/// a confirmed apply (or log `apply done`) for a settings change that was
/// dropped. [logPrefix] keeps each host's own log shape (`[Fa]` local /
/// `[fah][relay]` panel); the depth makes the latch observable (AC9).
Never throwAddFlowRefusal({required String logPrefix, required int depth}) {
  debugPrint(
    '$logPrefix reconfigure refused: a provider add flow is in progress '
    '(depth=$depth) — the active connection stays untouched until it '
    'finishes',
  );
  throw ProviderConnectionException(
    'a provider add flow is in progress — the active connection stays '
    'untouched until it finishes',
  );
}

/// Issue #327: `null` when [config] can assemble model AND auth from the
/// same provider row on this surface; otherwise a user-facing reason
/// naming the broken row(s). Pure: no I/O, safe from boot and pickers.
String? providerConnectionProblem(
  ProviderRegistry? registry,
  AgentConfig config, {
  bool extensionHost = false,
}) {
  if (AgentService.isOnDeviceKind(config.providerKind)) return null;
  // gh-2640 AC3: the placeholder boot shape is the registry's
  // NON-RUNNABLE entry — no flow may APPLY it as a connection
  // (reconfigure throws, boot restore refuses, relay refuses). It never
  // produces a request; the chat waits for a real provider.
  if (isPlaceholderConnection(config)) return noProviderConnectedMessage();
  return _modelRowMismatch(registry, config) ??
      _missingCredential(registry, config, extensionHost: extensionHost);
}

/// The model id of the placeholder boot session (main.dart's
/// `_EmptyManagerHome.placeholderConfig`): the default chat model when no
/// provider is connected. The registry marks this shape NON-RUNNABLE
/// (gh-2640 AC3) — [isPlaceholderConnection] is the marker, and every
/// send/apply/boot path refuses it before any request is built.
const String placeholderModelId = 'placeholder';

/// True when [config] is the placeholder boot shape (gh-2640): the
/// placeholder model id on a NETWORK kind with no endpoint and no key —
/// the post-onboarding / office-taskpane default chat that cannot serve
/// any request. On-device kinds (webllm/transformers_js) legitimately
/// run keyless and endpoint-less, so they are never "the placeholder".
bool isPlaceholderConnection(AgentConfig config) {
  if (AgentService.isOnDeviceKind(config.providerKind)) return false;
  return config.modelId == placeholderModelId &&
      config.baseUrl.isEmpty &&
      config.apiKey.isEmpty;
}

/// The user-facing refusal for a run with no connected provider
/// (gh-2640 AC1): localized via the process locale decision (the same
/// resolution as the widget tree), English in no-binding contexts.
String noProviderConnectedMessage() => processL10n().chatNoProviderConnected;

/// The live connection as an [AgentConfig] — the request-time shape every
/// send-path guard checks ([AgentServiceSendGuard.liveConnectionRowProblem]
/// and `AgentServiceRuns.completeOnce`): the live provider kind + the model
/// actually selected + the active endpoint/key. ONE construction so a new
/// live-config field strengthens every guard together instead of the two
/// guards drifting apart (gh-2640 rework, review digest note).
AgentConfig liveConnectionConfig(AgentService service) {
  return AgentConfig(
    providerKind: service.providerKindValue,
    modelId: service.agent.state.model.id,
    baseUrl: service.activeBaseUrlValue,
    thinkingLevel: service.agent.state.model.thinkingLevel,
    apiKey: service.activeApiKey,
  );
}

/// The registry-row half of the guard only (issue #327 review MAJOR 2):
/// boot restore DEGRADES on this half (warn + refuse the request at send
/// time), while the credential half still refuses the boot outright - a
/// keyless credential-bearing endpoint has nothing to send with.
String? modelRowMismatch(ProviderRegistry? registry, AgentConfig config) =>
    _modelRowMismatch(registry, config);

/// Fails when [config.modelId] is owned by a registry row OTHER than the
/// one serving [config.baseUrl] — the #327 fingerprint: an OpenRouter
/// model id riding a CodeMie (or any other) endpoint sends the request to
/// an endpoint/auth pair that never heard of the model.
String? _modelRowMismatch(ProviderRegistry? registry, AgentConfig config) {
  if (registry == null) return null;
  final entries = registry.providers;
  final serving = entries.where((e) => e.baseUrl == config.baseUrl);
  if (serving.any((e) => e.modelId == config.modelId)) return null;
  final owners = entries
      .where((e) => e.modelId == config.modelId && e.baseUrl != config.baseUrl)
      .toList();
  if (owners.isEmpty) return null;
  // Same-host rows are ONE provider infrastructure — path variants,
  // duplicates, self-hosted gateways (issue #327 review MAJOR 3): a model
  // id reused between them is the endpoint's own business, not a
  // mixed-row assembly. Only a DIFFERENT host owning the id stays
  // suspicious (the #327 fingerprint: an OpenRouter-format id riding a
  // CodeMie endpoint).
  final host = _hostOf(config.baseUrl);
  if (owners.every((e) => _hostOf(e.baseUrl) == host)) return null;
  final servingName =
      connectionDisplayName(registry, config.baseUrl) ?? config.baseUrl;
  final ownerNames = owners.map((e) => e.name).toSet().join("', '");
  // When the endpoint has no registry row the display name IS the url -
  // appending it again reads "url (url)" (issue #327 relay-path guard).
  final servingRef = servingName == config.baseUrl
      ? servingName
      : '$servingName (${config.baseUrl})';
  return "Model ${config.modelId} belongs to provider '$ownerNames' "
      '(${owners.first.baseUrl}), active connection is $servingRef. '
      'Pick the model from the SAME provider row as the endpoint you '
      'are connecting to.';
}

/// The host of [url] — the comparison key for "same provider
/// infrastructure". Unparseable urls compare verbatim.
String _hostOf(String url) => Uri.tryParse(url)?.host ?? url;

/// Fails when a hosted-preset or CodeMie endpoint has no key/sign-in on
/// THIS surface (per-surface partitions, issue #221 D2): an empty key on
/// those endpoints is a guaranteed 401 ("No cookie auth credentials
/// found" for CodeMie). Custom self-hosted endpoints (localhost Ollama,
/// private gateways) stay keyless-legal.
String? _missingCredential(
  ProviderRegistry? registry,
  AgentConfig config, {
  bool extensionHost = false,
}) {
  if (config.apiKey.isNotEmpty) return null;
  final baseUrl = config.baseUrl;
  if (isCodeMieProvider(baseUrl)) {
    // Issue #327 review MAJOR 1: the extension's cookie sign-in
    // deliberately saves an EMPTY key — the service worker's streaming
    // fetch attaches the shared browser jar, a bearer key never exists.
    // A keyless CodeMie row is the DESIGNED state there, not a 401.
    if (extensionHost) return null;
    final name = connectionDisplayName(registry, baseUrl) ?? 'CodeMie';
    return '$name: no sign-in on this surface — sign in here or sync the '
        'account from a surface that has it.';
  }
  for (final preset in hostedProviderPresets) {
    if (preset.baseUrl != null && preset.baseUrl == baseUrl) {
      final name = connectionDisplayName(registry, baseUrl) ?? preset.name;
      final keyName = hostedProviderKeyName(preset) ?? 'API key';
      return '$name: no API key on this surface — add $keyName here or '
          'sync it from a surface that has it.';
    }
  }
  return null;
}

/// Wraps [inner] so HTTP auth failures (401/403, key/cookie/credentials
/// wording) carry a `'[<entry>] '` prefix naming the provider row the
/// request went out with. [label] resolving to null (no known row)
/// leaves every event untouched. Pure stream plumbing — visible for the
/// issue #327 decoration tests.
StreamFunction decorateAuthErrors(
  StreamFunction inner,
  String? Function() label,
) {
  final authFailure = RegExp(
    r'^40[13]:|^[45]\d\d:?.*(unauthorized|api key|credentials|sign in)',
    caseSensitive: false,
  );
  return (model, context, {cancelToken}) {
    final owner = label();
    final stream = inner(model, context, cancelToken: cancelToken);
    if (owner == null || owner.isEmpty) return stream;
    final controller = AssistantMessageEventStream();
    Future<void> pump() async {
      try {
        await for (final event in stream) {
          var outgoing = event;
          if (event is ErrorEvent) {
            final text = event.error.errorMessage ?? '';
            if (authFailure.hasMatch(text.trim())) {
              final patched = event.error.copyWith(
                errorMessage: '[$owner] $text',
              );
              outgoing = ErrorEvent(reason: event.reason, error: patched);
            }
          }
          controller.push(outgoing);
        }
      } on Object catch (error) {
        controller.push(
          ErrorEvent(
            reason: StopReason.error,
            error: AssistantMessage(
              content: const [],
              api: model.api,
              provider: model.provider,
              model: model.id,
              usage: Usage.zero,
              stopReason: StopReason.error,
              errorMessage: '[internal] $error',
              timestamp: DateTime.now(),
            ),
          ),
        );
      }
      controller.end();
    }

    unawaited(pump());
    return controller;
  };
}

/// Send-path guard members: same library, extension keeps the
/// unqualified call sites inside [AgentService] untouched.
extension AgentServiceSendGuard on AgentService {
  /// Issue #327 review MAJOR 2: a boot-restored connection never runs
  /// [reconfigure], so the registry-row half of the guard runs here — at
  /// request time. The session boots (transcript visible), but a request
  /// on mismatched rows is refused with the row-naming message instead of
  /// 401-ing through the wrong provider. (The credential half stays in
  /// reconfigure/boot: the service cannot see surface-stored keys to
  /// re-check them per request.)
  String? liveConnectionRowProblem() {
    final registry = bootProviderRegistry;
    if (AgentService.isOnDeviceKind(providerKindValue)) return null;
    final config = liveConnectionConfig(this);
    // Issue #633 AC2: the live trajectory shows a send dispatched with
    // model: "" — an unresolved model must fail fast BY NAME before any
    if (config.modelId.isEmpty) {
      return 'no model selected — pick a model from a provider row '
          'before sending';
    }
    // gh-2640 AC1: the placeholder boot shape (pre-sign-in web/office
    // default) must never produce a network request — the turn stops here
    // with the localized "no provider connected" message instead of
    // shipping a doomed request that dumps provider HTML into the chat.
    if (isPlaceholderConnection(config)) return noProviderConnectedMessage();
    // Issue #327 review MAJOR 2: the registry-row half at request time.
    // Issue #633 AC2: the credential half joins it — a hosted preset or
    // CodeMie endpoint without a key on THIS surface is a guaranteed 401,
    // so the request is refused here with the row-naming message.
    return _modelRowMismatch(registry, config) ??
        _missingCredential(registry, config, extensionHost: isExtensionHost());
  }
}

/// Provider→live-model linkage (issue #2156 P1): the office add-in host
/// boots a placeholder session; a provider added to the registry (or its
/// key, minted by a sign-in) after boot never reached the live chat — the
/// registry mutated, the chat stayed dead, and the first turn died on a
/// raw upstream error.
extension ProviderLinkage on AgentService {
  /// Applies an unambiguous usable provider to a live chat still running
  /// the placeholder boot config. Runs on every registry notify and once
  /// at boot ([AgentService._withEnv]): a keyed registry row + placeholder
  /// live model → the chat reconfigures onto it (the goal's
  /// explicit-but-automatic-when-unambiguous rule). A chosen connection is
  /// never hijacked; several usable rows stay a picker decision; the
  /// add-flow latch defers mid-flow notifies (the flow's own
  /// `fromProviderAddFlow` reconfigure applies the provider); a streaming
  /// turn is never interrupted — the next notify picks the change up.
  Future<void> applyLinkedProvider() async {
    final registry = bootProviderRegistry;
    if (registry == null ||
        disposed ||
        !_isPlaceholderConnection ||
        isStreaming ||
        reconfigureRefusedByAddFlow(false) ||
        providerLinkageBusy) {
      return;
    }
    final usable = _usableLinkedProviders(registry);
    if (usable.length != 1) {
      _logAmbiguousLinkage(usable.length);
      return;
    }
    await _linkProvider(registry, usable.single);
  }

  /// Whether the live connection is still the placeholder boot config —
  /// the only state the linkage may replace (a chosen connection is never
  /// hijacked; on-device engines serve fine without a baseUrl).
  bool get _isPlaceholderConnection {
    final config = this.config;
    if (config == null) return false;
    // The shared non-runnable marker (gh-2640 AC3) — the kind check rides
    // on the service's live provider kind, not the restored config's.
    return isPlaceholderConnection(
      AgentConfig(
        providerKind: providerKindValue,
        modelId: config.modelId,
        baseUrl: config.baseUrl,
        apiKey: config.apiKey,
      ),
    );
  }

  /// Registry providers that can serve the chat on this surface: a real
  /// model id and a remembered key (keyless-by-design entries stay a
  /// picker decision — the goal's rule is registry + key on THIS surface).
  List<CustomProvider> _usableLinkedProviders(ProviderRegistry registry) => [
    for (final provider in registry.providers)
      if (provider.modelId.isNotEmpty &&
          (registry.keyFor(provider.id) ?? '').isNotEmpty)
        provider,
  ];

  /// The multi-provider outcome: never guess (the auto-select alternative
  /// was retracted on the goal) — point at the picker so the state is
  /// visible, not silent.
  void _logAmbiguousLinkage(int count) {
    if (count > 1) {
      debugPrint(
        '[Fa] provider linkage: $count providers carry keys on '
        'this surface — pick one under Settings → Default chat model',
      );
    }
  }

  /// Reconfigures the chat onto [provider]; a refusal (the connection
  /// guards) is logged, never crashes the registry notify, and clears the
  /// busy flag so a later valid notify still applies.
  Future<void> _linkProvider(
    ProviderRegistry registry,
    CustomProvider provider,
  ) async {
    final linked = AgentConfig(
      providerKind: providerKindForEntry(provider.kind, provider.baseUrl),
      modelId: provider.modelId,
      baseUrl: provider.baseUrl,
      apiKey: registry.keyFor(provider.id) ?? '',
    );
    providerLinkageBusy = true;
    try {
      await reconfigure(linked);
      debugPrint(
        '[Fa] provider linkage: ${provider.name} is now the live chat model',
      );
    } on Object catch (error) {
      debugPrint('[Fa] provider linkage refused: $error');
    } finally {
      providerLinkageBusy = false;
    }
  }
}

/// The host-session quota marker (gh-2391): `[[host-quota:<url>]]` — the
/// chat renders it as the out-of-allowance card with an optional link.
/// The URL inside the marker ALWAYS comes from the profile's `quota.url`
/// (the decorator builds it); a response body can never inject one (E11).
const hostQuotaMarkerPrefix = '[[host-quota:';

/// The quota notice suffix when the profile declares no link.
const hostQuotaMarkerNoLink = '[[host-quota:]]';

/// Builds the marker for a validated profile [HostQuotaConfig].
String hostQuotaMarker(HostQuotaConfig? quota) {
  final url = quota?.url;
  if (url == null) return hostQuotaMarkerNoLink;
  return '$hostQuotaMarkerPrefix$url]]';
}

/// The host-session stream decorator (gh-2391): wraps the auth-decorated
/// provider stream for requests that ride the host entry.
///
/// - A response matching the profile's `quota` shape (status + error code)
///   ends the run with the TERMINAL notice marker — one notice, optional
///   profile link, no retry, no fallback. Any other status keeps the
///   normal failure path (the bounded retry policy upstream).
/// - A 401/403 triggers exactly ONE silent bridge re-resolution (the host
///   page may have rotated the scoped key); a fresh key retries the
///   request transparently. A persistent failure surfaces the host
///   sign-in card (`[[auth-expired:host]]`) — never a manual key dialog.
StreamFunction decorateHostSession(
  StreamFunction inner,
  AgentConfig config, {
  StreamFunction Function(String apiKey)? rebuildWithKey,
}) {
  return (model, context, {cancelToken}) {
    final controller = AssistantMessageEventStream();
    var reResolved = false;
    var attempt = inner;
    Future<void> pump() async {
      try {
        await for (final event in attempt(
          model,
          context,
          cancelToken: cancelToken,
        )) {
          if (event is ErrorEvent) {
            final text = event.error.errorMessage ?? '';
            final status = _leadingStatus(text);
            // Quota: terminal notice, never a retry.
            if (_matchesHostQuota(status, text, event.error.rateLimit)) {
              controller.push(
                ErrorEvent(
                  reason: event.reason,
                  error: event.error.copyWith(
                    errorMessage: hostQuotaMarker(
                      HostSessionHandle.instance.state?.connection.quota,
                    ),
                  ),
                ),
              );
              break;
            }
            // Auth: one silent bridge re-read, then a transparent retry.
            if (_isAuthStatus(status) &&
                HostSessionHandle.instance.serves(config.baseUrl) &&
                !reResolved) {
              reResolved = true;
              if (HostSessionHandle.instance.reResolveKey()) {
                final fresh = HostSessionHandle.instance.state!.bridgedKey;
                attempt = rebuildWithKey?.call(fresh) ?? attempt;
                await pump();
                return;
              }
              controller.push(
                ErrorEvent(
                  reason: event.reason,
                  error: event.error.copyWith(
                    errorMessage: '${authExpiredMarkerPrefix}host]]',
                  ),
                ),
              );
              break;
            }
          }
          controller.push(event);
        }
      } on Object catch (error) {
        controller.push(
          ErrorEvent(
            reason: StopReason.error,
            error: AssistantMessage(
              content: const [],
              api: model.api,
              provider: model.provider,
              model: model.id,
              usage: Usage.zero,
              stopReason: StopReason.error,
              errorMessage: '[internal] $error',
              timestamp: DateTime.now(),
            ),
          ),
        );
      }
      controller.end();
    }

    unawaited(pump());
    return controller;
  };
}

/// The leading `NNN:` status of a formatted provider error, if any.
int? _leadingStatus(String text) {
  final match = RegExp(r'^(\d{3}):').firstMatch(text.trim());
  if (match == null) return null;
  return int.tryParse(match.group(1)!);
}

/// Whether the failure matches the profile's quota shape: the declared
/// status AND the declared error code. The live `openai-completions`
/// path never carries the raw body in [text] — `_validateStreamResponse`
/// re-renders a 429 through the structured [RateLimitInfo] (`429: plan
/// limit reached …`), so the code is matched against the structure first
/// (`errorType`, `rawBody`) with the rendered text as the fallback for
/// providers that keep the payload inline. No profile quota declared →
/// never matches.
bool _matchesHostQuota(int? status, String text, Object? rateLimit) {
  final quota = HostSessionHandle.instance.state?.connection.quota;
  if (quota == null || status != quota.status) return false;
  final String? errorType;
  final String? rawBody;
  if (rateLimit is RateLimitInfo) {
    errorType = rateLimit.errorType;
    rawBody = rateLimit.rawBody;
  } else {
    errorType = null;
    rawBody = null;
  }
  return errorType == quota.errorCode ||
      (rawBody?.contains(quota.errorCode) ?? false) ||
      text.contains(quota.errorCode);
}

/// 401/403 — the host-entry auth failures worth one re-resolve.
bool _isAuthStatus(int? status) => status == 401 || status == 403;
