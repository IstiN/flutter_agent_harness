/// The `web_fetch` tool: fetches a page and returns its content as
/// structured markdown, so `web_search` results compose with page reading.
/// Site-specific handlers ([WebSiteHandler], e.g. pub.dev) run first; other
/// pages go through the generic HTML→markdown converter, which preserves
/// link anchors, headings, lists, and code blocks while stripping
/// navigation/boilerplate (omp's `fetch` tool role, reduced to textual
/// content).
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import '../agent/agent_loop.dart' show ToolExecutionResult;
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import '../cancel_token.dart';
import '../cube/network_gate.dart';
import '../env/execution_env.dart';
import 'fetch_types.dart';
import 'full_capture.dart';
import 'html_markdown.dart';
import 'html_text.dart';
import 'host_gateway.dart';
import 'web_search_tool.dart';

/// Creates the `web_fetch` tool, sharing [WebSearchConfig]'s HTTP plumbing.
///
/// Parameters:
/// - `url` (string, required): absolute http(s) URL of the page to fetch.
/// - `full` (boolean|string, optional, gh-2555): `true` stores the COMPLETE
///   page HTML into the session sandbox and returns only the file
///   reference; `"zip"` stores page.html + bounded assets + an index.json
///   manifest. Requires [env] — without a sandbox the argument is refused.
AgentTool webFetchTool({required WebSearchConfig config, ExecutionEnv? env}) {
  return AgentTool(
    name: 'web_fetch',
    label: 'web_fetch',
    tier: ApprovalTier.read,
    description:
        'Fetch a web page and return its main content as Markdown: headings, '
        'link anchors, lists, and code blocks are preserved, navigation and '
        'boilerplate are stripped. Known sites (pub.dev) are rendered via '
        'dedicated handlers. Use it to read pages found with web_search. '
        'When the cleaned content is not enough, pass full: true to store '
        'the COMPLETE page HTML as a session-sandbox file (the result '
        'carries only the file reference — read it back in chunks with the '
        'read tool) or full: "zip" for page.html plus a manifest and '
        'bounded assets.',
    parameters: const {
      'type': 'object',
      'properties': {
        'url': {
          'type': 'string',
          'description': 'The absolute http(s) URL to fetch',
        },
        'full': {
          'type': ['boolean', 'string'],
          'description':
              'Opt-in FULL page capture (gh-2555): true stores the '
              'complete page HTML into the session sandbox and returns '
              'only the file reference (path, byte size); "zip" stores '
              'page.html + index.json manifest + bounded assets. Inspect '
              'the artifact with read using offset/limit selectors — '
              'never print the whole file into context. Omit for the '
              'default cleaned extraction.',
        },
      },
      'required': ['url'],
    },
    execute: (arguments, cancelToken, onUpdate) =>
        _executeWebFetch(config, env, arguments, cancelToken),
  );
}

/// Runs one `web_fetch` call: site handlers first, then the generic
/// HTML→markdown converter. A `full` argument routes to the full-page
/// artifact path (gh-2555) BEFORE any extraction runs.
Future<ToolExecutionResult> _executeWebFetch(
  WebSearchConfig config,
  ExecutionEnv? env,
  Map<String, dynamic> arguments,
  CancelToken? cancelToken,
) async {
  cancelToken?.throwIfCancelled();
  final url = (arguments['url'] as String).trim();
  final uri = _parseFetchUri(url);

  final fullResult = await _executeFullCapture(
    config,
    env,
    uri,
    arguments,
    cancelToken,
  );
  if (fullResult != null) return fullResult;

  // The cube gate applies to the TARGET url on BOTH routes (ai-teammate
  // review, gh-2391 addendum 9): a branded profile with an active cube
  // policy must not turn the host relay into an unrestricted fetch
  // bypass. The denial fires BEFORE any request to the host.
  final gate = config.networkGate;
  final denial = gate?.denialFor(uri);
  if (denial != null) return ToolExecutionResult.text(denial);

  // The product profile's host gateway (gh-2391 addendum 9 item 3): the
  // server fetches (SSRF-guarded), the client never touches the target —
  // browser CORS made the direct path unusable. Raw body comes back for
  // the stock client-side conversion.
  if (config.hostFetchUrl != null) {
    return executeHostWebFetch(config, uri, cancelToken);
  }

  final base = config.httpClient ?? http.Client();
  final client = gate == null ? base : GatedHttpClient(base, gate);
  try {
    final context = WebFetchContext(
      client: client,
      timeout: config.timeout,
      maxBytes: config.maxFetchBytes,
    );

    for (final handler in config.effectiveSiteHandlers) {
      cancelToken?.throwIfCancelled();
      final result = await handler.tryFetch(uri, context);
      if (result != null) {
        return ToolExecutionResult.text(
          '${_cap(result.markdown, config.maxFetchChars)}\n\n'
          '[Fetched $url via ${result.method}]',
        );
      }
    }

    final page = await _fetchChecked(context, uri);
    cancelToken?.throwIfCancelled();
    return ToolExecutionResult.text(_renderPage(page, config));
  } finally {
    if (config.httpClient == null) base.close();
  }
}

/// The `full:`-mode dispatch (gh-2555), split out of [_executeWebFetch] so
/// the extraction dispatcher stays under the CRAP ratchet: parses the
/// `full` argument and returns `null` for a default cleaned-extraction
/// call (fall through to extraction); otherwise routes to the full-page
/// artifact path. The env-null guard and the cube-gate denial keep their
/// pre-extraction order (env error BEFORE the gate note), and an invalid
/// `full` value throws before any request is made — all unchanged.
Future<ToolExecutionResult?> _executeFullCapture(
  WebSearchConfig config,
  ExecutionEnv? env,
  Uri uri,
  Map<String, dynamic> arguments,
  CancelToken? cancelToken,
) async {
  final fullMode = parseWebFullCaptureMode(arguments['full']);
  if (fullMode == WebFullCaptureMode.none) return null;
  if (env == null) {
    throw StateError(
      'full capture needs a sandbox file environment, which this host '
      'does not provide — use the default cleaned fetch instead',
    );
  }

  final gate = config.networkGate;
  final denial = gate?.denialFor(uri);
  if (denial != null) return ToolExecutionResult.text(denial);

  final base = config.httpClient ?? http.Client();
  final client = gate == null ? base : GatedHttpClient(base, gate);
  try {
    return await executeWebFullCapture(
      config,
      env,
      uri,
      fullMode,
      client,
      cancelToken,
    );
  } on TimeoutException {
    throw StateError('Timed out fetching $uri');
  } on http.ClientException catch (error) {
    throw StateError('Failed to fetch $uri: ${error.message}');
  } finally {
    if (config.httpClient == null) base.close();
  }
}

/// Parses [url] as an absolute http(s) URL, throwing on anything else.
Uri _parseFetchUri(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty) {
    throw StateError('Invalid URL: $url (expected an absolute http(s) URL)');
  }
  return uri;
}

/// Fetches [uri], converting transport and HTTP failures into tool errors.
Future<WebPage> _fetchChecked(WebFetchContext context, Uri uri) async {
  final WebPage page;
  try {
    page = await context.fetch(uri);
  } on TimeoutException {
    throw StateError('Timed out fetching $uri');
  } on http.ClientException catch (error) {
    throw StateError('Failed to fetch $uri: ${error.message}');
  }
  if (page.statusCode >= 400) {
    throw StateError('Failed to fetch $uri: HTTP ${page.statusCode}');
  }
  return page;
}

/// Content types rendered as HTML (converted to markdown); the empty type
/// is treated as HTML (sniffed bodies).
const _htmlContentTypes = {'', 'text/html', 'application/xhtml+xml'};

/// Text-like content types passed through trimmed (no conversion).
const _textLikeContentTypes = {
  'text/plain',
  'text/markdown',
  'application/json',
  'text/csv',
  'application/xml',
  'text/xml',
};

/// The stock page renderer (markdown/text by content type, caps, fetch
/// notices), shared with the host-gateway path (gh-2391 addendum 9 item
/// 3) so both routes emit byte-identical output for the same page.
String renderWebPageForHost(WebPage page, WebSearchConfig config) =>
    _renderPage(page, config);

/// Renders a fetched page as markdown (or passes text through) with the
/// output cap and fetch notices.
String _renderPage(WebPage page, WebSearchConfig config) {
  final notices = <String>[
    if (page.truncated)
      'page exceeded the ${config.maxFetchBytes}-byte read cap',
  ];

  final content = _renderPageContent(page);
  if (content.isEmpty) {
    return '[No readable content at ${page.url}]';
  }
  var output = _cap(content, config.maxFetchChars, notices);
  if (notices.isNotEmpty) output += '\n\n[${notices.join('. ')}]';
  return output;
}

/// The page body by content type: HTML/xhtml converts to markdown, the
/// text-like family passes through trimmed, anything else is a tool error.
String _renderPageContent(WebPage page) {
  if (_htmlContentTypes.contains(page.contentType)) {
    return _renderHtmlPage(page);
  }
  if (_textLikeContentTypes.contains(page.contentType)) {
    return page.body.trim();
  }
  throw StateError(
    'Unsupported content type "${page.contentType}" at ${page.url} '
    '(only HTML and plain-text content are supported)',
  );
}

/// HTML body → markdown with the page `<title>` prepended.
String _renderHtmlPage(WebPage page) {
  final markdown = htmlToMarkdown(page.body, baseUrl: page.finalUrl);
  return _prependTitle(markdown, extractHtmlTitle(page.body));
}

/// Adds the page `<title>` as an H1 unless the markdown already leads with
/// an equivalent heading.
String _prependTitle(String markdown, String? title) {
  if (title == null || title.isEmpty) return markdown;
  if (markdown.startsWith('# $title')) return markdown;
  return '# $title\n\n$markdown';
}

String _cap(String content, int maxChars, [List<String>? notices]) {
  if (content.length <= maxChars) return content;
  notices?.add('content truncated at $maxChars characters');
  return content.substring(0, maxChars);
}
