/// ChatGPT OAuth helpers used by the Codex-compatible provider.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/src/providers/provider_common.dart';
import 'package:http/http.dart' as http;

import '../exceptions.dart';

const chatGptIssuer = 'https://auth.openai.com';
const chatGptCodexBaseUrl = 'https://chatgpt.com/backend-api/codex';
const chatGptOAuthClientId = 'app_EMoamEEZ73f0CkXaXp7hrann';
const chatGptOAuthScope =
    'openid profile email offline_access api.connectors.read api.connectors.invoke';

/// The loopback host of the canonical Codex OAuth callback origin —
/// IPv4 loopback spelled `127.0.0.1`, never a `localhost` alias. Upstream
/// codex moved its redirect to this exact spelling (4b97832) and pins the
/// authorize request AND the token exchange to one byte-identical URI.
const chatGptLoopbackCallbackHost = '127.0.0.1';

/// The canonical Codex loopback callback redirect URI for [port]:
/// `http://127.0.0.1:<port>/auth/callback`. The ONE builder behind every
/// fa surface that exposes ChatGPT login (loopback server, headless CLI
/// flow, app WebView hop) — authorize and exchange must never travel
/// different origins (gh-2797 AC1/AC2).
Uri chatGptLoopbackCallbackUri(int port) => Uri(
  scheme: 'http',
  host: chatGptLoopbackCallbackHost,
  port: port,
  path: '/auth/callback',
);

/// Why a ChatGPT token refresh is running — the upstream `refresh_reason`
/// diagnostic field every refresh request carries (gh-2797 AC4). Caller
/// metadata ONLY: it is never proof of token validity, and the server's
/// rejection stays authoritative.
enum ChatGptTokenRefreshReason {
  /// The access token is at/near its JWT expiry (or absent when a
  /// refresh-token holder mints its first access token).
  proactiveExpiry('proactive_expiry'),

  /// A scheduled background refresh slot. fa has no scheduler today; the
  /// member keeps the enum aligned with the upstream wire contract.
  scheduled('scheduled'),

  /// Reactive recovery after the Codex backend answered 401.
  unauthorizedRecovery('unauthorized_recovery'),

  /// Forced refresh — account switch/reauthorize.
  forced('forced');

  const ChatGptTokenRefreshReason(this.wireName);

  /// The value the refresh request sends as `refresh_reason`.
  final String wireName;
}

/// The env/store NAME holding the encoded ChatGPT OAuth blob (issue #1704):
/// the `chatgpt` catalog spec's key name, the queue's default Keychain slot
/// for a `chatgpt-codex` entry that names no `apiKeyEnv`, and the legacy
/// fallback slot the CLI's credential persist writes when no account entry
/// is active. A NAME, never a value.
const chatGptOAuthCredentialsEnvName = 'CHATGPT_OAUTH_CREDENTIALS';

/// OAuth credentials issued for a ChatGPT account.
final class ChatGptOAuthCredentials {
  const ChatGptOAuthCredentials({
    required this.accessToken,
    required this.refreshToken,
    required this.idToken,
    this.accountId,
    this.expiresAt,
  });

  final String accessToken;
  final String refreshToken;
  final String idToken;
  final String? accountId;

  /// When the access token expires, in UTC; null when unknown.
  final DateTime? expiresAt;

  Map<String, String> toJson() => {
    'access_token': accessToken,
    'refresh_token': refreshToken,
    'id_token': idToken,
    if (accountId != null) 'chatgpt_account_id': ?accountId,
    if (expiresAt != null)
      'expires_at': expiresAt!.millisecondsSinceEpoch.toString(),
  };

  String encode() => jsonEncode(toJson());

  factory ChatGptOAuthCredentials.decode(String value) {
    final decoded = jsonDecode(value);
    if (decoded is! Map) {
      throw const FormatException('OAuth credentials are not an object');
    }
    String field(String name) {
      final result = decoded[name];
      if (result is! String || result.isEmpty) {
        throw FormatException('OAuth credentials are missing $name');
      }
      return result;
    }

    final accountId = decoded['chatgpt_account_id'];
    return ChatGptOAuthCredentials(
      accessToken: field('access_token'),
      refreshToken: field('refresh_token'),
      idToken: field('id_token'),
      accountId: accountId is String && accountId.isNotEmpty
          ? accountId
          : _accountIdFromJwt(field('id_token')),
      expiresAt: _persistedExpiry(decoded['expires_at']),
    );
  }

  /// Whether [now] is at or past expiry minus [skew].
  bool needsRefresh(
    DateTime now, {
    Duration skew = const Duration(seconds: 60),
  }) {
    final expiresAt = this.expiresAt;
    return expiresAt != null && !now.isBefore(expiresAt.subtract(skew));
  }
}

/// Decodes [value] into [ChatGptOAuthCredentials], or null when it is not
/// credential-shaped at all — a plain Bearer access token (issue #1704), a
/// partial JSON object, or garbage. A partial JSON object that at least
/// names its `access_token` degrades to that bearer (no refresh); a plain
/// string is used verbatim. Callers treat null as raw-bearer use (no
/// proactive/reactive refresh) instead of failing the turn.
ChatGptOAuthCredentials? tryDecodeChatGptCredentials(String value) {
  try {
    return ChatGptOAuthCredentials.decode(value);
  } on FormatException {
    final Object? decoded;
    try {
      decoded = jsonDecode(value);
    } on Object {
      return null;
    }
    if (decoded is Map) {
      final accessToken = decoded['access_token'];
      if (accessToken is String && accessToken.isNotEmpty) {
        return ChatGptOAuthCredentials(
          accessToken: accessToken,
          refreshToken: '',
          idToken: '',
        );
      }
    }
    return null;
  }
}

/// Parses the `codex` CLI's `~/.codex/auth.json` session file (issue
/// #1704): `{"tokens": {access_token, refresh_token, id_token,
/// account_id?}, "last_refresh": epochSeconds}` — the shape a `codex
/// login` (SSO tenants included) leaves behind. The expiry comes from the
/// access token's own `exp` claim (the file carries none); a missing claim
/// means unknown, and the runtime's reactive refresh covers it. Null when
/// the shape is not a codex session.
ChatGptOAuthCredentials? parseCodexAuthJson(String contents) {
  final Object? decoded;
  try {
    decoded = jsonDecode(contents);
  } on Object {
    return null;
  }
  if (decoded is! Map) return null;
  final tokens = decoded['tokens'];
  if (tokens is! Map) return null;
  String? field(String name) {
    final value = tokens[name];
    return value is String && value.isNotEmpty ? value : null;
  }

  final accessToken = field('access_token');
  final refreshToken = field('refresh_token');
  final idToken = field('id_token');
  if (accessToken == null || refreshToken == null || idToken == null) {
    return null;
  }
  final accountId = field('account_id');
  return ChatGptOAuthCredentials(
    accessToken: accessToken,
    refreshToken: refreshToken,
    idToken: idToken,
    accountId: accountId ?? _accountIdFromJwt(idToken),
    expiresAt: jwtExpClaim(accessToken),
  );
}

/// Parses the persisted `expires_at`: an epoch-millisecond string (what
/// [ChatGptOAuthCredentials.toJson] writes) or a raw int (blobs persisted
/// before the string tightening). Anything else counts as unknown.
DateTime? _persistedExpiry(Object? value) => switch (value) {
  final int milliseconds => DateTime.fromMillisecondsSinceEpoch(
    milliseconds,
    isUtc: true,
  ),
  final String milliseconds when int.tryParse(milliseconds) != null =>
    DateTime.fromMillisecondsSinceEpoch(int.parse(milliseconds), isUtc: true),
  _ => null,
};

String generateChatGptPkceVerifier() {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
  final random = _secureRandom();
  final bytes = Uint8List(96);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = alphabet.codeUnitAt(random.nextInt(alphabet.length));
  }
  return String.fromCharCodes(bytes);
}

String generateChatGptPkceChallenge(String verifier) => base64UrlEncode(
  sha256.convert(utf8.encode(verifier)).bytes,
).replaceAll('=', '');

String generateChatGptState() {
  final random = _secureRandom();
  final bytes = Uint8List(32);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = random.nextInt(256);
  }
  return base64UrlEncode(bytes).replaceAll('=', '');
}

Uri buildChatGptAuthorizeUrl({
  required String redirectUri,
  required String codeChallenge,
  required String state,
}) => Uri.parse('$chatGptIssuer/oauth/authorize').replace(
  queryParameters: {
    'response_type': 'code',
    'client_id': chatGptOAuthClientId,
    'redirect_uri': redirectUri,
    'scope': chatGptOAuthScope,
    'code_challenge': codeChallenge,
    'code_challenge_method': 'S256',
    'id_token_add_organizations': 'true',
    'codex_cli_simplified_flow': 'true',
    'state': state,
    'originator': 'codex_cli_rs',
  },
);

Future<ChatGptOAuthCredentials> exchangeChatGptAuthorizationCode({
  required String code,
  required String redirectUri,
  required String codeVerifier,
  http.Client? client,
}) => _tokenRequest({
  'grant_type': 'authorization_code',
  'code': code,
  'redirect_uri': redirectUri,
  'client_id': chatGptOAuthClientId,
  'code_verifier': codeVerifier,
}, client: client);

Future<ChatGptOAuthCredentials> refreshChatGptCredentials(
  ChatGptOAuthCredentials credentials, {
  http.Client? client,
  ChatGptTokenRefreshReason reason = ChatGptTokenRefreshReason.proactiveExpiry,
}) async {
  final refreshed = await _tokenRequest(
    {
      'grant_type': 'refresh_token',
      'refresh_token': credentials.refreshToken,
      'client_id': chatGptOAuthClientId,
      // gh-2797 AC4: the current upstream refresh contract carries a
      // refresh_reason on EVERY refresh (caller metadata, never validity
      // proof); the authorization-code exchange sends none.
      'refresh_reason': reason.wireName,
    },
    client: client,
    jsonBody: true,
  );
  return ChatGptOAuthCredentials(
    accessToken: refreshed.accessToken,
    refreshToken: refreshed.refreshToken.isEmpty
        ? credentials.refreshToken
        : refreshed.refreshToken,
    idToken: refreshed.idToken.isEmpty
        ? credentials.idToken
        : refreshed.idToken,
    accountId: refreshed.accountId ?? credentials.accountId,
    expiresAt: refreshed.expiresAt ?? credentials.expiresAt,
  );
}

Future<ChatGptOAuthCredentials> _tokenRequest(
  Map<String, String> fields, {
  http.Client? client,
  bool jsonBody = false,
}) async {
  final httpClient = client ?? http.Client();
  final ownsClient = client == null;
  try {
    // Issue #1036: ride the shared fetch watchdogs (connect 30s / read
    // 120s, FA_PROVIDER_TIMEOUT_SECONDS overrides the read leg) instead of
    // a hard-coded 30s — token refresh is on the agent's critical path.
    final request =
        http.Request('POST', Uri.parse('$chatGptIssuer/oauth/token'))
          ..headers['Content-Type'] = jsonBody
              ? 'application/json'
              : 'application/x-www-form-urlencoded'
          ..body = jsonBody
              ? jsonEncode(fields)
              : fields.entries
                    .map(
                      (e) =>
                          '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
                    )
                    .join('&');
    final response = await sendProviderFetch(
      httpClient,
      request,
      endpoint: 'ChatGPT OAuth token',
    );
    final body = _jsonObject(response.body);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ConfigException(
        'ChatGPT OAuth token request failed (${response.statusCode}): ${body['error_description'] ?? body['error'] ?? response.body}',
      );
    }
    String token(String name, {bool required = true}) {
      final value = body[name];
      if (value is String && value.isNotEmpty) return value;
      if (!required) return '';
      throw ConfigException('ChatGPT OAuth token response has no $name');
    }

    final idToken = token('id_token', required: false);
    final expiresIn = body['expires_in'];
    return ChatGptOAuthCredentials(
      accessToken: token('access_token'),
      refreshToken: token('refresh_token', required: false),
      idToken: idToken,
      accountId: _accountIdFromJwt(idToken),
      expiresAt: expiresIn is int
          ? DateTime.now().toUtc().add(Duration(seconds: expiresIn))
          : null,
    );
  } on ConfigException {
    rethrow;
  } on Object catch (error) {
    throw ConfigException('ChatGPT OAuth token request failed: $error');
  } finally {
    if (ownsClient) httpClient.close();
  }
}

Map<String, dynamic> _jsonObject(String body) {
  try {
    final decoded = jsonDecode(body);
    return decoded is Map ? decoded.cast<String, dynamic>() : const {};
  } on Object {
    return const {};
  }
}

/// The JWT payload segment of [jwt] as a map, or null when the token is not
/// a three-segment JWT, the payload is not JSON, or it is not an object.
/// The ONE base64/JSON decoder behind every claim reader here
/// (issue #1326 review, thread 10) so the copies cannot drift.
Map<String, dynamic>? jwtPayloadClaims(String jwt) {
  final parts = jwt.split('.');
  if (parts.length != 3) return null;
  final Object? claims;
  try {
    claims = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
  } on Object catch (error) {
    // Both a malformed JWT (base64 FormatException) and a non-string
    // segment (ArgumentError) mean "not a decodable JWT" — null, never
    // a thrown error through the caller.
    if (error is! FormatException && error is! ArgumentError) rethrow;
    return null;
  }
  return claims is Map ? claims.cast<String, dynamic>() : null;
}

/// The `email` claim of a JWT payload's middle segment, or null when the
/// token is not a three-segment JWT, the payload is not a JSON object, or
/// the claim is absent/empty/non-string. The ONE claim reader behind the
/// account-identity entry naming (ChatGPT hosts via [ChatGptOAuthCredentials.idToken],
/// AIIN via `aiinJwtEmail`, fa_ui's SSO bundle) — a single parser so the
/// copies cannot drift (issue #1326 review, thread 10).
String? jwtEmailClaim(String idToken) {
  final email = jwtPayloadClaims(idToken)?['email'];
  return email is String && email.isNotEmpty ? email : null;
}

/// The `exp` claim of a JWT payload (epoch seconds), or null when absent or
/// malformed — an unknown expiry just means "no proactive refresh" (issue
/// #1704: the codex CLI's auth.json carries no expiry field, so the access
/// token's own claim is the only honest source).
DateTime? jwtExpClaim(String jwt) {
  final exp = jwtPayloadClaims(jwt)?['exp'];
  if (exp is! int || exp <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(exp * 1000, isUtc: true);
}

String? _accountIdFromJwt(String jwt) {
  final parts = jwt.split('.');
  if (parts.length < 2) return null;
  try {
    final payload = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
    );
    if (payload is! Map) return null;
    final auth = payload['https://api.openai.com/auth'];
    final value = auth is Map ? auth['chatgpt_account_id'] : null;
    return value is String && value.isNotEmpty ? value : null;
  } on Object {
    return null;
  }
}

Random _secureRandom() {
  try {
    return Random.secure();
  } on Object {
    return Random();
  }
}
