/// CodeMie authentication helpers: browser-based SSO (`/v1/auth/login/<port>`
/// redirects to a localhost callback with a base64 token carrying session
/// cookies) and JWT Bearer authorization. The CodeMie API accepts auth either
/// via the FULL cookie string (sent as a `Cookie:` header) from SSO, or via
/// an `Authorization: Bearer <jwt>` header for headless/CI use. The chat
/// traffic rides the standard openai-completions adapter: SSO uses a `cookie:`
/// model header that suppresses the default `authorization` header, while JWT
/// uses the adapter's regular Bearer auth path.
///
/// Pure Dart (no `dart:io`); the localhost callback server lives in
/// `lib/src/cli/codemie_sso_server.dart` (exported from `lib/io.dart`).
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../exceptions.dart';
import 'provider_common.dart' show authExpiredProvider;

/// The hosted CodeMie default (an on-prem org URL can always be typed).
const defaultCodeMieBaseUrl = 'https://codemie.lab.epam.com';

/// The `x-codemie-project` header name — the CodeMie backend attributes
/// every model request (billing, budget limits) to the project this header
/// names. A MISSING (or non-Latin-1) header falls back to the user's
/// DEFAULT project (codemie-code `header-injection.plugin.ts`, issue
/// #1941): requests without it bill the wrong project even though the UI
/// shows another one selected.
const codeMieProjectHeader = 'x-codemie-project';

/// The `x-codemie-client` header name — the CodeMie gateway picks the
/// BUDGET a request bills by this header (issue #2426): a request WITHOUT
/// it lands in the user's PERSONAL budget and dies with
/// `429 ExceededBudget` once personal spend is exhausted, even though the
/// client's org/app budget has headroom. A server quirk, not rate
/// limiting — the structured 429 decode and the queue cooldown keep
/// working unchanged.
const codeMieClientHeader = 'x-codemie-client';

/// The client identity sent as [codeMieClientHeader]: the value a CodeMie
/// org registers its client/app budget against (issue #2426). ASCII by
/// contract (`package:http` rejects non-Latin-1 header values).
const codeMieClient = 'flutter-agent-harness';

/// The environment variable carrying the per-deployment [codeMieClient]
/// override (issue #2426 review): orgs whose gateway attributes budgets to
/// a different registered client id set it instead of patching the
/// constant. CLI: process environment; app: `.env`.
const codeMieClientOverrideEnvVar = 'CODEMIE_CLIENT_ID';

/// Deployment override for [codeMieClient] — resolved by the host ONCE at
/// startup via [resolveCodeMieClientOverride] and stored here (same pattern
/// as `providerFilterEnvOverride`: lib/ stays dart:io-free, web hosts with
/// no process-env concept keep null). Null (the default) keeps
/// [codeMieClient]; tests may set it directly (reset afterwards).
String? codeMieClientOverride;

/// Folds the `CODEMIE_CLIENT_ID` deployment override out of [env]: the
/// TRIMMED value when present and non-empty, null otherwise. A blank value
/// must never blank the header — the gateway would lose the budget
/// attribution entirely (the header-less-request 429 is the bug being
/// fixed, issue #2426).
String? resolveCodeMieClientOverride(Map<String, String> env) {
  final value = env[codeMieClientOverrideEnvVar]?.trim();
  return value == null || value.isEmpty ? null : value;
}

/// The always-on CodeMie request headers (issue #2426): EVERY request to a
/// CodeMie endpoint starts from this map — chat rides it through the
/// openai-completions defaults slot (URL-gated by [isCodeMieBaseUrl]),
/// the fetch family spreads it into its per-call header maps. The client
/// value resolves [codeMieClientOverride] first (deployment adaptation,
/// issue #2426 review), falling back to the [codeMieClient] constant. The
/// merge order (defaults → `Model.headers` → options) keeps an explicit
/// user entry of the same name winning; the canonical name is lowercase
/// (the merge is case-sensitive by map key — E5).
Map<String, String> get codeMieRequestHeaders => {
  codeMieClientHeader: codeMieClientOverride ?? codeMieClient,
};

/// Normalizes an organization URL to the API base:
/// `https://host` → `https://host/code-assistant-api` (idempotent).
String codeMieApiBase(String rawUrl) {
  var base = rawUrl.trim().replaceAll(RegExp(r'/+$'), '');
  if (!RegExp(
    r'/code-assistant-api(/|$)',
    caseSensitive: false,
  ).hasMatch(base)) {
    base = '$base/code-assistant-api';
  }
  return base;
}

/// The SSO login URL embedding the local callback [port] — the organization
/// redirects to `http://localhost:<port>/?token=...` after the browser login.
String buildCodeMieSsoUrl(String codeMieUrl, int port) =>
    '${codeMieApiBase(codeMieUrl)}/v1/auth/login/$port';

/// True when [baseUrl] points at a CodeMie API endpoint
/// (`<org>/code-assistant-api[/v1]`).
bool isCodeMieBaseUrl(String baseUrl) =>
    RegExp(r'/code-assistant-api(/|$)', caseSensitive: false).hasMatch(baseUrl);

/// The inverse of the stored provider base URL:
/// `<org>/code-assistant-api/v1` → `<org>` — the bare organization URL the
/// SSO flow needs (re-login from the provider editor).
String codeMieOrgUrl(String baseUrl) => baseUrl.trim().replaceFirst(
  RegExp(r'/code-assistant-api(/v1)?/?$', caseSensitive: false),
  '',
);

/// Which credential form a CodeMie browser login produced (gh-2795): the
/// upstream contract (`codemie-code@68c97aa6`) accepts BOTH cookie and Bearer
/// JWT browser sessions — the deployment, not the client, decides which one
/// is live.
enum CodeMieAuthType { cookie, jwt }

/// The typed result of a CodeMie browser login (gh-2795): either a full
/// cookie jar or a raw Bearer JWT — never a silent mix of both. Both
/// variants carry [authType], [storedAt] and the host/API origin so a newer
/// login replaces the stale credential deliberately and an account /
/// environment cannot be mixed accidentally.
sealed class CodeMieBrowserCredentials {
  const CodeMieBrowserCredentials({required this.apiUrl, this.storedAt = 0});

  /// The API base (`<org>/code-assistant-api`).
  final String apiUrl;

  /// Construction stamp in ms epoch; 0 = not recorded (the const default
  /// for literal instances). [storedAtMs] is the effective ordering value.
  final int storedAt;

  /// The effective construction stamp: [storedAt] when recorded, "now"
  /// otherwise (a lazily-stamped literal never orders older than itself).
  int get storedAtMs =>
      storedAt > 0 ? storedAt : DateTime.now().millisecondsSinceEpoch;

  /// Which form this credential authenticates with.
  CodeMieAuthType get authType;

  /// Real expiry in ms epoch, or null when locally UNKNOWABLE (gh-2795,
  /// upstream bcdf67a1): an opaque cookie-only session has no locally
  /// knowable lifetime — no synthetic 24h value is invented. A real `exp`
  /// (from a `codemie_access_token` cookie or a standalone JWT) is enforced.
  int? get expiresAt;

  /// Whether the credentials are past a REAL, decodable [expiresAt]. Unknown
  /// expiry is never locally fatal — the server rejection stays authoritative.
  bool get isExpired {
    final at = expiresAt;
    return at != null && DateTime.now().millisecondsSinceEpoch > at;
  }
}

/// The cookie variant of the browser login result: the complete sanitized
/// cookie jar, sent as one `Cookie:` header. A cookie value is never
/// reparented into `Authorization: Bearer` merely because it looks like a
/// JWT (gh-2795 AC2).
final class CodeMieCookieCredentials extends CodeMieBrowserCredentials {
  const CodeMieCookieCredentials({
    required this.cookies,
    required super.apiUrl,
    this._expiresAt,
    super.storedAt,
  });

  /// The session cookies from the callback token.
  final Map<String, String> cookies;

  /// An explicit expiry override (ms epoch); null derives the expiry from
  /// the jar's JWT cookies ([deriveCodeMieExpiresAt]) — null result = the
  /// jar is opaque and its expiry is locally unknown. A legacy synthetic
  /// value (e.g. the old 24h fallback, or `0`) rides the override verbatim.
  final int? _expiresAt;

  @override
  int? get expiresAt => _expiresAt ?? deriveCodeMieExpiresAt(cookies);

  @override
  CodeMieAuthType get authType => CodeMieAuthType.cookie;

  /// The full cookie string (`key=value;key=value`) used for Cookie-header
  /// authentication against the CodeMie API. All cookies from the SSO
  /// callback are joined — the CodeMie API expects the complete cookie jar,
  /// not a single Bearer JWT.
  String get authToken =>
      cookies.entries.map((e) => '${e.key}=${e.value}').join(';');
}

/// Back-compat name of [CodeMieCookieCredentials] — the SSO flow's original
/// (cookie-only) result type. Existing callers and persisted configs keep
/// working; `expiresAt` became nullable with gh-2795 (unknown ≠ expired).
typedef CodeMieSsoCredentials = CodeMieCookieCredentials;

/// The JWT variant of the browser login result: the raw Bearer token
/// WITHOUT the callback's optional `Bearer ` prefix (upstream 68c97aa6),
/// riding the existing JWT path (project/model/chat via
/// `Authorization: Bearer`).
final class CodeMieJwtCredentials extends CodeMieBrowserCredentials {
  const CodeMieJwtCredentials({
    required this.jwtToken,
    required super.apiUrl,
    super.storedAt,
  });

  /// The raw Bearer JWT, prefix stripped.
  final String jwtToken;

  @override
  CodeMieAuthType get authType => CodeMieAuthType.jwt;

  @override
  int? get expiresAt => codeMieJwtExpiresAtMs(jwtToken);
}

/// The decoded CodeMie browser callback payload (gh-2795): a `cookies`
/// object and/or an `authorization` JWT — one of the two must be present,
/// otherwise the decoder throws [FormatException].
final class CodeMieSsoCallback {
  const CodeMieSsoCallback({this.cookies = const {}, this.authorization});

  /// The sanitized cookie jar (empty when the callback carried none).
  final Map<String, String> cookies;

  /// The raw JWT with any case-insensitive `Bearer ` prefix stripped
  /// (null when the callback carried none).
  final String? authorization;

  bool get hasCookies => cookies.isNotEmpty;

  bool get hasAuthorization =>
      authorization != null && authorization!.isNotEmpty;
}

/// Strips one optional case-insensitive `Bearer ` prefix (upstream
/// sso.auth.ts); trims the rest. Returns null for a blank value.
String? _stripCodeMieBearerPrefix(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.length > 7 &&
      trimmed.substring(0, 7).toLowerCase() == 'bearer ') {
    final rest = trimmed.substring(7).trim();
    return rest.isEmpty ? null : rest;
  }
  return trimmed;
}

/// True when a cookie name/value can ride an HTTP header safely: non-empty
/// (name only) and free of control characters (RFC 9110 field-value rejects
/// them; `package:http` would throw at request time).
bool _isSafeCookiePart(String value, {required bool isName}) {
  if (isName && value.isEmpty) return false;
  for (final rune in value.runes) {
    if (rune < 0x20 || rune == 0x7f) return false;
  }
  return true;
}

/// Decodes the browser callback `token`/`auth`/`data` parameter: base64 JSON
/// carrying a `cookies` object and/or an `authorization` JWT (upstream
/// aliases, gh-2795). Any case-insensitive `Bearer ` prefix is stripped from
/// the JWT. Cookies with empty/control-character names or control-character
/// values are dropped (they cannot ride a header). Throws [FormatException]
/// on any malformed shape or when neither usable form is present.
CodeMieSsoCallback decodeCodeMieBrowserCallback(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(base64.decode(base64.normalize(raw))));
  } on Object {
    throw const FormatException('CodeMie SSO token is not base64 JSON');
  }
  if (decoded is! Map) {
    throw const FormatException('CodeMie SSO token is not an object');
  }
  final cookiesRaw = decoded['cookies'];
  final cookies = cookiesRaw is Map
      ? <String, String>{
          for (final entry in cookiesRaw.entries)
            if (entry.value is String &&
                _isSafeCookiePart(entry.key.toString(), isName: true) &&
                _isSafeCookiePart(entry.value as String, isName: false))
              entry.key.toString(): entry.value as String,
        }
      : const <String, String>{};
  final authorizationRaw = decoded['authorization'];
  final authorization = authorizationRaw is String
      ? _stripCodeMieBearerPrefix(authorizationRaw)
      : null;
  if (cookies.isEmpty && (authorization == null || authorization.isEmpty)) {
    throw const FormatException(
      'CodeMie SSO callback carries neither cookies nor an authorization '
      'token',
    );
  }
  return CodeMieSsoCallback(cookies: cookies, authorization: authorization);
}

/// The cookie-only view of the callback token (legacy contract): base64 JSON
/// with a `cookies` object. Throws [FormatException] on any malformed shape
/// or a JWT-only callback (use [decodeCodeMieBrowserCallback] for the full
/// gh-2795 contract).
Map<String, String> decodeCodeMieSsoToken(String raw) {
  final callback = decodeCodeMieBrowserCallback(raw);
  if (!callback.hasCookies) {
    throw const FormatException('CodeMie SSO token has no cookies');
  }
  return callback.cookies;
}

/// The expiry (ms epoch) of the first JWT cookie's `exp` claim, or null when
/// no cookie carries a decodable one — cookie-only sessions such as
/// `_oauth2_proxy` have NO locally knowable expiry (gh-2795, upstream
/// bcdf67a1): the previous synthetic 24h fallback invented lifetime the
/// server never promised. A real `exp` is still enforced.
int? deriveCodeMieExpiresAt(Map<String, String> cookies) {
  for (final value in cookies.values) {
    final expiresAt = _codeMieJwtExpMs(value);
    if (expiresAt != null) return expiresAt;
  }
  return null;
}

/// Extracts the `exp` claim from [value] when it is a JWT, or null otherwise.
int? _codeMieJwtExpMs(String value) {
  final trimmed = value.trim();
  if (trimmed.contains(';')) return null;
  final parts = trimmed.split('.');
  if (parts.length != 3) return null;
  try {
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (payload is Map && payload['exp'] is int) {
      return (payload['exp'] as int) * 1000;
    }
  } on Object {
    // Not a decodable JWT.
  }
  return null;
}

/// Parses a CodeMie cookie string (`k=v; k=v`) and checks whether the
/// access-token JWT is past its `exp` claim. A jar with NO decodable `exp`
/// is NOT expired — an opaque cookie-only session has unknown local expiry
/// and is attempted until the server rejects it (gh-2795 AC4). An empty or
/// unparseable header counts as expired: there is nothing to attempt.
bool codeMieCookieExpired(String cookie) {
  try {
    if (cookie.trim().isEmpty) return true;
    final cookies = <String, String>{};
    for (final part in cookie.split(';')) {
      final trimmed = part.trim();
      if (trimmed.isEmpty) continue;
      final eq = trimmed.indexOf('=');
      if (eq <= 0) continue;
      cookies[trimmed.substring(0, eq)] = trimmed.substring(eq + 1);
    }
    final expiresAt = deriveCodeMieExpiresAt(cookies);
    if (expiresAt == null) return false;
    return DateTime.now().millisecondsSinceEpoch > expiresAt;
  } on Object {
    return true;
  }
}

/// True when [token] looks like a JWT (`header.payload.signature`). This is a
/// shallow format check; [codeMieJwtExpired] validates the payload too.
/// Cookie strings (`k=v; k=v`) are rejected because they can also contain
/// dots and split into three parts. JWT padding (`=`) is allowed and
/// normalized during decoding.
bool isCodeMieJwtToken(String token) {
  final trimmed = token.trim();
  if (trimmed.isEmpty) return false;
  // Cookie-auth strings always contain `;`; a raw JWT never does.
  if (trimmed.contains(';')) return false;
  final parts = trimmed.split('.');
  if (parts.length != 3 || parts.any((p) => p.isEmpty)) return false;
  // Validate that the header decodes as base64url JSON.
  try {
    final header = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[0]))),
    );
    return header is Map;
  } on Object {
    return false;
  }
}

/// The expiry (ms epoch) of a CodeMie JWT Bearer token's `exp` claim, or null
/// when the token is malformed or has no `exp`.
int? codeMieJwtExpiresAtMs(String token) {
  final parts = token.trim().split('.');
  if (parts.length != 3) return null;
  try {
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (payload is Map && payload['exp'] is int) {
      return (payload['exp'] as int) * 1000;
    }
  } on Object {
    // Malformed JWT payload.
  }
  return null;
}

/// Whether a CodeMie JWT Bearer token is past its `exp` claim. Tokens without
/// an `exp` claim are treated as non-expired.
bool codeMieJwtExpired(String token) {
  final expiresAt = codeMieJwtExpiresAtMs(token);
  if (expiresAt == null) return false;
  return DateTime.now().millisecondsSinceEpoch > expiresAt;
}

/// True when [body] looks like a JSON payload (leading `{` or `[` after
/// whitespace) — the `/v1/user` acceptance probe's minimal shape check.
bool _looksLikeJsonBody(String body) {
  final trimmed = body.trimLeft();
  return trimmed.startsWith('{') || trimmed.startsWith('[');
}

/// Resolves a decoded browser callback into the ONE credential the
/// deployment accepts (gh-2795 AC3, upstream 68c97aa6):
///
/// - a JWT-only callback follows the JWT variant without any request;
/// - a cookie-only callback follows the cookie variant without any request;
/// - when BOTH forms arrive, the cookies are offered first but only after a
///   bounded `/v1/user` acceptance check with redirects disabled: a non-2xx,
///   redirect, HTML login page, or non-JSON response selects the JWT
///   alternative; a NETWORK failure (transport error, timeout) is not an
///   authoritative rejection and keeps the cookie offer.
///
/// [storedAt] stamps the resolved credential (0 = unstamped).
///
/// [probeTimeout] bounds EACH leg of the acceptance probe — the request
/// (connection + response headers) AND the body read (gh-2795 review: a
/// gateway that answers headers and stalls the body must not hang the
/// whole `/provider codemie sso` completion). A fired timeout rides the
/// transport-error path: the cookies are kept, not rejected.
Future<CodeMieBrowserCredentials> resolveCodeMieBrowserCredentials({
  required Map<String, String> cookies,
  required String? authorization,
  required String apiUrl,
  int? storedAt,
  Duration probeTimeout = const Duration(seconds: 30),
  http.Client? client,
}) async {
  final stamp = storedAt ?? 0;
  final jwt = (authorization == null || authorization.isEmpty)
      ? null
      : authorization;
  if (jwt != null && cookies.isEmpty) {
    return CodeMieJwtCredentials(
      jwtToken: jwt,
      apiUrl: apiUrl,
      storedAt: stamp,
    );
  }
  final cookieCredentials = CodeMieCookieCredentials(
    cookies: cookies,
    apiUrl: apiUrl,
    expiresAt: deriveCodeMieExpiresAt(cookies),
    storedAt: stamp,
  );
  if (jwt == null) return cookieCredentials;
  final httpClient = client ?? http.Client();
  final ownsClient = client == null;
  try {
    final request = http.Request('GET', Uri.parse('$apiUrl/v1/user'))
      ..followRedirects = false
      ..headers.addAll({
        ...codeMieRequestHeaders,
        'cookie': cookieCredentials.authToken,
      });
    final response = await httpClient.send(request).timeout(probeTimeout);
    // The body read is bounded too (gh-2795 review): headers-only answers
    // with a stalled stream resolve through the same transport path.
    final body = await response.stream.bytesToString().timeout(probeTimeout);
    final accepted =
        response.statusCode >= 200 &&
        response.statusCode < 300 &&
        _looksLikeJsonBody(body);
    if (accepted) return cookieCredentials;
    // Authoritative rejection (non-2xx / redirect / HTML login / garbage
    // body): the deployment does not take these cookies — fall back to the
    // JWT alternative.
    return CodeMieJwtCredentials(
      jwtToken: jwt,
      apiUrl: apiUrl,
      storedAt: stamp,
    );
  } on Object {
    // Transport/timeout failure is NOT proof the cookies are invalid —
    // keep the cookie offer instead of manufacturing a fallback.
    return cookieCredentials;
  } finally {
    if (ownsClient) httpClient.close();
  }
}

/// The typed auth-expired outcome an embedded host acts on (gh-2795 AC7):
/// the provider id, the org origin (never the API path, never query/state),
/// and the host-neutral reauthorization action name. Embedded consumers
/// render their own sign-in affordance from this — the formatted error's
/// prose is a hint, not the contract.
final class CodeMieAuthExpiredOutcome {
  const CodeMieAuthExpiredOutcome({required this.provider, this.orgUrl});

  /// The expired provider id (the `[[auth-expired:<id>]]` marker value).
  final String provider;

  /// The organization origin of the failed request when known — origin
  /// only: no API path, no query, no fragment (query/state are
  /// secret-bearing and never ride metadata).
  final String? orgUrl;

  /// The host-neutral reauthorization action: every surface opens its own
  /// CodeMie browser sign-in under this name (CLI maps it to
  /// `/provider codemie sso`, embedded hosts map it to their own action).
  String get reauthAction => 'codemie-browser-signin';
}

/// Parses a formatted provider error into a [CodeMieAuthExpiredOutcome] when
/// it carries a CodeMie auth-expired marker ([[auth-expired:codemie]]),
/// null otherwise. [requestBaseUrl] (the failed request's model baseUrl)
/// resolves [CodeMieAuthExpiredOutcome.orgUrl] — origin only.
CodeMieAuthExpiredOutcome? parseCodeMieAuthExpired(
  String formattedError, {
  String? requestBaseUrl,
}) {
  final provider = authExpiredProvider(formattedError);
  if (provider == null || provider != 'codemie') return null;
  final org = requestBaseUrl == null ? null : codeMieOrgUrl(requestBaseUrl);
  return CodeMieAuthExpiredOutcome(
    provider: provider,
    orgUrl: (org == null || org.isEmpty) ? null : org,
  );
}

/// Collects application names from the three known fields of the `/v1/user`
/// response, trimming and deduplicating into a sorted list.
List<String> _collectAppNames(Map decoded) {
  final apps = <String>{};
  for (final field in const [
    'applications',
    'applications_admin',
    'applicationsAdmin',
  ]) {
    final value = decoded[field];
    if (value is List) {
      apps.addAll(_filterAppNames(value));
    }
  }
  return apps.toList()
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
}

/// Filters a raw list down to non-blank, trimmed strings.
Iterable<String> _filterAppNames(List value) sync* {
  for (final item in value) {
    if (item is String && item.trim().isNotEmpty) yield item.trim();
  }
}

/// The CodeMie `/llm_models` answer carried no credential-shaped status:
/// a CodeMie [CodeMieModelsAuthException] is a 401/403 (the credential
/// expired or was revoked), a [CodeMieModelsHttpException] any other
/// non-2xx. Both extend [ConfigException], so the existing CLI/app catch
/// sites keep working unchanged while the gh-2597 dialect names the
/// branch from the status instead of re-parsing the message.
class CodeMieModelsAuthException extends ConfigException {
  /// Creates the auth failure for [statusCode] (401 or 403).
  const CodeMieModelsAuthException(super.message, {required this.statusCode});

  /// The HTTP status that produced the failure (401 or 403).
  final int statusCode;
}

class CodeMieModelsHttpException extends ConfigException {
  /// Creates the HTTP failure for [statusCode] (any non-2xx but 401/403).
  const CodeMieModelsHttpException(super.message, {required this.statusCode});

  /// The HTTP status that produced the failure.
  final int statusCode;
}

/// Fetches the user's accessible projects from `<apiBase>/v1/user` — the
/// `applications` + `applications_admin` arrays merged and deduplicated.
/// Authentication uses the full cookie string as a `Cookie:` header.
Future<List<String>> fetchCodeMieProjects(
  String apiBase,
  String cookie, {
  http.Client? client,
}) {
  return _fetchCodeMieProjects('$apiBase/v1/user', {
    ...codeMieRequestHeaders,
    'cookie': cookie,
  }, client);
}

/// The JWT Bearer twin of [fetchCodeMieProjects] (`Authorization: Bearer`).
Future<List<String>> fetchCodeMieProjectsWithJwt(
  String apiBase,
  String jwtToken, {
  http.Client? client,
}) {
  return _fetchCodeMieProjects('$apiBase/v1/user', {
    ...codeMieRequestHeaders,
    'authorization': 'Bearer $jwtToken',
  }, client);
}

Future<List<String>> _fetchCodeMieProjects(
  String url,
  Map<String, String> headers,
  http.Client? client,
) async {
  final httpClient = client ?? http.Client();
  final ownsClient = client == null;
  try {
    final response = await httpClient
        .get(Uri.parse(url), headers: headers)
        .timeout(const Duration(seconds: 30));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ConfigException(
        'CodeMie user info failed (${response.statusCode})',
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) return const [];
    return _collectAppNames(decoded);
  } finally {
    if (ownsClient) httpClient.close();
  }
}

/// Fetches the model ids from `<apiBase>/llm_models?include_all=true`
/// ([apiBase] is `<org>/code-assistant-api/v1`), authenticating with the
/// full cookie string as a `Cookie:` header. [project] rides the
/// `x-codemie-project` header (issue #1941) so the list is scoped (and
/// attributed) to the selected project, never the default one. The
/// response is a list of descriptors whose id lives in `id`, `base_name`,
/// or `deployment_name` (first non-empty wins).
Future<List<String>> fetchCodeMieModels(
  String apiBase,
  String cookie, {
  String? project,
  http.Client? client,
}) async {
  final httpClient = client ?? http.Client();
  final ownsClient = client == null;
  try {
    final response = await httpClient
        .get(
          Uri.parse('$apiBase/llm_models?include_all=true'),
          headers: {
            ...codeMieRequestHeaders,
            'cookie': cookie,
            codeMieProjectHeader: ?project,
          },
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw CodeMieModelsAuthException(
        'CodeMie authentication failed — invalid or expired credentials '
        '(re-run /provider codemie sso)',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CodeMieModelsHttpException(
        'CodeMie models request failed (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! List) return const [];
    return [
      for (final model in decoded)
        if (model is Map) ?_modelId(model),
    ];
  } finally {
    if (ownsClient) httpClient.close();
  }
}

/// The first non-empty id field of a CodeMie model descriptor.
String? _modelId(Map<dynamic, dynamic> model) {
  for (final field in const ['id', 'base_name', 'deployment_name']) {
    final value = model[field];
    if (value is String && value.trim().isNotEmpty) return value;
  }
  return null;
}

/// Fetches the model ids from `<apiBase>/llm_models?include_all=true` using
/// JWT Bearer authorization (`Authorization: Bearer <jwtToken>`). [project]
/// rides the `x-codemie-project` header (issue #1941).
Future<List<String>> fetchCodeMieModelsWithJwt(
  String apiBase,
  String jwtToken, {
  String? project,
  http.Client? client,
}) async {
  final httpClient = client ?? http.Client();
  final ownsClient = client == null;
  try {
    final response = await httpClient
        .get(
          Uri.parse('$apiBase/llm_models?include_all=true'),
          headers: {
            ...codeMieRequestHeaders,
            'authorization': 'Bearer $jwtToken',
            codeMieProjectHeader: ?project,
          },
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw CodeMieModelsAuthException(
        'CodeMie authentication failed — invalid or expired JWT token '
        '(re-run /provider codemie jwt)',
        statusCode: response.statusCode,
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CodeMieModelsHttpException(
        'CodeMie models request failed (${response.statusCode})',
        statusCode: response.statusCode,
      );
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! List) return const [];
    return [
      for (final model in decoded)
        if (model is Map) ?_modelId(model),
    ];
  } finally {
    if (ownsClient) httpClient.close();
  }
}
