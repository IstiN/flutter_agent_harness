/// Host HTTP relay V1 (gh-2524 addendum 10): one bounded, single-hop GET
/// through the configured host web-fetch endpoint. This library never
/// contacts the target directly and never downgrades to the legacy relay.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../cancel_token.dart';
import 'host_gateway.dart';
import 'web_search_tool.dart';

export 'host_gateway.dart'
    show
        HostWebToolError,
        HostWebToolErrorDecoder,
        HostToolResultRenderer,
        renderHostWebToolError;

const _hostShellMaxBytes = 1024 * 1024;
const _hostShellMaxTimeout = Duration(seconds: 120);
const _hostShellOperation = 'web_shell';
const _canonicalRequestHeaders = {
  'user-agent': 'User-Agent',
  'accept': 'Accept',
  'accept-language': 'Accept-Language',
};
const _responseHeaderNames = {'content-type', 'last-modified', 'location'};

/// A fully bounded single-hop host GET plan.
final class HostShellHttpRequest {
  const HostShellHttpRequest({
    required this.url,
    required this.headers,
    required this.timeout,
    required this.maxBytes,
  });

  final Uri url;
  final Map<String, String> headers;
  final Duration timeout;
  final int maxBytes;
}

/// The validated origin response carried by an HTTP 200 V1 gateway reply.
final class HostShellHttpResponse {
  const HostShellHttpResponse({
    required this.status,
    required this.finalUrl,
    required this.redirects,
    required this.contentType,
    required this.headers,
    required this.body,
    required this.truncated,
    required this.bodyBytes,
  });

  final int status;
  final Uri finalUrl;
  final int redirects;
  final String contentType;
  final Map<String, String> headers;
  final String body;
  final bool truncated;
  final int bodyBytes;
}

/// Executes one V1 GET plan against `config.hostFetchUrl`.
///
/// The requested timeout is both transmitted as `timeout_ms` and applied to
/// the gateway POST. Cancellation is cooperative through [cancelToken].
Future<HostShellHttpResponse> executeHostShellHttpV1(
  WebSearchConfig config,
  HostShellHttpRequest request, {
  CancelToken? cancelToken,
}) async {
  cancelToken?.throwIfCancelled();
  final endpoint = _requiredHostEndpoint(config);
  final timeoutMs = _validatedTimeoutMs(request.timeout);
  _validateMaxBytes(request.maxBytes);
  _validateRequestUrl(request.url);
  _validateNetworkGate(config, request.url);
  final payload = _v1RequestPayload(
    request,
    _canonicalizeRequestHeaders(request.headers),
    timeoutMs,
  );
  final base = config.httpClient ?? http.Client();
  try {
    cancelToken?.throwIfCancelled();
    // Resolve the bridged credential at call time, never at profile build.
    final token = config.hostBearerToken?.call() ?? '';
    final response = await _postV1(
      base,
      endpoint,
      payload,
      token,
      timeoutMs,
      cancelToken,
    );
    cancelToken?.throwIfCancelled();
    return _decodeV1Response(response, request, token);
  } on TimeoutException {
    throw HostWebToolError(
      operation: _hostShellOperation,
      statusCode: 504,
      errorType: 'timeout',
      serverMessage: 'host web-shell request timed out',
    );
  } on http.ClientException {
    throw HostWebToolError(
      operation: _hostShellOperation,
      statusCode: 502,
      errorType: 'protocol_error',
      serverMessage: 'host web-shell transport failure',
    );
  } finally {
    if (config.httpClient == null) base.close();
  }
}

Uri _requiredHostEndpoint(WebSearchConfig config) {
  final endpoint = config.hostFetchUrl;
  if (endpoint == null) {
    throw _requestError('host web-shell endpoint is not configured');
  }
  return endpoint;
}

int _validatedTimeoutMs(Duration timeout) {
  final timeoutMs = timeout.inMilliseconds;
  if (timeout <= Duration.zero ||
      timeout > _hostShellMaxTimeout ||
      timeoutMs <= 0) {
    throw _requestError('invalid host web-shell timeout');
  }
  return timeoutMs;
}

void _validateMaxBytes(int maxBytes) {
  if (maxBytes <= 0 || maxBytes > _hostShellMaxBytes) {
    throw _requestError('invalid host web-shell byte limit');
  }
}

void _validateNetworkGate(WebSearchConfig config, Uri url) {
  final denial = config.networkGate?.denialFor(url);
  if (denial != null) {
    throw HostWebToolError(
      operation: _hostShellOperation,
      statusCode: 400,
      errorType: 'ssrf',
      serverMessage: denial,
    );
  }
}

Map<String, Object?> _v1RequestPayload(
  HostShellHttpRequest request,
  Map<String, String> headers,
  int timeoutMs,
) => {
  'v': 1,
  'url': request.url.toString(),
  'method': 'GET',
  'headers': headers,
  'follow_redirects': false,
  'timeout_ms': timeoutMs,
  'max_bytes': request.maxBytes,
};

Future<http.Response> _postV1(
  http.Client client,
  Uri endpoint,
  Map<String, Object?> payload,
  String token,
  int timeoutMs,
  CancelToken? cancelToken,
) => cancellable(
  cancelToken,
  () => client
      .post(
        endpoint,
        headers: {
          'content-type': 'application/json',
          'accept': 'application/json',
          // Live AIN PR150 spelling: one I after A.
          'X-AIN-Host-Http': '1',
          if (token.isNotEmpty) 'authorization': 'Bearer $token',
        },
        body: jsonEncode(payload),
      )
      .timeout(Duration(milliseconds: timeoutMs)),
);

HostShellHttpResponse _decodeV1Response(
  http.Response response,
  HostShellHttpRequest request,
  String token,
) {
  if (response.statusCode != 200) {
    throw HostWebToolErrorDecoder(
      sensitiveValues: token.isEmpty ? const [] : [token],
    ).decode(operation: _hostShellOperation, response: response);
  }
  return _decodeSuccess(response, request);
}

HostShellHttpResponse _decodeSuccess(
  http.Response response,
  HostShellHttpRequest request,
) {
  final decoded = _decodeSuccessEnvelope(response.body);
  final status = _decodeOriginStatus(decoded['status']);
  _validateFinalUrl(decoded['final_url'], request.url);
  _validateRedirects(decoded['redirects']);
  final contentType = _decodeContentType(decoded['content_type']);
  final responseHeaders = _decodeResponseHeaders(decoded['headers']);
  _validateContentTypeHeader(responseHeaders, contentType);
  final body = _decodeResponseBody(decoded['body']);
  // Live AIN omits the origin Content-Type for empty 302/204 responses and
  // synthesizes top-level text/plain for a headerless nonempty body.
  _validateBodyContentType(contentType, body);
  _validateNotTruncated(decoded['truncated']);
  final declaredBodyBytes = _decodeDeclaredBodyBytes(decoded['body_bytes']);
  final actualBodyBytes = _validateBodyBytes(
    body,
    declaredBodyBytes,
    request.maxBytes,
  );

  return HostShellHttpResponse(
    status: status,
    finalUrl: request.url,
    redirects: 0,
    contentType: contentType,
    headers: Map<String, String>.unmodifiable(responseHeaders),
    body: body,
    truncated: false,
    bodyBytes: actualBodyBytes,
  );
}

Map<dynamic, dynamic> _decodeSuccessEnvelope(String source) {
  final Object? decoded;
  try {
    decoded = jsonDecode(source);
  } on Object {
    throw _invalidResponse();
  }
  if (decoded is! Map<dynamic, dynamic>) throw _invalidResponse();
  if (decoded['v'] is! int || decoded['v'] != 1) throw _invalidResponse();
  return decoded;
}

int _decodeOriginStatus(Object? value) {
  if (value is! int || value < 100 || value > 599) {
    throw _invalidResponse();
  }
  return value;
}

void _validateFinalUrl(Object? value, Uri requestUrl) {
  if (value is! String || value != requestUrl.toString()) {
    throw _invalidResponse();
  }
}

void _validateRedirects(Object? value) {
  if (value is! int || value != 0) throw _invalidResponse();
}

String _decodeContentType(Object? value) {
  if (value is! String || value.length > 200 || _hasControls(value)) {
    throw _invalidResponse();
  }
  return value.split(';').first.trim().toLowerCase();
}

void _validateContentTypeHeader(
  Map<String, String> headers,
  String contentType,
) {
  final rawHeaderContentType = headers['content-type'];
  if (rawHeaderContentType == null) return;
  final headerContentType = rawHeaderContentType
      .split(';')
      .first
      .trim()
      .toLowerCase();
  if (headerContentType != contentType) throw _invalidResponse();
}

String _decodeResponseBody(Object? value) {
  if (value is! String || _hasUnpairedSurrogates(value)) {
    throw _invalidResponse();
  }
  return value;
}

void _validateBodyContentType(String contentType, String body) {
  if (contentType.isEmpty) {
    if (body.isNotEmpty) throw _invalidResponse();
  } else if (!_isV1TextContentType(contentType)) {
    throw _invalidResponse();
  }
}

void _validateNotTruncated(Object? value) {
  if (value is! bool || value) throw _invalidResponse();
}

int _decodeDeclaredBodyBytes(Object? value) {
  if (value is! int || value < 0) throw _invalidResponse();
  return value;
}

int _validateBodyBytes(String body, int declaredBytes, int maxBytes) {
  // Avoid an unnecessary second large allocation for obviously over-cap text.
  if (body.length > maxBytes) throw _invalidResponse();
  final actualBytes = utf8.encode(body).length;
  if (actualBytes != declaredBytes ||
      actualBytes > maxBytes ||
      actualBytes > _hostShellMaxBytes) {
    throw _invalidResponse();
  }
  return actualBytes;
}

Map<String, String> _decodeResponseHeaders(Object? value) {
  if (value is! Map || value.length > _responseHeaderNames.length) {
    throw _invalidResponse();
  }
  final headers = <String, String>{};
  for (final entry in value.entries) {
    final name = _decodeResponseHeaderName(entry.key);
    headers[name] = _decodeResponseHeaderValue(name, entry.value);
  }
  return headers;
}

String _decodeResponseHeaderName(Object? value) {
  if (value is! String || !_responseHeaderNames.contains(value)) {
    throw _invalidResponse();
  }
  return value;
}

String _decodeResponseHeaderValue(String name, Object? value) {
  if (value is! String) throw _invalidResponse();
  if (name == 'location') {
    _validateRedirectLocation(value);
  } else {
    _validateStandardResponseHeader(value);
  }
  return value;
}

void _validateRedirectLocation(String value) {
  if (utf8.encode(value).length > 2048 ||
      _hasControls(value) ||
      _hasUnpairedSurrogates(value)) {
    throw HostWebToolError(
      operation: _hostShellOperation,
      statusCode: 502,
      errorType: 'protocol_error',
      serverMessage: 'invalid redirect location',
    );
  }
}

void _validateStandardResponseHeader(String value) {
  if (value.length > 2048 ||
      _hasControls(value) ||
      _hasUnpairedSurrogates(value)) {
    throw _invalidResponse();
  }
}

Map<String, String> _canonicalizeRequestHeaders(Map<String, String> input) {
  final result = <String, String>{};
  final headerName = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$");
  for (final entry in input.entries) {
    final lower = entry.key.toLowerCase();
    final canonical = _canonicalRequestHeaders[lower];
    if (!headerName.hasMatch(entry.key) || canonical == null) {
      throw _requestError('unsupported host web-shell request header');
    }
    if (result.containsKey(canonical)) {
      throw _requestError('duplicate host web-shell request header');
    }
    if (_hasControls(entry.value)) {
      throw _requestError('invalid host web-shell request header value');
    }
    result[canonical] = entry.value;
  }
  return result;
}

void _validateRequestUrl(Uri uri) {
  final text = uri.toString();
  if ((uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      _hasControls(text)) {
    throw HostWebToolError(
      operation: _hostShellOperation,
      statusCode: 400,
      errorType: 'invalid_url',
      serverMessage: 'invalid host web-shell URL',
    );
  }
}

bool _isV1TextContentType(String value) {
  if (RegExp(r'^text/[a-z0-9!#$&^_.+-]+$').hasMatch(value)) return true;
  return const {
    'application/xhtml+xml',
    'application/json',
    'application/xml',
    'application/yaml',
    'application/javascript',
    'application/x-javascript',
  }.contains(value);
}

bool _hasControls(String value) =>
    value.runes.any((rune) => rune <= 0x1f || (rune >= 0x7f && rune <= 0x9f));

bool _hasUnpairedSurrogates(String value) {
  for (var i = 0; i < value.length; i++) {
    final unit = value.codeUnitAt(i);
    if (_isHighSurrogate(unit)) {
      if (!_hasLowSurrogateAt(value, i + 1)) return true;
      i++;
    } else if (_isLowSurrogate(unit)) {
      return true;
    }
  }
  return false;
}

bool _isHighSurrogate(int unit) => unit >= 0xd800 && unit <= 0xdbff;

bool _isLowSurrogate(int unit) => unit >= 0xdc00 && unit <= 0xdfff;

bool _hasLowSurrogateAt(String value, int index) =>
    index < value.length && _isLowSurrogate(value.codeUnitAt(index));

HostWebToolError _requestError(String message) => HostWebToolError(
  operation: _hostShellOperation,
  statusCode: 400,
  errorType: 'protocol_error',
  serverMessage: message,
);

HostWebToolError _invalidResponse() => HostWebToolError(
  operation: _hostShellOperation,
  statusCode: 502,
  errorType: 'protocol_error',
  serverMessage: 'invalid host web-shell protocol response',
);
