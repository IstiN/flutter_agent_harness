/// The `web_search` tool: one query through an ordered provider chain —
/// AIIN-hosted Perplexity first when configured, then keyless DuckDuckGo and
/// keyed providers (Brave, Tavily) whose API key exists in the configured
/// [SecretsStore] — returning ranked results with `[n]` citation markers,
/// titles, URLs, and snippets.
///
/// Ported from oh-my-pi's unified web search tool (`packages/coding-agent/
/// src/web/search/index.ts`). The chain order itself is a deliberate
/// divergence: omp walks its long keyed-first order and keeps DuckDuckGo
/// near-last. This port leads with paid Perplexity only when its AIIN key is
/// explicitly configured, then uses the keyless provider so zero-configuration
/// searches still work and other keyed quota is burned only on fallback.
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import '../agent/agent_loop.dart' show ToolExecutionResult;
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import '../cancel_token.dart';
import '../cube/network_gate.dart';
import '../secrets/secrets_store.dart';
import 'fetch_types.dart';
import 'host_gateway.dart';
import 'providers.dart';
import 'search_types.dart';
import 'site_handlers.dart';

typedef WebSearchResponseWebSearchExceptionPair = (
  WebSearchResponse?,
  WebSearchException?,
);

/// Byte cap default for `full` captures (gh-2555) — mirrors the AIN
/// relay's `services/billing` web_fetch cap (ticket References).
const defaultMaxFullCaptureBytes = 8 * 1024 * 1024;

/// Per-asset drop threshold for `full: "zip"` captures (gh-2555).
const defaultMaxZipAssetBytes = 512 * 1024;

/// Total-assets drop threshold for `full: "zip"` captures (gh-2555).
const defaultMaxZipTotalAssetsBytes = 2 * 1024 * 1024;

/// Configuration for [webSearchTool] and [webFetchTool].
final class WebSearchConfig {
  /// Creates a configuration. All defaults yield a keyless DuckDuckGo-only
  /// chain; keyed providers join the `auto` chain when their key is present
  /// in [secrets].
  const WebSearchConfig({
    this.providers = const ['auto'],
    this.secrets,
    this.httpClient,
    this.networkGate,
    this.timeout = const Duration(seconds: 20),
    this.maxResults = defaultWebSearchCount,
    this.siteHandlers,
    this.maxFetchBytes = 2 * 1024 * 1024,
    this.maxFetchChars = 50 * 1024,
    this.maxFullCaptureBytes = defaultMaxFullCaptureBytes,
    this.maxZipAssetBytes = defaultMaxZipAssetBytes,
    this.maxZipTotalAssetsBytes = defaultMaxZipTotalAssetsBytes,
    this.hostSearchUrl,
    this.hostFetchUrl,
    this.hostBearerToken,
  });

  /// Ordered provider ids (`perplexity`, `duckduckgo`, `brave`, `tavily`) or
  /// `auto` for the default chain. Keyed providers are skipped unless their
  /// key is in [secrets].
  final List<String> providers;

  /// Read-only source of API keys and provider settings
  /// (`AIIN_API_KEY`, `PERPLEXITY_SEARCH_URL`, `BRAVE_API_KEY`,
  /// `TAVILY_API_KEY`). Secret values never appear in tool output.
  final SecretsStore? secrets;

  /// HTTP client override (tests inject a `MockClient`).
  final http.Client? httpClient;

  /// The cube network gate for model-invoked web egress (issue #682).
  /// Null — no cube — is allow-all: requests ride the unwrapped client,
  /// byte-identical to pre-gate runs.
  final CubeNetworkGate? networkGate;

  /// Per-request timeout for search and fetch calls.
  final Duration timeout;

  /// Default result count when the tool call omits `count`.
  final int maxResults;

  /// Site-specific extraction handlers for `web_fetch`, tried before the
  /// generic HTML→markdown converter. Defaults to
  /// [defaultWebSiteHandlers] (pub.dev).
  final List<WebSiteHandler>? siteHandlers;

  /// Network read cap for `web_fetch` page bodies.
  final int maxFetchBytes;

  /// Output cap for `web_fetch` markdown.
  final int maxFetchChars;

  /// Byte cap for `full` captures (gh-2555): the complete page HTML (or the
  /// zip's page.html) must fit; a larger page fails with an explicit
  /// `too_large` error naming cap and actual size — never silent
  /// truncation. Mirrors the AIN relay's own 8 MiB cap (both sides enforce).
  final int maxFullCaptureBytes;

  /// Per-asset byte cap for `full: "zip"` captures (gh-2555): assets above
  /// it are DROPPED from the zip with a manifest note — the HTML is never
  /// dropped.
  final int maxZipAssetBytes;

  /// Total byte cap over all zip assets (gh-2555); overflow assets drop
  /// with a manifest note, in asset order.
  final int maxZipTotalAssetsBytes;

  /// The product profile's host search endpoint (gh-2391 addendum 9 item
  /// 3). When set it is the ONLY search provider: no DuckDuckGo/Brave/
  /// Tavily chain, no key prompts — `POST {query, max_results}` with the
  /// bridged session key as Bearer.
  final Uri? hostSearchUrl;

  /// The product profile's host fetch endpoint. When set, `web_fetch`
  /// posts `{url}` here instead of fetching from the client (browser CORS
  /// made the direct path unusable); the raw body comes back for the
  /// stock client-side markdown conversion.
  final Uri? hostFetchUrl;

  /// Live resolver for the bridged session key (sign-in/sign-out rotates
  /// it — never capture a fixed value). Null/empty sends no Bearer; the
  /// host's 401 then reads as an expired session.
  final String Function()? hostBearerToken;

  /// Returns a copy bound to [gate]; `this` when the gate is unchanged.
  WebSearchConfig withNetworkGate(CubeNetworkGate? gate) {
    if (gate == networkGate) return this;
    return WebSearchConfig(
      providers: providers,
      secrets: secrets,
      httpClient: httpClient,
      networkGate: gate,
      timeout: timeout,
      maxResults: maxResults,
      siteHandlers: siteHandlers,
      maxFetchBytes: maxFetchBytes,
      maxFetchChars: maxFetchChars,
      maxFullCaptureBytes: maxFullCaptureBytes,
      maxZipAssetBytes: maxZipAssetBytes,
      maxZipTotalAssetsBytes: maxZipTotalAssetsBytes,
      hostSearchUrl: hostSearchUrl,
      hostFetchUrl: hostFetchUrl,
      hostBearerToken: hostBearerToken,
    );
  }

  /// Handlers with the default applied.
  List<WebSiteHandler> get effectiveSiteHandlers =>
      siteHandlers ?? defaultWebSiteHandlers();
}

/// Resolves [providerIds] (`auto` expands to the default chain) into an
/// ordered, deduplicated list of available providers (omp's
/// `resolveProviderCandidates`, reduced). Keyed providers without a key in
/// [secrets] are skipped; unknown ids throw.
List<WebSearchProvider> resolveWebSearchChain(
  List<String> providerIds, {
  required Map<String, String> secrets,
}) {
  final byId = {for (final p in defaultWebSearchProviders) p.id: p};
  final resolved = <WebSearchProvider>[];
  for (final id in providerIds.isEmpty ? const ['auto'] : providerIds) {
    if (id == 'auto') {
      resolved.addAll(defaultWebSearchProviders);
      continue;
    }
    final provider = byId[id];
    if (provider == null) {
      throw StateError(
        'Unknown web search provider: $id '
        '(known: ${byId.keys.join(', ')}, auto)',
      );
    }
    resolved.add(provider);
  }
  final seen = <String>{};
  final chain = <WebSearchProvider>[];
  for (final provider in resolved) {
    if (!seen.add(provider.id)) continue;
    // Configure endpoint overrides before network-gate filtering so the gate
    // evaluates the same effective URI that search() will request.
    final configured = provider is PerplexitySearchProvider
        ? _configurePerplexityEndpoint(provider, secrets)
        : provider;
    if (isWebSearchProviderAvailable(configured, secrets)) {
      chain.add(configured);
    }
  }
  return chain;
}

PerplexitySearchProvider _configurePerplexityEndpoint(
  PerplexitySearchProvider provider,
  Map<String, String> secrets,
) {
  final override = secrets[perplexitySearchUrlKey];
  if (override == null || override.isEmpty) return provider;
  return PerplexitySearchProvider(proxyUrl: override);
}

/// Formats a response for the model (omp's `formatForLLM`, reduced to the
/// fields the ported providers produce): the answer first when present,
/// then `[n] title / url / snippet` sources.
String formatWebSearchResults(WebSearchResponse response) {
  final parts = <String>[];
  final answer = response.answer;
  if (answer != null && answer.trim().isNotEmpty) {
    parts.add(answer.trim());
    if (response.sources.isNotEmpty) parts.add('\n## Sources');
  }
  for (var i = 0; i < response.sources.length; i++) {
    final source = response.sources[i];
    parts.add('[${i + 1}] ${source.title}\n    ${source.url}');
    final snippet = source.snippet;
    if (snippet != null && snippet.trim().isNotEmpty) {
      parts.add('    ${_truncate(snippet.trim(), 240)}');
    }
  }
  return parts.join('\n');
}

String _truncate(String text, int maxLength) =>
    text.length <= maxLength ? text : '${text.substring(0, maxLength - 1)}…';

/// Creates the `web_search` tool.
///
/// Parameters:
/// - `query` (string, required): the search query.
/// - `count` (integer, optional): max results (default [WebSearchConfig.maxResults],
///   clamped to 1..20).
/// - `site` (string, optional): restrict results to one domain (appended as
///   a `site:` filter, which all ported providers support).
AgentTool webSearchTool({required WebSearchConfig config}) {
  return AgentTool(
    name: 'web_search',
    label: 'web_search',
    tier: ApprovalTier.read,
    description:
        'Search the web and return ranked results with [n] citation markers, '
        'titles, URLs, and snippets. Runs a provider chain (Perplexity first '
        'when AIIN_API_KEY is configured, then DuckDuckGo and other '
        'keyed providers) and falls through on failure. '
        'Follow up with web_fetch on a result URL to read the full page.',
    parameters: const {
      'type': 'object',
      'properties': {
        'query': {'type': 'string', 'description': 'The search query'},
        'count': {
          'type': 'integer',
          'description':
              'Maximum number of results to return (default: 10, max: 20)',
        },
        'site': {
          'type': 'string',
          'description':
              "Restrict results to a single domain, e.g. 'pub.dev' "
              '(appended as a site: filter)',
        },
      },
      'required': ['query'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      cancelToken?.throwIfCancelled();
      final query = (arguments['query'] as String).trim();
      if (query.isEmpty) throw StateError('query must not be empty');
      final count = clampWebSearchCount(
        (arguments['count'] as num?)?.toInt() ?? config.maxResults,
      );
      final site = (arguments['site'] as String?)?.trim();
      final effectiveQuery = site != null && site.isNotEmpty
          ? '$query site:$site'
          : query;

      // The product profile's host gateway is the ONLY provider when
      // declared (gh-2391 addendum 9 item 3) — no chain, no key prompts.
      // Note: the host contract ({query, max_results, search_type?}) has
      // no `site` field, so a `site:` restriction rides inside the query
      // text; the host engine may honor or ignore the operator.
      if (config.hostSearchUrl != null) {
        return executeHostWebSearch(
          config,
          query: effectiveQuery,
          count: count,
          cancelToken: cancelToken,
        );
      }

      final secrets = await config.secrets?.readAll() ?? const {};
      final resolved = resolveWebSearchChain(
        config.providers,
        secrets: secrets,
      );
      if (resolved.isEmpty) {
        throw StateError(
          'No web search provider configured. DuckDuckGo needs no key; set '
          'AIIN_API_KEY, BRAVE_API_KEY, or TAVILY_API_KEY for the '
          'keyed providers.',
        );
      }

      // Q1 (issue #682): search endpoints are gated like any model-invoked
      // egress. Only providers whose endpoint the live policy allows run;
      // all denied → the clean `fa_cube[<name>]:` note as a normal tool
      // result, zero client calls.
      final gate = config.networkGate;
      final chain = gate == null
          ? resolved
          : resolved
                .where((provider) => gate.allows(provider.endpoint))
                .toList();
      if (chain.isEmpty) {
        return ToolExecutionResult.text(
          gate!.denialFor(resolved.first.endpoint)!,
        );
      }

      final base = config.httpClient ?? http.Client();
      final client = gate == null ? base : GatedHttpClient(base, gate);
      try {
        final request = WebSearchRequest(
          query: effectiveQuery,
          count: count,
          client: client,
          timeout: config.timeout,
          secrets: secrets,
        );
        return await _executeChain(chain, request, query, cancelToken);
      } finally {
        if (config.httpClient == null) base.close();
      }
    },
  );
}

/// Walks the chain sequentially: the first provider with renderable content
/// wins; failures and empty responses fall through (omp's `executeSearch`).
Future<ToolExecutionResult> _executeChain(
  List<WebSearchProvider> chain,
  WebSearchRequest request,
  String displayQuery,
  CancelToken? cancelToken,
) async {
  final errors = <WebSearchException>[];
  var sawEmptyResponse = false;

  for (final provider in chain) {
    cancelToken?.throwIfCancelled();
    final (response, error) = await _tryProvider(provider, request);
    if (error != null) {
      errors.add(error);
      continue;
    }
    if (response!.hasRenderableContent) {
      return ToolExecutionResult.text(formatWebSearchResults(response));
    }
    // A successful but empty response is held as the "no results" answer
    // while the chain keeps looking (omp treats it as a 204 fall-through).
    sawEmptyResponse = true;
  }

  return _chainFailure(sawEmptyResponse, errors, displayQuery);
}

/// Runs one provider, converting every failure into a [WebSearchException]
/// so the chain can fall through to the next candidate.
Future<WebSearchResponseWebSearchExceptionPair> _tryProvider(
  WebSearchProvider provider,
  WebSearchRequest request,
) async {
  try {
    return (await provider.search(request), null);
  } on WebSearchException catch (error) {
    return (null, error);
  } on Object catch (error) {
    return (null, WebSearchException(provider.id, '$error'));
  }
}

/// Builds the terminal outcome once the chain is exhausted: the held
/// "no results" answer when any provider returned an empty response, else
/// throws with the per-provider error summary.
ToolExecutionResult _chainFailure(
  bool sawEmptyResponse,
  List<WebSearchException> errors,
  String displayQuery,
) {
  if (sawEmptyResponse) {
    var text = 'No results found for: $displayQuery';
    if (errors.isNotEmpty) {
      text += '\n\nSome providers failed: ${errors.join('; ')}';
    }
    return ToolExecutionResult.text(text);
  }

  // All providers failed: report the last error when only one ran, or the
  // full per-provider summary when the chain fell through (omp semantics —
  // strictly more actionable than the last error alone).
  if (errors.length == 1) {
    throw StateError('Web search failed: ${errors.single}');
  }
  throw StateError('All web search providers failed: ${errors.join('; ')}');
}
