/// The product-profile host web-tools gateway (gh-2391 addendum 9 item 3):
/// when the profile declares `tools.webSearch.url` / `tools.webFetch.url`,
/// `web_search` and `web_fetch` post to the host's own endpoints with the
/// bridged session key as Bearer — the ONLY provider, no DuckDuckGo/Brave/
/// Tavily chain, no key prompts, and no browser-side fetch at all (CORS
/// made the stock chain unusable inside branded web builds).
///
/// Stock profiles (no host urls) never enter this file.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../agent/agent_loop.dart' show ToolExecutionResult;
import '../cancel_token.dart';
import '../rate_limit_info.dart';
import 'fetch_types.dart';
import 'search_types.dart';
import 'web_fetch_tool.dart' show renderWebPageForHost;
import 'web_search_tool.dart';

typedef DurationBoolPair = (Duration?, bool);

const _hostRetryAfterCap = Duration(hours: 24);

/// A safe, typed failure returned by a product-profile host web endpoint.
///
/// The error deliberately has no raw response body or credential field. It
/// extends [StateError] to preserve the legacy host tools' error contract;
/// host 429s are caught and rendered as ordinary tool results instead.
final class HostWebToolError extends StateError {
  HostWebToolError._({
    required this.operation,
    required this.statusCode,
    required this.errorType,
    required this.serverMessage,
    required this.retryAfter,
    required this.retryAfterCapped,
    required String message,
  }) : super(message);

  /// Creates an error whose public text is bounded and credential-safe.
  factory HostWebToolError({
    required String operation,
    required int? statusCode,
    String? errorType,
    String? serverMessage,
    Duration? retryAfter,
    bool retryAfterCapped = false,
  }) {
    final safeOperation = _safeHostText(operation, 64) ?? 'web_tool';
    final safeType = _safeHostText(errorType, 64);
    final safeMessage = _safeHostText(serverMessage, 200);
    final capped = _capHostRetryAfter(retryAfter);
    final (cappedRetryAfter, retryAfterWasCapped) = capped;
    final message = statusCode == 401
        ? 'Host session expired (HTTP 401) — sign in again to use web tools'
        : _hostErrorSummary(safeOperation, statusCode, safeType, safeMessage);
    return HostWebToolError._(
      operation: safeOperation,
      statusCode: statusCode,
      errorType: safeType,
      serverMessage: safeMessage,
      retryAfter: cappedRetryAfter,
      retryAfterCapped: retryAfterCapped || retryAfterWasCapped,
      message: message,
    );
  }

  /// The tool surface which made the request (`web_fetch`, `web_search`, or
  /// `web_shell`).
  final String operation;

  /// The gateway HTTP status, or null for a local transport failure.
  final int? statusCode;

  /// The optional nested AIN `error.type`, bounded to 64 characters.
  final String? errorType;

  /// The optional safe host message, bounded to 200 characters.
  final String? serverMessage;

  /// Alias naming the safety guarantee at renderer call sites.
  String? get safeMessage => serverMessage;

  /// Parsed cooldown, already clamped to the shared 24-hour safety ceiling.
  final Duration? retryAfter;

  /// Whether the supplied cooldown exceeded the safety ceiling.
  final bool retryAfterCapped;
}

/// Tolerantly decodes legacy and nested AIN host error envelopes.
final class HostWebToolErrorDecoder {
  const HostWebToolErrorDecoder({
    DateTime Function()? clock,
    List<String> sensitiveValues = const [],
  }) : // Public option names stay stable while storage remains private.
       // ignore: prefer_initializing_formals
       _clock = clock,
       // ignore: prefer_initializing_formals
       _sensitiveValues = sensitiveValues;

  final DateTime Function()? _clock;
  final List<String> _sensitiveValues;

  /// Decodes [response] without exposing its body, including on malformed
  /// JSON and incorrectly typed fields.
  HostWebToolError decode({
    required String operation,
    required http.Response response,
  }) {
    Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on Object {
      decoded = null;
    }

    String? errorType;
    String? serverMessage;
    Object? nestedRetry;
    var hasNestedRetry = false;
    if (decoded is Map) {
      final error = decoded['error'];
      if (error is String) {
        serverMessage = error;
      } else if (error is Map) {
        // Keep the complete raw type until sensitive values have been
        // redacted; bounding first can expose a long secret's prefix.
        errorType = _asString(error['type']);
        // An untyped object is not an AIN error envelope. In particular, do
        // not promote arbitrary object contents to model-visible text.
        final hasTypedEnvelope =
            errorType != null &&
            _safeHostText(errorType, errorType.length) != null;
        if (hasTypedEnvelope) serverMessage = _asString(error['message']);
        if (error.containsKey('retry_after_s')) {
          nestedRetry = error['retry_after_s'];
          hasNestedRetry = true;
        }
      } else {
        serverMessage = _asString(decoded['message']);
      }
      if (error is! Map && error is! String) {
        serverMessage ??= _asString(decoded['message']);
      }
    }

    final headerRetry = parseRetryAfter(
      response.headers['retry-after'],
      now: _clock?.call(),
    );
    Duration? retryAfter = headerRetry;
    if (retryAfter == null && hasNestedRetry) {
      retryAfter = _parseNestedRetryAfter(nestedRetry);
    }
    final capped = _capHostRetryAfter(retryAfter);
    final (cappedRetryAfter, retryAfterWasCapped) = capped;
    return HostWebToolError(
      operation: operation,
      statusCode: response.statusCode,
      errorType: _redactSensitiveHostText(errorType, _sensitiveValues),
      serverMessage: _redactSensitiveHostText(serverMessage, _sensitiveValues),
      retryAfter: cappedRetryAfter,
      retryAfterCapped: retryAfterWasCapped,
    );
  }
}

Duration? _parseNestedRetryAfter(Object? value) {
  if (value is int) return parseRetryAfter(value.toString());
  if (value is! double ||
      !value.isFinite ||
      value != value.truncateToDouble()) {
    return null;
  }
  // JSON may widen a large integer to double. Saturate before fixed-point
  // conversion can become exponential or overflow Duration; the common cap
  // below still records this as a server delay clamped to 24 hours.
  if (value <= 0) return Duration.zero;
  if (value > _hostRetryAfterCap.inSeconds) {
    return _hostRetryAfterCap + const Duration(seconds: 1);
  }
  return parseRetryAfter(value.toStringAsFixed(0));
}

/// Renders a typed host failure without raw bodies or automatic retries.
String renderHostWebToolError(HostWebToolError error) {
  if (error.statusCode == 401) return error.message;
  final text = StringBuffer(error.message);
  if (error.statusCode == 429) {
    final retryAfter = error.retryAfter;
    if (retryAfter != null && retryAfter > Duration.zero) {
      text.write('; retry after ');
      if (error.retryAfterCapped) text.write('at least ');
      text.write(_formatHostRetryAfter(retryAfter));
      if (error.retryAfterCapped) text.write(' (capped)');
      text.write('; do not retry until then');
    }
  }
  text.write('.');
  return text.toString();
}

/// Shared renderer for host tools and shell adapters. A shell adapter can
/// override the operation to retain its `curl:`/`wget:` diagnostic prefix.
final class HostToolResultRenderer {
  const HostToolResultRenderer();

  String render(HostWebToolError error, {String? operation}) {
    if (operation == null || operation == error.operation) {
      return renderHostWebToolError(error);
    }
    return renderHostWebToolError(
      HostWebToolError(
        operation: operation,
        statusCode: error.statusCode,
        errorType: error.errorType,
        serverMessage: error.serverMessage,
        retryAfter: error.retryAfter,
        retryAfterCapped: error.retryAfterCapped,
      ),
    );
  }
}

String _hostErrorSummary(
  String operation,
  int? statusCode,
  String? errorType,
  String? serverMessage,
) {
  final category = statusCode == 429
      ? 'host rate limit'
      : 'host request failed';
  final status = statusCode == null ? '' : ' (HTTP $statusCode)';
  final details = <String>[
    if (errorType != 'rate_limited') ?errorType,
    ?serverMessage,
  ];
  return '$operation: $category$status'
      '${details.isEmpty ? '' : ': ${details.join(': ')}'}';
}

String _formatHostRetryAfter(Duration duration) {
  if (duration == _hostRetryAfterCap) return '24 hours';
  final seconds =
      duration.inSeconds +
      (duration.inMicroseconds % Duration.microsecondsPerSecond == 0 ? 0 : 1);
  return '$seconds second${seconds == 1 ? '' : 's'}';
}

DurationBoolPair _capHostRetryAfter(Duration? value) {
  if (value == null) return (null, false);
  if (value.isNegative) return (Duration.zero, false);
  if (value > _hostRetryAfterCap) return (_hostRetryAfterCap, true);
  return (value, false);
}

String? _redactSensitiveHostText(String? value, List<String> secrets) {
  if (value == null) return null;
  var text = value;
  for (final secret in secrets) {
    if (secret.isNotEmpty) text = text.replaceAll(secret, '[redacted]');
  }
  return text;
}

/// Strips Unicode Cc controls, bounds by code point, and redacts common
/// credential/userinfo shapes. It never receives or returns the raw body.
String? _safeHostText(Object? value, int maxLength) {
  if (value is! String) return null;
  final runes = value.runes
      .where((rune) => !(rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f)))
      .toList();
  var text = String.fromCharCodes(runes).trim();
  if (text.isEmpty) return null;
  // A stringified object is not a legacy string error message.
  if (text.startsWith('{') || text.startsWith('[')) return null;
  text = text.replaceAll(
    RegExp(r'Bearer\s+[^\s,;]+', caseSensitive: false),
    'Bearer [redacted]',
  );
  text = text.replaceAll(
    RegExp(
      r'(authorization|cookie|set-cookie|api[_-]?key|access[_-]?token|secret)'
      r'(\s*[:=]\s*)[^\s,;]+',
      caseSensitive: false,
    ),
    '[redacted credential]',
  );
  text = text.replaceAll(
    RegExp(r'(https?://)[^\s/@]+@', caseSensitive: false),
    r'$1[redacted]@',
  );
  return String.fromCharCodes(text.runes.take(maxLength));
}

/// Runs `web_search` through the host gateway: `POST {query, max_results}`
/// → Perplexity-shaped `{results: [{title, url, snippet, …}]}`.
Future<ToolExecutionResult> executeHostWebSearch(
  WebSearchConfig config, {
  required String query,
  required int count,
  CancelToken? cancelToken,
}) async {
  cancelToken?.throwIfCancelled();
  final Map<String, dynamic> response;
  try {
    response = await _postHostJson(
      config,
      config.hostSearchUrl!,
      {'query': query, 'max_results': count},
      cancelToken,
      operation: 'web_search',
    );
  } on HostWebToolError catch (error) {
    if (error.statusCode == 429) {
      return ToolExecutionResult.text(renderHostWebToolError(error));
    }
    rethrow;
  }
  final results = response['results'];
  if (results is! List) {
    throw StateError('Host web search returned no results array');
  }
  final sources = <WebSearchSource>[
    for (final entry in results)
      if (entry is Map && entry['url'] is String)
        WebSearchSource(
          title: _asString(entry['title'])?.trim().isNotEmpty == true
              ? _asString(entry['title'])!
              : entry['url'] as String,
          url: entry['url'] as String,
          snippet: _asString(entry['snippet']),
        ),
  ];
  final searchResponse = WebSearchResponse(provider: 'host', sources: sources);
  if (!searchResponse.hasRenderableContent) {
    return ToolExecutionResult.text('No results found for: $query');
  }
  return ToolExecutionResult.text(formatWebSearchResults(searchResponse));
}

/// Runs `web_fetch` through the host gateway: `POST {url}` →
/// `{url, content_type, title?, truncated, body}` — the body is RAW
/// HTML/text (server-side SSRF guards, no browser fetch); the stock
/// renderer (HTML→markdown, text passthrough, caps) applies unchanged.
Future<ToolExecutionResult> executeHostWebFetch(
  WebSearchConfig config,
  Uri uri,
  CancelToken? cancelToken,
) async {
  cancelToken?.throwIfCancelled();
  final Map<String, dynamic> response;
  try {
    response = await _postHostJson(
      config,
      config.hostFetchUrl!,
      {'url': uri.toString()},
      cancelToken,
      operation: 'web_fetch',
    );
  } on HostWebToolError catch (error) {
    if (error.statusCode == 429) {
      return ToolExecutionResult.text(renderHostWebToolError(error));
    }
    rethrow;
  }
  final finalUrl = Uri.tryParse(_asString(response['url']) ?? '') ?? uri;
  final page = WebPage(
    url: uri,
    finalUrl: finalUrl,
    statusCode: 200,
    contentType: (_asString(response['content_type']) ?? '')
        .split(';')
        .first
        .trim()
        .toLowerCase(),
    body: _asString(response['body']) ?? '',
    truncated: response['truncated'] == true,
  );
  return ToolExecutionResult.text(renderWebPageForHost(page, config));
}

/// Tolerant string read for host payloads (ai-teammate review): a
/// malformed-but-200 body (`"snippet": 42`) degrades the field instead of
/// crashing the tool with a raw cast TypeError.
String? _asString(Object? value) => value is String ? value : null;

/// One POST to the host fetch endpoint for a gh-2555 FULL capture
/// (`{url, full}` payload). Shares `_postHostJson`'s error contract
/// verbatim — host failures (502 + reason, 401 expired session, 429 rate
/// limit) surface exactly like the stock fetch path's, and nothing is
/// stored on any failure.
Future<Map<String, dynamic>> postHostFullCaptureJson(
  WebSearchConfig config,
  Map<String, Object?> payload,
  CancelToken? cancelToken,
) => _postHostJson(
  config,
  config.hostFetchUrl!,
  payload,
  cancelToken,
  operation: 'web_fetch',
);

/// One POST to the host endpoint with the live bridged Bearer, decoding
/// the JSON body. The unversioned request bytes and headers intentionally
/// remain unchanged for legacy AIN compatibility.
Future<Map<String, dynamic>> _postHostJson(
  WebSearchConfig config,
  Uri endpoint,
  Map<String, Object?> payload,
  CancelToken? cancelToken, {
  required String operation,
}) async {
  final base = config.httpClient ?? http.Client();
  final token = config.hostBearerToken?.call() ?? '';
  try {
    final response = await base
        .post(
          endpoint,
          headers: {
            'content-type': 'application/json',
            'accept': 'application/json',
            if (token.isNotEmpty) 'authorization': 'Bearer $token',
          },
          body: jsonEncode(payload),
        )
        .timeout(config.timeout);
    cancelToken?.throwIfCancelled();
    if (response.statusCode != 200) {
      throw HostWebToolErrorDecoder(
        sensitiveValues: token.isEmpty ? const [] : [token],
      ).decode(operation: operation, response: response);
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map<String, dynamic>) {
      throw StateError('Host web tool returned a non-object response');
    }
    return decoded;
  } on TimeoutException {
    throw HostWebToolError(
      operation: operation,
      statusCode: 504,
      errorType: 'timeout',
      serverMessage: 'Host web tool request timed out',
    );
  } on http.ClientException catch (error) {
    throw HostWebToolError(
      operation: operation,
      statusCode: null,
      serverMessage: _redactSensitiveHostText(error.message, [
        if (token.isNotEmpty) token,
      ]),
    );
  } finally {
    if (config.httpClient == null) base.close();
  }
}
