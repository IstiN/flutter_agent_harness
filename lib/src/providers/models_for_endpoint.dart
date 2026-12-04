/// One shared "which models does this endpoint serve" dispatch for every
/// model picker (CLI settings flows, the app's chat/media/agent model
/// pages). Each wire dialect is its own class — add a new provider by
/// implementing [ModelListDialect] and registering it in
/// [modelListDialects], never by adding a branch here.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import '../session/uuid.dart';
import 'aiin_auth.dart' show isAiinBaseUrl;
import 'chatgpt_codex_models.dart';
import 'chatgpt_oauth.dart';
import 'codemie_sso.dart';
import 'codex_transport.dart';
import 'copilot_oauth.dart';
import 'dial.dart';
import 'models_endpoint.dart';
import 'provider_common.dart'
    show effectiveProviderConnectTimeout, providerTimeoutsOverride;
import 'remote_catalog.dart';

typedef ModelsEndpointInfoIntListBoolIntQuint = (
  ModelsEndpointInfo,
  int,
  List<(String, String)>,
  bool,
  int,
);
typedef CopilotFilterVerdict = (String?, bool);
typedef StringStringPair = (String, String);

/// The [fetchModelsForEndpoint] `provider` hints the dialects match on.
/// Connect flows persist these on registry entries (`CustomProvider.kind`)
/// so identity survives URL edits; [modelsDispatchHintFor]-style URL
/// mappers return the same values.
const String chatgptCodexDispatchHint = 'chatgpt-codex';
const String copilotDispatchHint = 'copilot';
const String dialDispatchHint = 'dial';

/// One provider's "how to list models" implementation. Each dialect
/// encapsulates its own detection (does this endpoint belong to me?) and
/// its own fetch (what URL, what auth, what shape the response has, how
/// to normalise ids). Pickers never see the internals — they just call
/// [fetchModelsForEndpoint] which delegates.
///
/// The [ModelListDialect.fetch] `onBundledFallback` parameter is optional
/// for dialects without a bundled offline catalog: keep it in the
/// override's signature and simply ignore it — only dialects that answer
/// from a bundled catalog when the live fetch fails ever invoke it.
/// (Adding the parameter is a breaking change for out-of-tree
/// implementers; called out in CHANGELOG.md.)
abstract final class ModelListDialect {
  /// Whether this dialect handles [baseUrl] (optionally with the
  /// provider's hint from the caller).
  bool matches(String baseUrl, String? provider);

  /// Fetches the model list. Implementations must answer an empty
  /// [ModelsEndpointInfo] on any error — the manual-entry fallback in
  /// the pickers depends on it. A dialect that answers from a bundled
  /// catalog because the live fetch failed (the Codex catalog today)
  /// invokes [onBundledFallback] so pickers can surface the provenance.
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  });

  /// Fetches the model list WITH the empty-answer diagnostic (gh-1990):
  /// the same answer as [fetch], carrying WHY it is empty when it is.
  /// The default wraps [fetch] with no diagnostic; dialects with named
  /// failure branches override it. [fetchModelsForEndpointReport]
  /// dispatches here. [project] is the CodeMie project credential context
  /// (gh-2597, `x-codemie-project`): only dialects that scope their list
  /// by an entry project read it — the default ignores it (and dialects
  /// overriding [fetchReport] without the parameter are untouched; the
  /// dispatch passes it only here, never through [fetch], so the
  /// [fetch] contract stays implementer-stable).
  Future<ModelsFetchReport> fetchReport(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
    String? project,
  }) async => ModelsFetchReport(
    info: await fetch(
      baseUrl,
      apiKey,
      client: client,
      onBundledFallback: onBundledFallback,
    ),
  );
}

/// The registered dialects, in precedence order. First match wins.
/// Adding a new provider = one new class + one entry here.
final List<ModelListDialect> modelListDialects = [
  _CodeMieDialect(),
  _DialDialect(),
  _CodexDialect(),
  _CopilotDialect(),
  _GoogleDialect(),
  _OpenAiCompatibleDialect(), // default — must stay last
];

/// Fetches the model list of [baseUrl], picking the wire dialect by
/// registration order. Any failure answers an empty info — callers always
/// keep their manual-entry fallback. When a dialect answers from its
/// bundled catalog instead of the live endpoint ([onBundledFallback]), the
/// picker can surface the provenance (the bundled-catalog note).
Future<ModelsEndpointInfo> fetchModelsForEndpoint(
  String baseUrl, {
  required String apiKey,
  String? provider,
  String? project,
  http.Client? client,
  void Function()? onBundledFallback,
}) async {
  final report = await fetchModelsForEndpointReport(
    baseUrl,
    apiKey: apiKey,
    provider: provider,
    project: project,
    client: client,
    onBundledFallback: onBundledFallback,
  );
  return report.info;
}

/// Why a `/models` fetch answered empty — the named failure branch
/// (gh-1990): no picker may show a bare empty list again, every
/// silent-empty exit (token exchange / HTTP / tier routing / filter)
/// carries its reason.
@immutable
final class ModelsFetchDiagnostic {
  /// Creates the diagnostic; [stage] and [message] are the contract, the
  /// rest is best-effort structure for programmatic surfacing.
  const ModelsFetchDiagnostic({
    required this.stage,
    required this.message,
    this.path,
    this.httpStatus,
    this.timedOut = false,
    this.pathFailed = true,
    this.fetchedCount = 0,
    this.filteredCount = 0,
    this.hint,
  });

  /// The stage that produced this: the token exchange, the `/models`
  /// HTTP call, or the picker filter ([stageExchange], [stageModels],
  /// [stageFilter]). When BOTH credential paths failed, the dual-path
  /// combined diagnostic joins the two stage names with [stageDualJoiner]
  /// (e.g. `exchange+models`) — [stages] splits it back apart for
  /// programmatic consumers that match on the constants.
  final String stage;

  /// The exchange stage — `copilot_internal/v2/token` failed.
  static const stageExchange = 'exchange';

  /// The models stage — the `/models` HTTP call failed or answered empty.
  static const stageModels = 'models';

  /// The filter stage — `/models` answered, the picker filter dropped
  /// every entry.
  static const stageFilter = 'filter';

  /// The joiner of a dual-path combined [stage] (`exchange+models`) —
  /// the documented extension of the stage vocabulary for the
  /// both-credential-paths-failed diagnostic.
  static const stageDualJoiner = '+';

  /// Which credential path produced this: the exchanged-token path or
  /// the raw-PAT path (the dual-path provenance, gh-1606).
  final String? path;

  /// The exchanged-token path (the default credential route).
  static const pathExchange = 'exchange';

  /// The raw-PAT path (fine-grained PATs, the gh-1606 PAT mode).
  static const pathPatDirect = 'pat-direct';

  /// The one-line user-facing reason.
  final String message;

  /// The HTTP status when a request failed with one.
  final int? httpStatus;

  /// Whether the failure was the watchdog firing instead of an answer.
  final bool timedOut;

  /// Whether THIS path failed (exchange throw, non-200, timeout,
  /// transport) — as opposed to answering and the filter dropping the
  /// entries. The dual-path fallback retries only failed paths.
  final bool pathFailed;

  /// Entries the payload carried (the filter stage).
  final int fetchedCount;

  /// Entries the picker filter dropped (the filter stage).
  final int filteredCount;

  /// Optional remediation hint (tier host, PAT remedies, seat check).
  final String? hint;

  /// The individual stages of [stage] — one entry unless the dual-path
  /// combined diagnostic named both failing credential paths (then two,
  /// e.g. `[stageExchange, stageModels]`). Splitting on the documented
  /// [stageDualJoiner] keeps the combined form matchable for consumers.
  List<String> get stages => stage.split(stageDualJoiner);

  @override
  String toString() => message;
}

/// A `/models` fetch answer plus its provenance (gh-1990): the parsed
/// [ModelsEndpointInfo], the empty-answer [diagnostic], an optional
/// human-facing [note] (path fallback, partial filtering), and the
/// per-model filter drops.
///
/// The diagnostic contract is SCOPED (gh-1990 review round 2): dialects
/// that override [ModelListDialect.fetchReport] with named failure
/// branches (today the Copilot dialect) attach a diagnostic on every
/// empty answer; the DEFAULT keeps the legacy diagnostic-less shape
/// (null even when empty). A consumer must not assume
/// `diagnostic != null ⇔ isEmpty`.
@immutable
final class ModelsFetchReport {
  /// Creates the report. Dialects that override
  /// [ModelListDialect.fetchReport] with named failure branches (today
  /// the Copilot dialect) attach a [diagnostic] on every empty answer;
  /// the default keeps the legacy diagnostic-less shape (null even when
  /// empty) — an empty answer names its reason only where a dialect
  /// names it.
  const ModelsFetchReport({
    required this.info,
    this.diagnostic,
    this.note,
    this.droppedModels = const <(String, String)>[],
  });

  /// The parsed model list (ids, context windows, output caps).
  final ModelsEndpointInfo info;

  /// Why the answer is empty — set by dialects that name their failure
  /// branches (the Copilot dialect today); the default `fetchReport`
  /// answers null even when [isEmpty].
  final ModelsFetchDiagnostic? diagnostic;

  /// Optional provenance note even on success: the dual-path fallback
  /// note (which credential path answered), a partial-filter summary.
  final String? note;

  /// Per-model filter drops as (model id, drop reason) — populated even
  /// when some models were listed (AC2 transparency).
  final List<(String, String)> droppedModels;

  /// Whether the fetch answered no models.
  bool get isEmpty {
    final (modelIds, _, _, _) = info;
    return modelIds.isEmpty;
  }

  /// The one-line user-facing reason for an empty answer, with the
  /// remediation hint appended when present.
  String get reasonText {
    final d = diagnostic;
    if (d == null) return '';
    return d.hint == null ? d.message : '${d.message} — ${d.hint}';
  }

  /// The user-facing reason across BOTH answer kinds (gh-1990 review —
  /// the single formatting rule, no hand-rolled `message — hint` joins
  /// at the call sites): the diagnostic's [reasonText] when the fetch
  /// named a failed branch, else the provenance [note] (fallback path,
  /// partial filter). Null when neither is present — in particular for
  /// the default `fetchReport`'s legacy diagnostic-less empty answers
  /// (the non-Copilot dialects), which carry neither.
  String? get userFacingReason => diagnostic == null ? note : reasonText;
}

/// Fetches the model list of [baseUrl] WITH the empty-answer diagnostic
/// (gh-1990): the same dispatch as [fetchModelsForEndpoint], but the
/// answer carries WHY it is empty — the failed stage (token exchange /
/// HTTP / filter), the HTTP status, the timeout flag, the per-model
/// filter drops, and any remediation hint. [project] (gh-2597) is the
/// saved entry's CodeMie project: the CodeMie dialect rides it as
/// `x-codemie-project` so the list is scoped (and billed) to the project
/// the entry recorded, never the user's default one (issue #1941).
Future<ModelsFetchReport> fetchModelsForEndpointReport(
  String baseUrl, {
  required String apiKey,
  String? provider,
  String? project,
  http.Client? client,
  void Function()? onBundledFallback,
}) async {
  final effectiveClient = client ?? _dispatchHttpClientForTesting;
  for (final dialect in modelListDialects) {
    if (dialect.matches(baseUrl, provider)) {
      return dialect.fetchReport(
        baseUrl,
        apiKey,
        client: effectiveClient,
        onBundledFallback: onBundledFallback,
        project: project,
      );
    }
  }
  return ModelsFetchReport(
    info: (
      const <String>[],
      const <String, int>{},
      const <String, int>{},
      const <String, List<String>>{},
    ),
    diagnostic: ModelsFetchDiagnostic(
      stage: ModelsFetchDiagnostic.stageModels,
      message: 'no model-list dialect handles this endpoint',
    ),
  );
}

http.Client? _dispatchHttpClientForTesting;

/// The empty [ModelsEndpointInfo] — the dialect contract's any-error
/// answer (ids, windows, caps, modalities all empty).
ModelsEndpointInfo _emptyInfo() => (
  const <String>[],
  const <String, int>{},
  const <String, int>{},
  const <String, List<String>>{},
);

/// Test seam — routes every dialect's HTTP through [client] so widget
/// tests can pump the production dispatch path (no [ModelsEndpointFetcher]
/// override, real routing) without network. Null restores the per-dialect
/// default. Not part of the public API.
@visibleForTesting
void setModelsDispatchClientForTesting(http.Client? client) {
  _dispatchHttpClientForTesting = client;
}

// ── CodeMie (LiteLLM-shaped /llm_models over a cookie/token) ───────────

/// Whether [credential] is JWT-shaped (`header.payload.signature`, three
/// non-empty dot segments) — the CodeMie auth-method marker E5 names the
/// remediation from: a JWT-shaped credential rides the JWT flow, a cookie
/// string the SO flow. Cookies can contain dots in values, so this is a
/// BEST-EFFORT shape heuristic, not the entry's auth-method marker: a
/// cookie value that happens to carry exactly two dots with non-empty
/// segments around them is classified JWT-shaped and gets the
/// "re-run the JWT flow" hint even though the entry is an SSO cookie
/// entry. The marker itself is not carried to the dispatch (the CLI's
/// `codemie_provider_commands.dart` records it); threading it through
/// `fetchModelsForEndpoint(Report)` and falling back to this shape only
/// when unknown is the follow-up refinement. The 401/403 status — which
/// actually gates the remediation — is independent of this guess.
bool _looksLikeJwtCredential(String credential) {
  final segments = credential.split('.');
  return segments.length == 3 &&
      segments.every((segment) => segment.isNotEmpty);
}

final class _CodeMieDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) =>
      baseUrl.contains('/code-assistant-api/');

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async => (await fetchReport(baseUrl, apiKey, client: client)).info;

  /// The named failure branches (gh-2597): 401/403 → `auth` with the
  /// flow-specific remediation hint (SO vs JWT by the credential shape),
  /// any other non-2xx → `http(<status>)`, an unparseable 200 names the
  /// branch instead of leaking a FormatException, timeout/transport name
  /// themselves — and a listed answer carries the `models: N` provenance
  /// note the pickers compose their source note from. The [fetch]
  /// contract is unchanged: every failed branch still answers an empty
  /// info (the manual-entry fallback depends on it).
  @override
  Future<ModelsFetchReport> fetchReport(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
    String? project,
  }) async {
    try {
      final ids = await fetchCodeMieModels(
        baseUrl,
        apiKey,
        project: project,
        client: client,
      );
      if (ids.isEmpty) {
        return ModelsFetchReport(
          info: _emptyInfo(),
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            pathFailed: false,
            message: 'no models in the /llm_models answer (HTTP 200)',
          ),
        );
      }
      return ModelsFetchReport(
        info: (
          ids,
          const <String, int>{},
          const <String, int>{},
          const <String, List<String>>{},
        ),
        note: 'models: ${ids.length}',
      );
    } on CodeMieModelsAuthException catch (error) {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          httpStatus: error.statusCode,
          message: 'auth: /llm_models answered HTTP ${error.statusCode}',
          hint: _looksLikeJwtCredential(apiKey)
              ? 'the CodeMie JWT expired — re-run the JWT flow '
                    '(/provider codemie jwt)'
              : 'the CodeMie session cookie expired — re-run SSO',
        ),
      );
    } on CodeMieModelsHttpException catch (error) {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          httpStatus: error.statusCode,
          message:
              'http(${error.statusCode}): /llm_models answered HTTP '
              '${error.statusCode}',
        ),
      );
    } on TimeoutException {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          timedOut: true,
          message: '/llm_models timed out after 30s',
        ),
      );
    } on FormatException catch (error) {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          message: 'unparseable /llm_models payload (HTTP 200): $error',
        ),
      );
    } on Object catch (error) {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          message: '/llm_models request failed: $error',
        ),
      );
    }
  }
}

// ── DIAL (deployments endpoint) ─────────────────────────────────────────

final class _DialDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) =>
      provider == dialDispatchHint;

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async {
    try {
      final (ids, _, windows, maxTokens) = await fetchDialModelsInfo(
        baseUrl,
        apiKey,
        client: client,
      );
      return (ids, windows, maxTokens, const <String, List<String>>{});
    } on Object {
      return _emptyInfo();
    }
  }
}

// ── ChatGPT Codex (GET /models over the ChatGPT backend) ────────────────

final class _CodexDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) {
    // Identity first — a codex entry stays on the codex wire even when
    // its baseUrl was edited (proxy, path prefix).
    if (provider == chatgptCodexDispatchHint || provider == 'chatgpt') {
      return true;
    }
    return isChatGptCodexEndpoint(baseUrl);
  }

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async {
    final codexClient = client ?? http.Client();
    final ownsClient = client == null;
    try {
      final uri = Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models');
      final response = await codexClient
          .get(uri, headers: _headers(apiKey))
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        onBundledFallback?.call();
        return _bundled();
      }
      final ids = _idsFrom(response.body);
      if (ids.isEmpty) {
        onBundledFallback?.call();
        return _bundled();
      }
      return (
        ids,
        _knownLimits(ids, chatGptCodexContextWindows),
        _knownLimits(ids, chatGptCodexMaxTokens),
        const <String, List<String>>{},
      );
    } on Object {
      onBundledFallback?.call();
      return _bundled();
    } finally {
      if (ownsClient) codexClient.close();
    }
  }

  /// The bundled catalog (regenerated from codex-rs/models-manager/
  /// models.json via scripts/sync_codex_models.dart) — the never-empty
  /// fallback the pickers rely on.
  ModelsEndpointInfo _bundled() => (
    chatGptCodexModels,
    Map<String, int>.from(chatGptCodexContextWindows),
    Map<String, int>.from(chatGptCodexMaxTokens),
    const <String, List<String>>{},
  );

  /// Codex backend headers: [apiKey] for chatgpt accounts is the encoded
  /// OAuth blob when it decodes, else a raw bearer token.
  Map<String, String> _headers(String apiKey) {
    var accessToken = apiKey;
    String? accountId;
    try {
      final credentials = ChatGptOAuthCredentials.decode(apiKey);
      accessToken = credentials.accessToken;
      accountId = credentials.accountId;
    } on Object {
      // Raw bearer token — sent as-is.
    }
    return {
      'accept': 'application/json',
      ...codexRequestHeaders(
        accessToken: accessToken,
        accountId: accountId,
        sessionId: uuidv7(),
        threadId: uuidv7(),
      ),
    };
  }

  /// Ids from a `{"data": [{"id": ...}]}` payload, tolerating a top-level
  /// list; non-empty string ids only, sorted.
  List<String> _idsFrom(String body) {
    final decoded = jsonDecode(body);
    final entries = decoded is Map ? decoded['data'] : decoded;
    if (entries is! List) return const [];
    final ids = <String>[
      for (final entry in entries)
        if (entry case {'id': final String id} when id.isNotEmpty) id,
    ];
    ids.sort();
    return ids;
  }

  /// The bundled limits for the live ids the catalog knows.
  Map<String, int> _knownLimits(List<String> ids, Map<String, int> bundled) => {
    for (final id in ids) id: ?bundled[id],
  };
}

// ── Google (Gemini generateContent API) ─────────────────────────────────

final class _GoogleDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) =>
      baseUrl.contains('generativelanguage.googleapis.com');

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async {
    // x-goog-api-key header (NOT Bearer); response is
    // {"models": [{"name": "models/gemini-…"}]} — strip the prefix.
    final gClient = client ?? http.Client();
    final gOwnsClient = client == null;
    try {
      final uri = Uri.parse('${baseUrl.replaceAll(RegExp(r'/+$'), '')}/models');
      final response = await gClient
          .get(
            uri,
            headers: {
              'Accept': 'application/json',
              if (apiKey.isNotEmpty) 'x-goog-api-key': apiKey,
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        return _emptyInfo();
      }
      final (ids, windows, maxTokens, modalities) = parseModelsResponse(
        response.body,
      );
      final stripped = [for (final id in ids) id.replaceFirst('models/', '')];
      final strippedWindows = {
        for (final entry in windows.entries)
          entry.key.replaceFirst('models/', ''): entry.value,
      };
      final strippedMaxTokens = {
        for (final entry in maxTokens.entries)
          entry.key.replaceFirst('models/', ''): entry.value,
      };
      final strippedModalities = {
        for (final entry in modalities.entries)
          entry.key.replaceFirst('models/', ''): entry.value,
      };
      return (stripped, strippedWindows, strippedMaxTokens, strippedModalities);
    } on Object {
      return _emptyInfo();
    } finally {
      if (gOwnsClient) gClient.close();
    }
  }
}

// ── GitHub Copilot (token exchange + Bearer /models) ───────────────────

/// The /models GET watchdog (gh-1990): 15 s by default — a model picker
/// must never hang the flow — tightened by the ops/test fetch-read
/// override ([providerTimeoutsOverride], the documented "model lists"
/// scope of FA_PROVIDER_TIMEOUT_SECONDS).
Duration get _copilotModelsFetchTimeout =>
    providerTimeoutsOverride?.fetchRead ?? const Duration(seconds: 15);

final _copilotTrailingSlashes = RegExp(r'/+$');

final class _CopilotDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) =>
      provider == copilotDispatchHint || isCopilotBaseUrl(baseUrl);

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async => (await fetchReport(baseUrl, apiKey, client: client)).info;

  @override
  Future<ModelsFetchReport> fetchReport(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
    String? project,
  }) async {
    // project is the CodeMie entry scoping (gh-2597) — the Copilot wire
    // has no project credential context; the parameter exists so the
    // override keeps accepting the full dispatch contract.
    final gClient = client ?? http.Client();
    final gOwnsClient = client == null;
    try {
      return await _fetchWithDualPath(baseUrl, apiKey, gClient);
    } finally {
      if (gOwnsClient) gClient.close();
    }
  }

  /// One credential path with the other as the fallback (gh-1990 AC3):
  /// PAT-shaped keys try PAT-direct first (the exchange is known-dead for
  /// them), everything else tries the exchange first. A FAILED primary
  /// path gets exactly one attempt on the other path before the combined
  /// reason is reported; an OAuth token never retries as a direct PAT
  /// Bearer, and a fine-grained PAT never retries into the exchange
  /// (GitHub 404s every PAT exchange by design — see
  /// [fetchCopilotApiToken]).
  Future<ModelsFetchReport> _fetchWithDualPath(
    String baseUrl,
    String apiKey,
    http.Client client,
  ) async {
    final configuredBase = baseUrl.replaceAll(_copilotTrailingSlashes, '');
    final patDirectFirst = isFineGrainedGitHubPat(apiKey);
    Future<ModelsFetchReport> runPath({required bool patDirect}) => patDirect
        ? _fetchModelsDirectPat(configuredBase, apiKey, client)
        : _fetchModelsViaExchange(configuredBase, apiKey, client);

    final primary = await runPath(patDirect: patDirectFirst);
    if (!(primary.diagnostic?.pathFailed ?? false)) return primary;

    // The primary credential route is dead — the other path gets one
    // attempt when the key could plausibly work on it.
    final canFallback = !patDirectFirst && !isOAuthShapedGitHubToken(apiKey);
    if (!canFallback) return primary;

    final secondary = await _fetchModelsDirectPat(
      configuredBase,
      apiKey,
      client,
    );
    if (secondary.diagnostic == null) {
      // The fallback path LISTED models — the rescue landed, and the
      // provenance note says which path answered (AC3).
      final failedReason = primary.diagnostic!.message;
      return ModelsFetchReport(
        info: secondary.info,
        note:
            'models via the pat-direct fallback (the exchange path '
            'failed: $failedReason)',
        droppedModels: secondary.droppedModels,
      );
    }
    // Both paths came up empty — one combined reason (AC3), never a bare
    // empty list: the primary's failure and the fallback's answer both
    // name themselves.
    final a = primary.diagnostic!;
    final b = secondary.diagnostic!;
    return ModelsFetchReport(
      info: secondary.info,
      diagnostic: ModelsFetchDiagnostic(
        stage: '${a.stage}+${b.stage}',
        path: a.path,
        httpStatus: a.httpStatus ?? b.httpStatus,
        timedOut: a.timedOut || b.timedOut,
        message:
            '${a.path} path: ${a.message}; '
            '${b.path} path: ${b.message}',
        hint: a.hint ?? b.hint,
      ),
    );
  }

  /// The exchange path: the GitHub key is worthless to the Copilot API
  /// itself — exchange it for the short-lived Copilot token first
  /// (docs/goals/copilot_provider.md, /models section), then follow the token's
  /// proxy-ep host with the configured tier host as the fallback.
  Future<ModelsFetchReport> _fetchModelsViaExchange(
    String configuredBase,
    String apiKey,
    http.Client client,
  ) async {
    final CopilotApiToken apiToken;
    try {
      apiToken = await fetchCopilotApiToken(
        githubToken: apiKey,
        client: client,
      );
    } on CopilotAuthException catch (error) {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageExchange,
          path: ModelsFetchDiagnostic.pathExchange,
          httpStatus: error.statusCode,
          message: 'token exchange failed: ${error.message}',
          hint: _exchangeFailureHint(apiKey),
        ),
      );
    } on TimeoutException {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageExchange,
          path: ModelsFetchDiagnostic.pathExchange,
          timedOut: true,
          message:
              'token exchange timed out after '
              '${effectiveProviderConnectTimeout.inSeconds}s',
          hint: _exchangeFailureHint(apiKey),
        ),
      );
    } on Object catch (error) {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageExchange,
          path: ModelsFetchDiagnostic.pathExchange,
          message: 'token exchange failed: $error',
          hint: _exchangeFailureHint(apiKey),
        ),
      );
    }
    // gh-2600 host routing (same decision as the chat path's
    // routeCopilotHost): the exchange's endpoints.api is the source of
    // truth for the account host, BUT a custom-proxy configuredBase (a
    // non-githubcopilot.com host — the user's explicit baseUrl override)
    // is never rerouted: the account host must not silently bypass the
    // proxy the chat path keeps (AC4/E5 parity). Without endpoints.api,
    // today's chain applies: the token's proxy-ep derivation, then the
    // configured tier host.
    final endpointsApi = apiToken.endpointsApi;
    final tokenBase = copilotApiBaseUrlFromToken(apiToken.token);
    final route = routeCopilotHost(
      endpointsApi: endpointsApi,
      entryBaseUrl: configuredBase,
    );
    final effectiveBase =
        (endpointsApi != null
                ? route.targetBaseUrl
                : tokenBase ?? configuredBase)
            .replaceAll(_copilotTrailingSlashes, '');
    // Tier sanity (gh-1990): a token that names NO host (individual, by
    // design) aimed at a business/enterprise configured host is the
    // classic misrouting — name it instead of letting the wrong host 404
    // silently. With endpoints.api present the exchange already settled
    // the host question — no hint.
    final String? tierHint =
        endpointsApi == null &&
            tokenBase == null &&
            Uri.tryParse(configuredBase)?.host != _individualApiHost
        ? 'this token carries no proxy-ep (individual tokens serve from '
              '$copilotIndividualBaseUrl) — check the configured base URL '
              '($configuredBase)'
        : null;
    // Tier-aware picker-flag fallback (gh-2003): a token naming no host
    // is individual-tier by design, and a token serving from an
    // individual host answers the flag-omitting /models shape either way
    // — see [_copilotModelFilterVerdict].
    final individualTier =
        (endpointsApi == null && tokenBase == null) ||
        _isIndividualCopilotApiHost(effectiveBase);
    return _fetchModelsList(
      effectiveBase,
      copilotApiHeaders(copilotToken: apiToken.token),
      client,
      path: ModelsFetchDiagnostic.pathExchange,
      extraHint: tierHint,
      individualTier: individualTier,
    );
  }

  /// The PAT-direct path (gh-1606): a fine-grained PAT IS the Copilot API
  /// credential — no exchange, no proxy-ep; the configured base URL (the
  /// seat's tier host) is the target.
  Future<ModelsFetchReport> _fetchModelsDirectPat(
    String configuredBase,
    String pat,
    http.Client client,
  ) => _fetchModelsList(
    configuredBase.replaceAll(_copilotTrailingSlashes, ''),
    copilotPatApiHeaders(pat: pat),
    client,
    path: ModelsFetchDiagnostic.pathPatDirect,
    individualTier: _isIndividualCopilotApiHost(configuredBase),
  );

  /// GETs `{base}/models` under [headers] and parses the answer with the
  /// per-model filter diagnostics (AC2) — never a bare empty answer.
  Future<ModelsFetchReport> _fetchModelsList(
    String base,
    Map<String, String> headers,
    http.Client client, {
    required String path,
    String? extraHint,
    required bool individualTier,
  }) async {
    final uri = Uri.parse('$base/models');
    final http.Response response;
    try {
      response = await client
          .get(uri, headers: headers)
          .timeout(_copilotModelsFetchTimeout);
    } on TimeoutException {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          path: path,
          timedOut: true,
          message:
              '$base/models timed out after '
              '${_copilotModelsFetchTimeout.inSeconds}s',
          hint: extraHint,
        ),
      );
    } on Object catch (error) {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          path: path,
          message: '$base/models request failed: $error',
          hint: extraHint,
        ),
      );
    }
    if (response.statusCode != 200) {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          path: path,
          httpStatus: response.statusCode,
          message: '$base/models answered HTTP ${response.statusCode}',
          hint: _modelsFailureHint(path, extraHint),
        ),
      );
    }
    return _modelsReportFrom200(
      base,
      response.body,
      path: path,
      extraHint: extraHint,
      individualTier: individualTier,
    );
  }

  /// The HTTP-200 body → report (gh-1990 review): the parse is GUARDED —
  /// the dialect contract (top of this file) answers an empty info on
  /// ANY error, so a non-JSON 200 (captive portal, proxy error page,
  /// shape drift on a misconfigured host) names its branch instead of
  /// throwing `FormatException` through the dispatch and crashing the
  /// unguarded CLI `/provider copilot` connect flow — and the "data"
  /// shape rides the parser result (no second jsonDecode).
  ModelsFetchReport _modelsReportFrom200(
    String base,
    String body, {
    required String path,
    String? extraHint,
    required bool individualTier,
  }) {
    final (ModelsEndpointInfo, int, List<(String, String)>, bool, int)? parsed;
    try {
      parsed = _parseCopilotModelsResponse(
        body,
        individualTier: individualTier,
      );
    } on FormatException catch (error) {
      return ModelsFetchReport(
        info: _emptyCopilotInfo,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          path: path,
          message:
              '$base/models answered an unparseable payload (HTTP 200): '
              '$error',
          hint: extraHint,
        ),
      );
    }
    final (info, fetchedCount, dropped, dataIsList, keptByTierFallback) =
        parsed;
    final (modelIds, _, _, _) = info;
    if (modelIds.isNotEmpty) {
      // Models listed — the partial-filter summary rides the note
      // (AC2), and so does the tier-aware keep (gh-2003): the
      // fallback rescued flag-absent entries and the note names it.
      return ModelsFetchReport(
        info: info,
        note: _filterTransparencyNote(
          dropped,
          fetchedCount,
          keptByTierFallback,
        ),
        droppedModels: dropped,
      );
    }
    if (dropped.isEmpty && fetchedCount == 0) {
      // HTTP 200 with no entries at all — an honest empty from the
      // endpoint (a filtered answer reports below instead). A payload
      // with no "data" list at all is the shape drift the diagnostic
      // names.
      final message = dataIsList
          ? '$base/models answered with no models (HTTP 200, empty list)'
          : '$base/models answered an unexpected payload shape — no '
                '"data" list (HTTP 200)';
      return ModelsFetchReport(
        info: info,
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          path: path,
          pathFailed: false,
          message: message,
          hint: extraHint,
        ),
      );
    }
    // The filter dropped EVERY entry (AC2) — the counts name the reasons.
    return ModelsFetchReport(
      info: info,
      diagnostic: ModelsFetchDiagnostic(
        stage: ModelsFetchDiagnostic.stageFilter,
        path: path,
        pathFailed: false,
        fetchedCount: fetchedCount,
        filteredCount: dropped.length,
        message:
            '$fetchedCount models fetched, ${dropped.length} filtered '
            '(${_filterReasonSummary(dropped)})',
        hint: extraHint,
      ),
      droppedModels: dropped,
    );
  }

  /// Remediation for a failed token exchange: classic PATs are the known
  /// dead shape — name the two remedies fa supports (gh-1606). OAuth
  /// tokens get the remedy from the [CopilotAuthException] message.
  String? _exchangeFailureHint(String apiKey) => isClassicGitHubPat(apiKey)
      ? 'classic PATs (ghp_…) are not accepted by the Copilot token '
            'exchange — use the OAuth device flow (/provider copilot) or a '
            'fine-grained PAT (github_pat_…) with the "Copilot Requests" '
            'permission'
      : null;

  /// Remediation for a failed /models call: the seat and the per-tier
  /// hosts (PAT mode adds the permission check).
  String _modelsFailureHint(String path, String? extraHint) {
    final hints = [
      if (path == ModelsFetchDiagnostic.pathPatDirect)
        'check the PAT\'s "Copilot Requests" permission '
            '(github.com/settings/personal-access-tokens → edit → '
            'Permissions) and the account\'s Copilot seat'
      else
        'check the Copilot seat (github.com/settings/copilot) and the '
            'configured base URL — individual: $copilotIndividualBaseUrl, '
            'business: $copilotBusinessBaseUrl, enterprise: '
            '$copilotEnterpriseBaseUrl',
      ?extraHint,
    ];
    return hints.join('; ');
  }
}

const _emptyCopilotInfo = (
  <String>[],
  <String, int>{},
  <String, int>{},
  <String, List<String>>{},
);

/// The individual-tier API host (no-proxy-ep tokens serve from here).
final _individualApiHost = Uri.parse(copilotIndividualBaseUrl).host;

/// Whether [baseUrl] serves the individual tier: the
/// [copilotIndividualBaseUrl] host, or pi-mono's spelling
/// `api.individual.githubcopilot.com` — the host an individual token's
/// `proxy-ep=proxy.individual.githubcopilot.com` resolves to via
/// [copilotApiBaseUrlFromToken]. Business/enterprise tenants never
/// match, so their /models answers keep the strict picker list.
bool _isIndividualCopilotApiHost(String baseUrl) {
  final host = Uri.tryParse(baseUrl)?.host;
  return host == _individualApiHost ||
      host == 'api.individual.githubcopilot.com';
}

/// Maps the Copilot `{data: [{id, capabilities.limits.{max_context_window_
/// tokens, max_output_tokens}}]}` shape into [ModelsEndpointInfo] (the
/// limits are nested, so [parseModelsResponse] reads only the ids).
/// Non-chat entries are filtered out — see [_copilotModelFilterVerdict].
/// Alongside the info it answers the entry count, the per-model
/// (id, drop reason) pairs for the filter transparency (gh-1990 AC2),
/// and whether the payload carried a "data" list at all (the
/// empty-list vs unexpected-shape distinction — decoded ONCE here; the
/// caller never re-decodes). gh-2003 adds the fifth element: how many
/// entries were kept ONLY via the tier-aware picker-flag fallback (so
/// the report note can name the keep). Throws [FormatException] on a
/// non-JSON body — the caller guards it (the dialect contract: empty
/// on any error).
ModelsEndpointInfoIntListBoolIntQuint _parseCopilotModelsResponse(
  String body, {
  required bool individualTier,
}) {
  final decoded = jsonDecode(body);
  final data = decoded is Map<String, dynamic> ? decoded['data'] : null;
  if (data is! List) {
    const dropped = <(String, String)>[];
    return (_emptyCopilotInfo, 0, dropped, false, 0);
  }
  final ids = <String>[];
  final windows = <String, int>{};
  final maxTokens = <String, int>{};
  final dropped = <(String, String)>[];
  var keptByTierFallback = 0;
  for (final entry in data) {
    if (entry is! Map<String, dynamic>) {
      dropped.add(const ('(malformed entry)', 'malformed entry'));
      continue;
    }
    final id = entry['id'];
    if (id is! String || id.isEmpty) {
      dropped.add(const ('(no id)', 'no id'));
      continue;
    }
    final (dropReason, tierFallbackKeep) = _copilotModelFilterVerdict(
      entry,
      individualTier: individualTier,
    );
    if (dropReason != null) {
      dropped.add((id, dropReason));
      continue;
    }
    if (tierFallbackKeep) keptByTierFallback++;
    ids.add(id);
    final limits =
        ((entry['capabilities'] as Map<String, dynamic>?)?['limits']
            as Map<String, dynamic>?);
    final window = (limits?['max_context_window_tokens'] as num?)?.toInt();
    if (window != null) windows[id] = window;
    final cap = (limits?['max_output_tokens'] as num?)?.toInt();
    if (cap != null) maxTokens[id] = cap;
  }
  ids.sort();
  return (
    (ids, windows, maxTokens, const <String, List<String>>{}),
    data.length,
    dropped,
    true,
    keptByTierFallback,
  );
}

/// WHY [entry] is not picker-eligible — the reason strings of the
/// gh-1990 filter transparency. Answers `(dropReason,
/// tierFallbackKeep)`: null dropReason = selectable, and
/// [individualTier] flags the entries selectable ONLY via the gh-2003
/// fallback so the report note can name the keep.
///
/// The criteria are pi-mono parity
/// (`packages/ai/src/auth/oauth/github-copilot.ts`
/// `parseGitHubCopilotModelCatalog`/`isSelectableCopilotModel`): the
/// entry must be picker-enabled, not policy-disabled, and tool-call
/// capable (embeddings and completion-only entries carry
/// `model_picker_enabled: false` already). On top of pi: when the
/// payload declares `supported_endpoints`, `/chat/completions` must be
/// among them — our provider streams there, and responses-only models
/// (e.g. `gpt-5.6-sol` on `["/responses", "ws:/responses"]`) 400 with
/// "not accessible via the /chat/completions endpoint".
///
/// gh-2003 (gh-1990 phase 2, the individual-tier gap): an entry with
/// the `model_picker_enabled` KEY ABSENT is kept when the response
/// comes from the individual tier ([individualTier] — the individual
/// host or a no-proxy-ep token; pi-mono's trigger is
/// `allowPolicyFallback = baseUrl === "https://api.individual.githubcopilot.com"`
/// in `fetchGitHubCopilotModels`): individual-tier /models responses
/// omit the flag entirely, and absence ≠ an explicit `false`. An
/// explicit `false` still drops everywhere, business/enterprise
/// responses keep the strict picker list, and off the individual tier
/// an absent key still drops with "picker flag absent" (the AC2
/// wording). The keep is never silent — the parser counts it and the
/// report note names it.
CopilotFilterVerdict _copilotModelFilterVerdict(
  Map<String, dynamic> entry, {
  required bool individualTier,
}) {
  final picker = entry['model_picker_enabled'];
  if (picker == null) {
    return individualTier ? (null, true) : ('picker flag absent', false);
  }
  if (picker != true) return ('picker flag false', false);
  final policy = entry['policy'];
  if (policy is Map && policy['state'] == 'disabled') {
    return ('policy disabled', false);
  }
  final capabilities = entry['capabilities'];
  final supports = capabilities is Map ? capabilities['supports'] : null;
  if (supports is Map && supports['tool_calls'] == false) {
    return ('no tool_calls', false);
  }
  final endpoints = entry['supported_endpoints'];
  if (endpoints is List && !endpoints.contains('/chat/completions')) {
    return ('endpoint unsupported', false);
  }
  return (null, false);
}

/// The grouped drop-reason summary for the filter messages: a single
/// distinct reason reads bare («picker flag absent» — the AC2 wording),
/// several carry counts («picker flag absent ×10, policy disabled ×2»).
String _filterReasonSummary(List<StringStringPair> dropped) {
  final counts = <String, int>{};
  for (final (_, reason) in dropped) {
    counts[reason] = (counts[reason] ?? 0) + 1;
  }
  if (counts.length == 1) return counts.keys.single;
  return counts.entries
      .map(
        (entry) =>
            entry.value == 1 ? entry.key : '${entry.key} ×${entry.value}',
      )
      .join(', ');
}

/// The transparency note for a listed answer: the partial-filter
/// summary (gh-1990 AC2) and — when the gh-2003 tier-aware fallback
/// kept flag-absent entries — the keep, never one without the other.
/// Null when neither fired (every entry plainly selectable).
String? _filterTransparencyNote(
  List<StringStringPair> dropped,
  int fetchedCount,
  int keptByTierFallback,
) {
  final parts = <String>[
    if (dropped.isNotEmpty)
      '${dropped.length} of $fetchedCount models filtered '
          '(${_filterReasonSummary(dropped)})',
    if (keptByTierFallback > 0)
      '$keptByTierFallback of $fetchedCount models kept via the '
          'individual-tier fallback (picker flag absent)',
  ];
  if (parts.isEmpty) return null;
  return parts.join('; ');
}

// ── OpenAI-compatible (Bearer + /models) — the default fallback ────────

final class _OpenAiCompatibleDialect extends ModelListDialect {
  @override
  bool matches(String baseUrl, String? provider) => true; // fallback

  @override
  Future<ModelsEndpointInfo> fetch(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
  }) async => (await fetchReport(
    baseUrl,
    apiKey,
    client: client,
    onBundledFallback: onBundledFallback,
  )).info;

  /// The named failure branches (gh-2597): 401/403 → `auth` with the
  /// key-check hint, any other non-2xx → `http(<status>)`, an
  /// unparseable 200 names the branch instead of leaking a
  /// FormatException, an unparseable base URL names its own branch (the
  /// gh-2597 review gap — the parse guards itself), an honest empty 200
  /// names itself, timeout and transport name themselves. The [fetch]
  /// contract is unchanged: every failed branch still answers an empty
  /// info.
  @override
  Future<ModelsFetchReport> fetchReport(
    String baseUrl,
    String apiKey, {
    http.Client? client,
    void Function()? onBundledFallback,
    String? project,
  }) async {
    final base = baseUrl.replaceAll(RegExp(r'/+$'), '');
    // gh-2597 review: the parse guards itself — a malformed base URL
    // (`http://host:port/v1`) answered empty with a named branch, never
    // an escaping FormatException (the manual-entry fallback and the
    // app controller depend on the answer-empty contract). Parsed
    // before the client is allocated so no owned client leaks.
    final Uri uri;
    try {
      uri = Uri.parse('$base/models');
    } on FormatException catch (error) {
      return ModelsFetchReport(
        info: _emptyInfo(),
        diagnostic: ModelsFetchDiagnostic(
          stage: ModelsFetchDiagnostic.stageModels,
          message: 'unparseable base URL "$base": $error',
        ),
      );
    }
    final httpClient = client ?? http.Client();
    final ownsClient = client == null;
    try {
      final http.Response response;
      try {
        response = await httpClient
            .get(
              uri,
              headers: {
                'Accept': 'application/json',
                if (apiKey.isNotEmpty) 'authorization': 'Bearer $apiKey',
              },
            )
            .timeout(const Duration(seconds: 15));
      } on TimeoutException {
        return ModelsFetchReport(
          info: _emptyInfo(),
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            timedOut: true,
            message: '$base/models timed out after 15s',
          ),
        );
      } on Object catch (error) {
        return ModelsFetchReport(
          info: _emptyInfo(),
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            message: '$base/models request failed: $error',
          ),
        );
      }
      final statusCode = response.statusCode;
      if (statusCode != 200) {
        final auth = statusCode == 401 || statusCode == 403;
        return ModelsFetchReport(
          info: _emptyInfo(),
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            httpStatus: statusCode,
            message: auth
                ? 'auth: $base/models answered HTTP $statusCode'
                : 'http($statusCode): $base/models answered HTTP '
                      '$statusCode',
            hint: auth ? 'check the endpoint\'s API key' : null,
          ),
        );
      }
      final ModelsEndpointInfo info;
      try {
        info = parseModelsResponse(response.body);
      } on FormatException catch (error) {
        return ModelsFetchReport(
          info: _emptyInfo(),
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            message:
                '$base/models answered an unparseable payload '
                '(HTTP 200): $error',
          ),
        );
      }
      final (modelIds, _, _, _) = info;
      if (modelIds.isEmpty) {
        return ModelsFetchReport(
          info: info,
          diagnostic: ModelsFetchDiagnostic(
            stage: ModelsFetchDiagnostic.stageModels,
            pathFailed: false,
            message:
                '$base/models answered with no models (HTTP 200, '
                'empty list)',
          ),
        );
      }
      // gh-2466: the AIN gateway stamps a blanket ≈1M context window on
      // every unverified id — the curated per-family correction applies
      // HERE (the shared dispatch every picker rides), so the CLI, the
      // app and the window registry inherit the same per-model numbers
      // (gh-1742: ONE window per model identity everywhere).
      return ModelsFetchReport(
        info: isAiinBaseUrl(baseUrl) ? normalizeAiinModelInfo(info) : info,
      );
    } finally {
      if (ownsClient) httpClient.close();
    }
  }
}

/// Holds the preloaded [RemoteModelsCatalog] for the lifetime of the
/// process. Hosts (CLI startup, app boot) inject the catalog once; the
/// rest of the code calls [mergeFor] and [mediaFor] to fold catalog
/// hints into the endpoint-reported model list without re-fetching.
final class RemoteCatalogEnrichment {
  RemoteModelsCatalog? _cached;

  /// Returns the live parsed catalog (or null when no preload ran).
  RemoteModelsCatalog? get cached => _cached;

  /// Loads the catalog via [fetchRemoteModelsCatalog]. Failures (any
  /// network, timeout, or parse error) leave [_cached] untouched so a
  /// later preload can recover without surfacing prior failures.
  Future<void> preload({Uri? url, http.Client? client}) async {
    final loaded = await fetchRemoteModelsCatalog(url: url, client: client);
    if (loaded != null) {
      _cached = loaded;
      return;
    }
    // Network unavailable / 404 / timeout — seed the bundled fallback so
    // pickers still get catalog metadata + the data-driven chat id
    // fallback chain. The remote URL remains the source of truth when
    // it answers.
    _cached ??= bundledRemoteModelsCatalog;
  }

  /// Merges the cached catalog into [info] for [providerKind]. Used by
  /// hosts that want the merged view directly (pickers, settings flows)
  /// rather than going through the dispatcher twice.
  ///
  /// [mediaSlot] opts into seeding catalog media ids into the merged
  /// list — chat slots leave it empty, media pickers pass the slot name
  /// so the empty endpoint result gets the catalog defaults.
  ModelsEndpointInfo mergeFor(
    ModelsEndpointInfo info,
    String? providerKind, {
    List<String> mediaSlot = const [],
  }) {
    return mergeWithRemoteCatalog(
      endpointInfo: info,
      providerKind: providerKind,
      catalog: _cached,
      mediaSlot: mediaSlot,
    );
  }

  /// Media-model ids the catalog lists for [providerKind]/[slot], or an
  /// empty list when the catalog has no opinion.
  List<String> mediaFor(String? providerKind, String slot) {
    return remoteMediaModelsFor(
      providerKind: providerKind,
      slot: slot,
      catalog: _cached,
    );
  }

  /// Flat per-Mtok pricing the catalog lists for [providerKind]/[modelId],
  /// or null when the catalog ships no number — the picker renders `—`
  /// (never 0.00) on a miss (issue #278 E3).
  RemoteModelPricing? pricingFor(String? providerKind, String modelId) {
    final entry = _cached?.providers[providerKind ?? ''];
    return entry?.pricing[modelId];
  }

  /// Chat model ids the catalog knows about for [providerKind] — the
  /// LAST-RESORT fallback the picker uses when the live `/v1/models`
  /// fetch is empty. Endpoint-reported ids always win; this list is
  /// only consulted on the empty-result branch so the picker stays
  /// useful when the endpoint can't answer.
  List<String> chatFallbackFor(String? providerKind) {
    return remoteChatModelsFor(providerKind: providerKind, catalog: _cached);
  }
}

/// Process-wide [RemoteCatalogEnrichment] singleton. Hosts preload once
/// at boot and the rest of the code reads from this instance. Tests swap
/// it via [setRemoteCatalogEnrichmentForTesting].
RemoteCatalogEnrichment remoteCatalogEnrichment = RemoteCatalogEnrichment();

/// Test seam — swap in a fake enrichment so unit tests don't need a
/// real HTTP client. Not part of the public API.
@visibleForTesting
void setRemoteCatalogEnrichmentForTesting(RemoteCatalogEnrichment fake) {
  remoteCatalogEnrichment = fake;
}
