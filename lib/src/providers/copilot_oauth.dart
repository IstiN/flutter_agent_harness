/// GitHub Copilot API token plumbing: the short-lived "internal api" token
/// exchange, the mandatory per-request Copilot headers, the `X-Initiator`
/// rule, and the in-memory token manager (single-flight, proactive refresh,
/// minimum exchange spacing).
///
/// Protocol migrated from copilot-proxy-go (internal/auth/github_client.go:
/// FetchCopilotToken, internal/api/config.go: BuildCopilotHeaders) per
/// docs/goals/copilot_provider.md. Pure Dart: no `dart:io`.
library;

import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import '../types.dart';
import 'provider_common.dart';

/// Pinned editor identity (the proxy scrapes VS Code versions; we pin one
/// constant — docs/goals/copilot_provider.md).
const _copilotEditorVersion = 'vscode/1.109.3';
const _copilotPluginVersion = 'copilot-chat/0.37.6';
const _copilotUserAgent = 'GitHubCopilotChat/0.37.6';
const _copilotApiVersion = '2025-10-01';

/// The token exchange endpoint — the same for all account types
/// (individual/business/enterprise differ only in the API base URL).
const copilotTokenExchangeUrl =
    'https://api.github.com/copilot_internal/v2/token';

/// Copilot API base URLs per account type (goal: copilot-proxy-go
/// internal/api/config.go: GetBaseURL). Any new/corporate address works
/// via an explicit baseUrl override in config.
const copilotIndividualBaseUrl = 'https://api.githubcopilot.com';
const copilotBusinessBaseUrl = 'https://api.business.githubcopilot.com';
const copilotEnterpriseBaseUrl = 'https://api.enterprise.githubcopilot.com';

/// Whether [baseUrl] points at a Copilot API endpoint (any account type).
/// The one detection shared by model listing, by surface code that must
/// recognize a connected Copilot entry (e.g. key cleanup on delete), and
/// by the gh-2602 chain-kind rule — which now gates CONFIG WRITES, so the
/// match carries a dot boundary: a host merely ENDING in
/// `githubcopilot.com` (`notgithubcopilot.com`, a typo-squat, a corporate
/// proxy domain) is not a Copilot endpoint, and a write keyed on it would
/// flip a working plain-OpenAI setup onto the token-exchange adapter.
bool isCopilotBaseUrl(String baseUrl) {
  final host = Uri.tryParse(baseUrl)?.host;
  if (host == null) return false;
  return host == 'githubcopilot.com' || host.endsWith('.githubcopilot.com');
}

/// The secure-store/env key-slot prefix minted for connected Copilot
/// accounts (`FA_KEY_COPILOT_<NAME>` — minted by
/// `CustomProviderRegistry.copilotEntryKeyName`). A slot carrying this
/// prefix holds a GitHub OAuth credential that authenticates ONLY through
/// the Copilot token exchange — gh-2602's credential-kind marker.
const copilotEntryKeyNamePrefix = 'FA_KEY_COPILOT_';

/// Whether [name] is a Copilot-account key slot (`FA_KEY_COPILOT_*`) —
/// the credential-marker half of the gh-2602 chain sanity rule (a proxy
/// baseUrl in front of Copilot carries no githubcopilot.com host; the key
/// slot still names the credential kind).
bool isCopilotEntryKeyName(String? name) =>
    name != null && name.startsWith(copilotEntryKeyNamePrefix);

/// The provider identity a role-chain entry must carry for its
/// credential (gh-2602 I1): a Copilot host or `FA_KEY_COPILOT_*` key slot
/// under a non-copilot [provider] cannot authenticate — the `ghu_` OAuth
/// token would ride as a static Bearer with no token exchange and no
/// `proxy-ep` host derivation — so the chain must carry `copilot`. Every
/// other pair returns [provider] unchanged (byte-identical writes, I3).
/// Shared by the chain writers, the resolver's boot sanity rule, and the
/// key-status 401 enrichment so all three judge ONE predicate.
String copilotChainProviderKind(
  String provider, {
  String? baseUrl,
  String? apiKeyName,
}) {
  final copilotCredential =
      (baseUrl != null && isCopilotBaseUrl(baseUrl)) ||
      isCopilotEntryKeyName(apiKeyName);
  return copilotCredential && provider != 'copilot' ? 'copilot' : provider;
}

/// The GitHub credential was rejected by the token exchange (HTTP 401/403):
/// the GitHub token is dead and must be re-issued (`/provider copilot`),
/// NOT refreshed like a short-lived Copilot token would be.
final class CopilotAuthException implements Exception {
  /// Creates the auth failure with a user-facing [message] and, when the
  /// failure came from an HTTP status, that [statusCode] (null for
  /// payload/shape failures — gh-1990 diagnostics report it).
  const CopilotAuthException(this.message, {this.statusCode});

  /// The human-readable failure description.
  final String message;

  /// The HTTP status that produced this failure, when one did.
  final int? statusCode;

  @override
  String toString() => message;
}

/// What a truncation-class stream end triggers (issue #2327): [none] keeps
/// today's semantics (below the consecutive threshold, or PAT mode — no
/// exchange path), [fire] runs the heal (invalidate + fresh exchange +
/// one retry on the new token), [throttled] means the threshold is reached
/// but the rate window already served a heal — the wrapper surfaces the
/// class-named terminal instead of churning exchanges (the
/// oversized-context border case).
enum CopilotTruncationHeal { none, fire, throttled }

/// The host-visible loud provider-failure card (issue #2327 AC3): fired
/// when the token exchange hits GitHub's geo-restriction family (HTTP 403
/// trade_restricted_country). The CLI prints it prominently and logs to
/// fa.log; null keeps the card on the error-event surface only. Global
/// like the transient-retry notice: the exchange runs deep inside the
/// token manager, far from any host io.
void Function(String card)? copilotProviderCardNotice;

/// Whether [error] is GitHub's geo-restriction family: the exchange was
/// refused because of the account's network location (the 2026-11-19
/// incident payload: "Copilot is not available in your location",
/// `notification_id=trade_restricted_country`).
bool _isGeoRestrictedExchange(CopilotAuthException error) {
  if (error.statusCode != 403) return false;
  final text = error.message.toLowerCase();
  return text.contains('trade_restricted') || text.contains('location');
}

/// The loud card for a geo-restricted exchange: names the cause, the
/// remedies (VPN/region), and the fallback-chain continuation (the border
/// case: a persistent block must not dead-end the run). The raw exchange
/// body stays on the error-event surface and in fa.log.
const String copilotGeoRestrictionCard =
    'Copilot is blocked by location (token exchange HTTP 403, '
    'trade_restricted_country family): GitHub refuses the Copilot token '
    'exchange from this network region. Check your VPN/region or switch '
    'networks; the provider chain continues on the next model.';

/// A short-lived Copilot API token (lifetime ~30 min).
final class CopilotApiToken {
  /// Creates a token.
  const CopilotApiToken({
    required this.token,
    required this.expiresAt,
    required this.refreshIn,
  });

  /// Builds a token from the exchange payload
  /// `{token, expires_at (unix seconds), refresh_in (seconds)}`.
  factory CopilotApiToken.fromJson(Map<String, dynamic> json) {
    return CopilotApiToken(
      token: json['token'] as String,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        (json['expires_at'] as num).toInt() * 1000,
        isUtc: true,
      ),
      refreshIn: (json['refresh_in'] as num?)?.toInt() ?? 0,
    );
  }

  /// The Bearer credential for Copilot API requests.
  final String token;

  /// When the token stops working (UTC).
  final DateTime expiresAt;

  /// The endpoint's refresh hint in seconds.
  final int refreshIn;
}

/// The Copilot API base URL carried INSIDE the token, if any
/// (pi `getBaseUrlFromToken` parity): Copilot tokens embed
/// `proxy-ep=proxy.<tenant>.githubcopilot.com` (individual/business/
/// enterprise tenants, incl. dedicated enterprise endpoints); the API
/// host is the proxy host with the `proxy.` prefix swapped for `api.`.
/// Null when the token carries no proxy-ep (older/individual tokens —
/// the caller keeps the configured base URL).
String? copilotApiBaseUrlFromToken(String token) {
  final match = RegExp(r'proxy-ep=([^;]+)').firstMatch(token);
  if (match == null) return null;
  final proxyHost = match.group(1)!;
  final apiHost = proxyHost.startsWith('proxy.')
      ? 'api.${proxyHost.substring('proxy.'.length)}'
      : proxyHost;
  return 'https://$apiHost';
}

/// Whether [token] is a GitHub fine-grained PAT (v2, `github_pat_…`).
/// PAT mode (gh-1606): fa uses the PAT DIRECTLY as the Copilot API Bearer
/// (no exchange, the official Copilot CLI's first-party identity headers)
/// — it must carry the "Copilot Requests" permission and the account a
/// Copilot seat. Also drives the paste-time hint and the connect flow's
/// PAT branches.
bool isFineGrainedGitHubPat(String token) => token.startsWith('github_pat_');

/// Whether [token] is a GitHub classic PAT (`ghp_…`). Official Copilot
/// CLI docs (2026-09): classic PATs are NOT a supported Copilot
/// credential type — the connect flow warns at paste time and re-asks.
bool isClassicGitHubPat(String token) => token.startsWith('ghp_');

/// Whether [token] is an OAuth-shaped GitHub token (`gho_`/`ghu_`/`ghs_`)
/// — the only shapes the Copilot token exchange accepts (gh-1990
/// dual-path: an OAuth key never retries as a direct PAT Bearer, a PAT
/// key never retries into the exchange).
bool isOAuthShapedGitHubToken(String token) =>
    token.startsWith('gho_') ||
    token.startsWith('ghu_') ||
    token.startsWith('ghs_');

/// The first-party Copilot CLI client identity (PAT mode): the official
/// Copilot CLI presents `copilot-developer-cli` plus a
/// `copilot/<version> (<os>) term/unknown` user-agent when it uses a
/// fine-grained PAT directly — the only request shape the Copilot API
/// accepts a PAT with (the vscode-chat editor identity is honored only
/// for exchanged OAuth tokens). fa reuses that shape with the user's own
/// token and seat.
const copilotDeveloperCliIntegrationId = 'copilot-developer-cli';

/// The host-installed version for the PAT-mode user-agent. bin/fah.dart
/// installs the real package version at startup via
/// [installCopilotCliIdentity]; the default keeps provider requests
/// working (and tests deterministic) without a host.
String _copilotCliVersion = 'fa';

/// The host-installed OS for the PAT-mode user-agent (see
/// [_copilotCliVersion]).
String _copilotCliOs = 'unknown';

/// Installs the host's version + OS for the PAT-mode user-agent
/// (`copilot/<version> (<os>) term/unknown`). Hosts call this once at
/// startup — `Platform.operatingSystem` is dart:io, and this library
/// stays pure Dart.
void installCopilotCliIdentity({required String version, required String os}) {
  _copilotCliVersion = version;
  _copilotCliOs = os;
}

/// The Copilot API headers for a fine-grained PAT (PAT mode): the raw PAT
/// as Bearer plus the first-party Copilot CLI identity. A fresh
/// `x-request-id` UUID per call.
Map<String, String> copilotPatApiHeaders({required String pat}) => {
  'authorization': 'Bearer $pat',
  'content-type': 'application/json',
  'copilot-integration-id': copilotDeveloperCliIntegrationId,
  'user-agent': 'copilot/$_copilotCliVersion ($_copilotCliOs) term/unknown',
  'x-request-id': _uuidV4(),
};

/// The Copilot API request headers for whichever bearer [copilotToken]
/// carries the call: an exchanged short-lived token keeps the vscode-chat
/// identity; a raw fine-grained PAT presents the Copilot CLI identity
/// (the only shape the API accepts a PAT with).
Map<String, String> copilotRequestHeaders({required String copilotToken}) =>
    isFineGrainedGitHubPat(copilotToken)
    ? copilotPatApiHeaders(pat: copilotToken)
    : copilotApiHeaders(copilotToken: copilotToken);

/// The response body snippet embedded into the exchange-failure messages
/// (gh-1990 review): capped at 200 chars — the message now reaches five
/// single-line UI surfaces (the CLI `fetch notes:`, the connect sheet,
/// the app model field…), and a misconfigured base URL pointing at an
/// HTML endpoint (or a verbose gateway error page) must not flood them
/// with an unbounded blob.
String _exchangeBodySnippet(String body) {
  final snippet = body.trim();
  return snippet.length > 200 ? '${snippet.substring(0, 200)}…' : snippet;
}

/// Exchanges a GitHub token for a Copilot API token (goal:
/// copilot-proxy-go internal/auth/github_client.go).
///
/// Only OAuth tokens (`gho_`/`ghu_` from the Copilot CLI or gh apps)
/// exchange. A fine-grained PAT (v2, `github_pat_…`) NEVER hits this
/// function in PAT mode — the caller checks [isFineGrainedGitHubPat] and
/// uses the raw PAT as the Copilot Bearer instead. Classic PATs
/// (`ghp_…`) are not supported by Copilot at all.
///
/// Throws [CopilotAuthException] on a non-200 — HTTP 401 means the GitHub
/// token is dead (the caller must trigger re-auth, not a token refresh);
/// every other status carries the response body in the message.
Future<CopilotApiToken> fetchCopilotApiToken({
  required String githubToken,
  http.Client? client,
}) async {
  final httpClient = client ?? sharedProviderHttpClient();
  final response = await httpClient
      .get(
        Uri.parse(copilotTokenExchangeUrl),
        headers: {
          // Bearer, not the legacy `token` scheme (pi oauth/github-copilot.ts
          // parity): device-flow OAuth tokens (gho_/ghu_) are Bearer
          // credentials, and the exchange 401s enterprise-managed (EMU)
          // accounts on the legacy scheme.
          'authorization': 'Bearer $githubToken',
          'accept': 'application/json',
          'editor-version': _copilotEditorVersion,
          'editor-plugin-version': _copilotPluginVersion,
          'user-agent': _copilotUserAgent,
          'copilot-integration-id': 'vscode-chat',
        },
      )
      .timeout(effectiveProviderConnectTimeout);
  if (response.statusCode == 401) {
    throw const CopilotAuthException(
      'GitHub token rejected (401) by the Copilot token exchange — '
      're-authorize Copilot (CLI: /provider copilot).',
      statusCode: 401,
    );
  }
  if (response.statusCode == 404) {
    if (isFineGrainedGitHubPat(githubToken)) {
      throw CopilotAuthException(
        'Copilot token exchange failed (HTTP 404): GitHub never grants a '
        'fine-grained PAT the internal token exchange — fa uses '
        'github_pat_… tokens directly against the Copilot API instead '
        '(recent fa versions, same as the official Copilot CLI), so a '
        'PAT should never be exchanged at all. For the PAT to work it '
        'must carry the "Copilot Requests" permission (github.com/'
        'settings/personal-access-tokens → edit → Permissions); the '
        'GitHub device flow (/provider copilot) mints a working OAuth '
        'token. Body: ${_exchangeBodySnippet(response.body)}',
        statusCode: 404,
      );
    }
    throw CopilotAuthException(
      'Copilot token exchange failed (HTTP 404): GitHub does not grant '
      'this token Copilot access. A fine-grained PAT (github_pat_…) needs '
      'the "Copilot Requests" permission (github.com/settings/'
      'personal-access-tokens → edit → Permissions); classic PATs '
      '(ghp_…) are not supported by Copilot at all; or the account has '
      'no Copilot seat. The GitHub device flow (/provider copilot) mints '
      'a working OAuth token. Body: ${_exchangeBodySnippet(response.body)}',
      statusCode: 404,
    );
  }
  if (response.statusCode != 200) {
    throw CopilotAuthException(
      'Copilot token exchange failed (HTTP ${response.statusCode}): '
      '${_exchangeBodySnippet(response.body)}',
      statusCode: response.statusCode,
    );
  }
  final decoded = jsonDecode(response.body);
  if (decoded is! Map<String, dynamic>) {
    throw const CopilotAuthException(
      'Copilot token exchange returned an unexpected payload.',
    );
  }
  return CopilotApiToken.fromJson(decoded);
}

/// The GitHub login behind a token (`GET https://api.github.com/user`,
/// goal: the account name is the default Copilot entry name
/// `copilot-<login>`). Throws [CopilotAuthException] on a non-200.
Future<String> fetchGitHubLogin({
  required String githubToken,
  http.Client? client,
}) async {
  final transport = client ?? sharedProviderHttpClient();
  final response = await transport
      .get(
        Uri.parse('https://api.github.com/user'),
        headers: {
          'authorization': 'token $githubToken',
          'accept': 'application/json',
        },
      )
      .timeout(effectiveProviderConnectTimeout);
  if (response.statusCode != 200) {
    throw CopilotAuthException(
      'could not resolve the GitHub account (HTTP ${response.statusCode}): '
      '${response.body.trim()}',
    );
  }
  final decoded = jsonDecode(response.body);
  if (decoded is! Map<String, dynamic> || decoded['login'] is! String) {
    throw const CopilotAuthException(
      'the GitHub user response had an unexpected shape.',
    );
  }
  return decoded['login'] as String;
}

/// The mandatory Copilot API headers, per request (goal:
/// copilot-proxy-go internal/api/config.go: BuildCopilotHeaders). A fresh
/// `x-request-id` UUID is minted per call.
Map<String, String> copilotApiHeaders({required String copilotToken}) => {
  'authorization': 'Bearer $copilotToken',
  'content-type': 'application/json',
  'copilot-integration-id': 'vscode-chat',
  'editor-version': _copilotEditorVersion,
  'editor-plugin-version': _copilotPluginVersion,
  'user-agent': _copilotUserAgent,
  'openai-intent': 'conversation-agent',
  'x-github-api-version': _copilotApiVersion,
  'x-request-id': _uuidV4(),
  'x-vscode-user-agent-library-version': 'electron-fetch',
};

/// The `X-Initiator` value for [messages]: `agent` when the LAST message is
/// an assistant or tool result (a continuation of the model's own turn),
/// `user` otherwise (goal: copilot-proxy-go requestHeaders).
String copilotInitiatorFor(List<Message> messages) {
  final role = messages.isEmpty ? '' : messages.last.role;
  return role == 'assistant' || role == 'toolResult' ? 'agent' : 'user';
}

final _requestIdRandom = Random.secure();

String _uuidV4() {
  final bytes = List<int>.generate(16, (_) => _requestIdRandom.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

/// In-memory cache of the short-lived Copilot API token for one GitHub
/// token: single-flight exchange, proactive refresh [refreshLead] before
/// expiry, and at most one exchange per [minSpacing] (proxy semantics:
/// ~30 min tokens, refresh ~2 min early, never more often than 30 s).
final class CopilotTokenManager {
  /// Creates a manager. [now] is injectable for tests; [client] for mock
  /// transports.
  CopilotTokenManager({
    required this.githubToken,
    this.client,
    DateTime Function()? now,
    this.refreshLead = const Duration(minutes: 2),
    this.minSpacing = const Duration(seconds: 30),
  }) : _now = now ?? DateTime.now;

  /// The GitHub token exchanged for Copilot API tokens.
  final String githubToken;

  /// The HTTP transport (injectable for tests; the shared provider client
  /// when null).
  final http.Client? client;

  /// Refresh this long before [CopilotApiToken.expiresAt].
  final Duration refreshLead;

  /// Lower bound between two token exchanges.
  final Duration minSpacing;

  /// Consecutive truncation-class stream ends that fire the self-heal
  /// (issue #2327 AC1): 3, matching the transient retry chain's cadence —
  /// the ladder spends its 3 attempts on the dead token, then the wrapper
  /// heals instead of watching a 4th identical attempt.
  static const truncationHealThreshold = 3;

  /// One heal cycle at most per this window (issue #2327 AC5, the
  /// oversized-context border case): a truncation loop must not churn
  /// exchanges, and a persistent geo-block must not re-heal per attempt.
  /// Longer than [minSpacing] — the heal is a storm-time measure, not a
  /// refresh cadence.
  static const healMinInterval = Duration(minutes: 5);

  final DateTime Function() _now;
  CopilotApiToken? _cached;
  DateTime? _lastExchangeAt;
  Future<String>? _inFlight;
  int _truncationStreak = 0;
  DateTime? _lastHealAt;
  DateTime? _lastRestrictionCardAt;

  /// Per-GitHub-token registry: the cache lives as long as the process so
  /// consecutive turns reuse the ~30 min token instead of re-exchanging
  /// per call (one entry per account — no cross-account state).
  static final _byGithubToken = <String, CopilotTokenManager>{};

  /// The shared manager for [githubToken], creating it on first use.
  static CopilotTokenManager forGithubToken(
    String githubToken, {
    http.Client? client,
  }) => _byGithubToken.putIfAbsent(
    githubToken,
    () => CopilotTokenManager(githubToken: githubToken, client: client),
  );

  /// Drops the cached token and the spacing guard: the next [get]
  /// exchanges immediately (used after a 401/403 from the Copilot API).
  void invalidate() {
    _cached = null;
    _lastExchangeAt = null;
  }

  /// The credential half of the transient ladder's connection recovery
  /// (gh-2470 review): invalidates EVERY registered manager's cached
  /// token so the next request re-exchanges immediately. A stale
  /// short-lived token refusing a large history reads exactly like the
  /// opaque deterministic failure the ladder re-dials for (the fresh-pool
  /// half lives in `recycleProviderHttpClientAfterHeal`); PAT-mode
  /// managers hold no cached token, so the walk is a no-op for them.
  static void invalidateAllForConnectionRecovery() {
    for (final manager in _byGithubToken.values) {
      manager.invalidate();
    }
  }

  /// The self-heal ledger (issue #2327): registers one stream end and
  /// answers what it triggers. A truncation-class end increments the
  /// consecutive streak — at [truncationHealThreshold] the heal fires,
  /// rate-bounded to one cycle per [healMinInterval]; any other ending
  /// resets the streak (the heal arms on CONSECUTIVE truncations only).
  /// PAT mode never heals: no exchange path exists.
  CopilotTruncationHeal registerStreamEnd({required bool truncationClass}) {
    if (!truncationClass) {
      _truncationStreak = 0;
      return CopilotTruncationHeal.none;
    }
    if (isFineGrainedGitHubPat(githubToken)) {
      return CopilotTruncationHeal.none;
    }
    _truncationStreak++;
    if (_truncationStreak < truncationHealThreshold) {
      return CopilotTruncationHeal.none;
    }
    final now = _now();
    final last = _lastHealAt;
    if (last != null && now.difference(last) < healMinInterval) {
      return CopilotTruncationHeal.throttled;
    }
    _lastHealAt = now;
    return CopilotTruncationHeal.fire;
  }

  /// A Copilot API token valid at call time, exchanging/refreshing as
  /// needed. Concurrent callers share one exchange (single-flight).
  Future<String> get() =>
      _inFlight ??= _get().whenComplete(() => _inFlight = null);

  Future<String> _get() async {
    // A fine-grained PAT (gh-1606) IS the Copilot API credential: no
    // exchange, no cache, no refresh — returned verbatim on every call.
    if (isFineGrainedGitHubPat(githubToken)) return githubToken;
    final cached = _cached;
    final now = _now();
    if (cached != null && _isUsable(cached, now)) return cached.token;
    final sinceExchange = _lastExchangeAt == null
        ? null
        : now.difference(_lastExchangeAt!);
    // Exchanged too recently: keep the token we have (proxy: min 30 s
    // between exchanges), even if it is inside the refresh lead. Without a
    // token at all the first use beats the spacing rule.
    if (cached != null && sinceExchange != null && sinceExchange < minSpacing) {
      return cached.token;
    }
    return _exchange();
  }

  bool _isUsable(CopilotApiToken token, DateTime now) =>
      token.expiresAt.isAfter(now.add(refreshLead));

  Future<String> _exchange() async {
    _lastExchangeAt = _now();
    final CopilotApiToken token;
    try {
      token = await fetchCopilotApiToken(
        githubToken: githubToken,
        client: client,
      );
    } on CopilotAuthException catch (error) {
      _maybeEmitGeoCard(error);
      rethrow;
    }
    _cached = token;
    return token.token;
  }

  /// The loud geo card (issue #2327 AC3): a location-restricted exchange
  /// fires [copilotProviderCardNotice] once per [healMinInterval] — a
  /// persistent block cards once per episode, not once per attempt (every
  /// attempt re-exchanges while no token is cached).
  void _maybeEmitGeoCard(CopilotAuthException error) {
    if (!_isGeoRestrictedExchange(error)) return;
    final now = _now();
    final last = _lastRestrictionCardAt;
    if (last != null && now.difference(last) < healMinInterval) return;
    _lastRestrictionCardAt = now;
    copilotProviderCardNotice?.call(copilotGeoRestrictionCard);
  }
}
