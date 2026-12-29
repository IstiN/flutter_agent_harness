// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

// ignore_for_file: prefer_initializing_formals — named private
// parameters cannot be initializing formals in Dart.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../boot/host_session_bridge.dart';
import 'auth_deep_link.dart';
import 'auth_flow.dart';
import 'auth_loopback.dart';
import 'auth_pending_store.dart';
import 'fa_network_client.dart';
import 'fa_network_ws.dart';
import '../services/app_log.dart';
import 'key_wallet.dart';
import 'models.dart';
import 'network_session.dart';
import 'showcase_viewer.dart';

typedef ItemsNextCursor = ({List<PublicNetworkInfo> items, String? nextCursor});

/// Why the manager's session ended up unusable (gh-2719): a STABLE reason
/// the chat/network surfaces render as "войдите снова" — never as a
/// generic "network unavailable" banner (that banner card handles
/// connectivity). Null = no auth failure to report.
enum AuthFailureReason {
  /// The stored credential expired and the refresh (or the host bridge
  /// pull) has not produced a usable token yet — transient.
  expired,

  /// The refresh credential was authoritatively rejected (400/401/403) —
  /// terminal for stock accounts; only a fresh sign-in (or re-adoption)
  /// revives them.
  rejected,

  /// The host bridge answered null for an adopted account: the host has
  /// no usable session right now (sign-out, blocked storage) — transient,
  /// the next bridge call may succeed again.
  bridgeMissing,

  /// The host bridge threw, or answered with an unusable/expired token —
  /// transient, retried on the next request; never marks the account
  /// terminal.
  bridgeDenied,
}

/// Owns the [KeyWallet] and every live [NetworkSession] (issue #955):
/// join, silent resume, leave. One manager per app run; the UI binds to it
/// for the networks sidebar (memberships with live badges) and the chat.
final class NetworkSessionManager extends ChangeNotifier {
  NetworkSessionManager({
    required Uri baseUrl,
    required KeyWallet wallet,
    Uri? authBaseUrl,
    http.Client? httpClient,
    WsConnector? wsConnector,
    String? jwtToken,
    Future<OAuthCallbackReceiver> Function()? startReceiver,
    Future<void> Function(Uri authUrl)? openUrl,
    Future<Uri?> Function()? getInitialLink,
    PendingOAuthStore? pendingStore,
    DateTime Function()? clock,
    bool accountNetworkSync = true,
    Future<HostAccessToken?> Function()? freshHostToken,
  }) : _accountNetworkSync = accountNetworkSync,
       _baseUrl = baseUrl,
       _authBaseUrl = authBaseUrl,
       _wallet = wallet,
       _http = httpClient ?? http.Client(),
       _connector = wsConnector ?? const WebSocketChannelConnector(),
       _startReceiver = startReceiver ?? startOAuthCallbackReceiver,
       _openUrl = openUrl ?? openAuthUrl,
       _getInitialLink = getInitialLink ?? getOAuthInitialLink,
       _pendingStore = pendingStore,
       _clock = clock ?? DateTime.now,
       _freshHostToken = freshHostToken,
       _jwt = jwtToken;

  final Uri _baseUrl;

  /// The fa_network REST base the manager was built with — the device
  /// connector service derives the device WS URL from it (issue #2062).
  Uri get baseUrl => _baseUrl;

  /// The ai-native auth service base (null = the client's default
  /// https://ai-native.cloud).
  final Uri? _authBaseUrl;
  final KeyWallet _wallet;

  /// gh-2719 A1 seam: the host bridge credential pull for ADOPTED
  /// accounts (`sessionAdopt` products). Null = no bridge — adopted
  /// freshness cannot be acquired, and the first expiry lands in
  /// `sessionExpired` + [AuthFailureReason.bridgeMissing]. Stock accounts
  /// never consult it (byte-for-byte stock parity, I5).
  final Future<HostAccessToken?> Function()? _freshHostToken;
  final http.Client _http;
  final WsConnector _connector;

  /// The OAuth seams: the desktop loopback receiver + browser opener in
  /// production, fakes in tests (never bind a real port there).
  final Future<OAuthCallbackReceiver> Function() _startReceiver;
  final Future<void> Function(Uri authUrl) _openUrl;

  /// Cold-start seams: native AppLinks in production, fakes in tests.
  final Future<Uri?> Function() _getInitialLink;
  final PendingOAuthStore? _pendingStore;

  /// The clock seam for the token-expiry checks (test-friendly).
  final DateTime Function() _clock;

  String? _jwt;
  String? _sessionToken;

  /// The live platform/session token (memory-only per the wire contract,
  /// E7): the same first-party session the platform/member calls carry.
  /// First-party features that must authenticate as the session — the
  /// gh-2573 drive seam's [ConnectionCredentials] source, for one — read
  /// this instead of reaching into any host-bridge key. Null while signed
  /// out; consumers surface the provider's 401 as a re-auth prompt.
  String? get sessionToken => _sessionToken;

  /// One token-only refresh shared by restore and every account-client
  /// request. No membership sync or live network session is involved.
  Future<String?>? _jwtRefreshInFlight;

  /// The credential whose refresh was authoritatively rejected. Further
  /// account reads stay offline until OAuth persists a new credential; this
  /// prevents Devices/background reconnect loops from hammering /refresh.
  WalletAccount? _refreshRejectedAccount;

  /// The live sessions by network id.
  final Map<String, NetworkSession> sessions = {};

  /// Joins in flight, coalesced by network id: a controller-change silent
  /// resume (the home page's `_ensureSession`) racing an explicit
  /// join/resume (sidebar tap, ⌘N switch) must not join the same network
  /// twice.
  final Map<String, Future<NetworkSession>> _joinsInFlight = {};

  KeyWallet get wallet => _wallet;

  /// The ai-native JWT (management routes + authed join); null = guest.
  set jwt(String? token) => _jwt = token;

  /// Whether an ai-native JWT is set (drives management-only UI like
  /// network creation — guests never see those affordances).
  bool get hasJwt => _jwt != null && _jwt!.isNotEmpty;

  /// Whether this manager has a signed-in account identity, even while its
  /// access token is being restored or after a refresh failed. The wallet
  /// account is loaded before the shell, unlike the asynchronous in-memory
  /// JWT; dev/injected JWTs also count without a wallet account. Guests have
  /// neither, and [signOut] clears both.
  bool get hasAccount => hasJwt || _wallet.account != null;

  /// The login the JWT was minted for: the wallet account's email after
  /// an OAuth sign-in (the tokens persist in the wallet), else the dev
  /// login from [signIn] (in memory only; issue #955).
  String? get accountLogin {
    final walletLogin = _wallet.account?.login;
    if (walletLogin != null && walletLogin.isNotEmpty) return walletLogin;
    return _accountLogin;
  }

  String? _accountLogin;

  /// The wallet account's display name (the wire's `name`); null when no
  /// OAuth account is stored.
  String? get accountDisplayName {
    final account = _wallet.account;
    if (account == null) return null;
    if (account.displayName.isNotEmpty) return account.displayName;
    return account.login.isNotEmpty ? account.login : null;
  }

  /// True when a stored account's tokens have expired beyond refresh
  /// (or the silent refresh failed): the UI keeps the account row and
  /// marks the session expired instead of hiding it.
  bool get sessionExpired => _sessionExpired;
  bool _sessionExpired = false;

  /// The STABLE reason the session is unusable (gh-2719): the surfaces
  /// render it as "войдите снова", never as a generic network banner.
  /// Cleared by every success path (refresh, bridge pull, sign-in,
  /// adoption) and by [signOut].
  AuthFailureReason? get authFailureReason => _authFailureReason;
  AuthFailureReason? _authFailureReason;

  /// True when the stored account's refresh pair was rejected with a
  /// TERMINAL status (400/401/403): server-side the pair is dead for good,
  /// so no amount of retrying revives it — only a fresh sign-in (or a
  /// re-adoption of the host app's session on host-only products) does.
  /// Distinct from [sessionExpired], which also covers transient offline
  /// failures where the pair is still valid.
  bool get sessionTerminallyRejected => _refreshRejectedAccount != null;

  /// True when an ADOPTED host session is unusable right now: the host
  /// bridge had no fresh access token (expired, host signed out) so the
  /// wallet account expired. The harness never rotates the host's refresh
  /// token (gh-2719 single-refresher contract), so unlike a stock account
  /// this is NOT a transient blip the app heals by itself — only the host
  /// app can restore the session. Host-only surfaces use it to show the
  /// host sign-in gate instead of dead 401s with no way back.
  bool get adoptedSessionExpired =>
      _sessionExpired && _wallet.account?.isAdopted == true;

  /// Drops a terminally rejected wallet account (the dead pair) so the boot
  /// adoption can seed the host app's fresh pair: host-only products have
  /// no reachable in-app sign-in, so a dead wallet would otherwise be a
  /// permanent dead end that also keeps replaying the consumed token. A
  /// no-op unless [sessionTerminallyRejected] — a transient failure keeps
  /// the account and the "session expired" note.
  Future<void> dropRejectedAccount() async {
    if (_refreshRejectedAccount == null) return;
    _refreshRejectedAccount = null;
    _jwt = null;
    _accountLogin = null;
    _sessionExpired = false;
    _authFailureReason = null;
    await _wallet.clearAccount();
    notifyListeners();
  }

  /// The OAuth providers the server has configured
  /// (`GET /api/oauth-proxy/providers`) — the sign-in dialog falls back
  /// to the known four when this fails.
  Future<List<String>> oauthProviders() => _newClient().oauthProviders();

  /// Signs in through the real ai-native.cloud OAuth flow for [provider]
  /// (issue #955 iteration 3): initiate → browser → loopback callback →
  /// exchange, then fetches the profile, persists the account + tokens
  /// into the wallet, and holds the access token as the JWT.
  Future<void> signInWithProvider(
    String provider, {
    // The browser flow runs in a popup with an origin redirect — the
    // service keys provider-app allowlists off client_type.
    String clientType = kIsWeb ? 'web' : 'desktop',
    String environment = 'prod',
  }) async {
    final client = _newClient();
    final tokens =
        await NetworkAuthFlow(
          client: client,
          pendingStore: _pendingStore,
          clock: _clock,
        ).signIn(
          provider: provider,
          clientType: clientType,
          environment: environment,
          startReceiver: _startReceiver,
          openUrl: _openUrl,
        );
    await _completeSignIn(client: client, provider: provider, tokens: tokens);
  }

  /// Completes a process-killed mobile sign-in from the native launch link.
  /// Returns true only after the same account persistence + membership sync
  /// used by [signInWithProvider] has finished. Invalid/mismatched callbacks
  /// never reach the exchange endpoint.
  Future<bool> resumeOAuthSignInFromInitialLink() async {
    final store = _pendingStore;
    if (store == null) return false;
    final initialLink = await _initialOAuthLink();
    if (initialLink == null || !isNetworkOAuthDeepLink(initialLink)) {
      return false;
    }

    final pending = await _readFreshPendingOAuth(store);
    if (pending == null) return false;

    final state = initialLink.queryParameters['state'];
    final code = initialLink.queryParameters['code'];
    if (state == null ||
        state.isEmpty ||
        state != pending.state ||
        code == null ||
        code.isEmpty) {
      // A callback for this fresh flow that cannot be exchanged is terminal,
      // exactly like the equivalent warm-flow failure.
      await _clearPendingOAuth(store);
      return false;
    }

    return _completePendingOAuthSignIn(
      store: store,
      pending: pending,
      code: code,
    );
  }

  Future<Uri?> _initialOAuthLink() async {
    try {
      return await _getInitialLink();
    } on Object {
      return null;
    }
  }

  Future<PendingOAuthFlow?> _readFreshPendingOAuth(
    PendingOAuthStore store,
  ) async {
    final PendingOAuthFlow? pending;
    try {
      pending = await store.read();
    } on Object catch (e) {
      AppLog.i('fa_network', 'pending OAuth read skipped: $e');
      return null;
    }
    if (pending == null) return null;
    if (pending.isFreshAt(_clock())) return pending;
    await _clearPendingOAuth(store);
    return null;
  }

  Future<bool> _completePendingOAuthSignIn({
    required PendingOAuthStore store,
    required PendingOAuthFlow pending,
    required String code,
  }) async {
    final client = _newClient();
    try {
      final tokens = await client.oauthExchange(
        code: code,
        state: pending.state,
        now: _clock(),
      );
      await _completeSignIn(
        client: client,
        provider: pending.provider,
        tokens: tokens,
      );
      return true;
    } on Object catch (e) {
      AppLog.i('fa_network', 'cold-start OAuth resume failed: $e');
      return false;
    } finally {
      await _clearPendingOAuth(store);
    }
  }

  Future<void> _clearPendingOAuth(PendingOAuthStore store) async {
    try {
      await store.clear();
    } on Object catch (e) {
      AppLog.i('fa_network', 'pending OAuth clear skipped: $e');
    }
  }

  /// The ONE token continuation shared by warm and cold-start sign-in.
  Future<void> _completeSignIn({
    required FaNetworkClient client,
    required String provider,
    required TokenBundle tokens,
  }) async {
    // The profile call is best-effort: the tokens alone are a working
    // sign-in; the sidebar just falls back to the provider name.
    AuthProfile? profile;
    try {
      profile = await client.authUser(tokens.accessToken);
    } on Object {
      profile = null;
    }
    await _wallet.saveAccount(
      WalletAccount(
        provider: provider,
        login: profile?.email ?? '',
        displayName: profile?.name ?? '',
        accessToken: tokens.accessToken,
        refreshToken: tokens.refreshToken,
        accessExpiresAt: tokens.expiresAt,
        refreshExpiresAt: tokens.refreshExpiresAt,
      ),
    );
    // A real OAuth credential replaces the adopted host session as the
    // identity (gh-2719: the harness stops pulling from the bridge).
    _jwt = tokens.accessToken;
    _accountLogin = null;
    _refreshRejectedAccount = null;
    _sessionExpired = false;
    _authFailureReason = null;
    notifyListeners();
    await syncAccountNetworks();
  }

  /// Restores the wallet account on app start/resume, then performs the
  /// legacy best-effort membership sync. Token freshness itself lives in
  /// [ensureFreshJwt], so account-scoped requests never trigger that sync.
  Future<void> restoreAccount() async {
    final account = _wallet.account;
    if (account == null) return;
    final wasFresh = account.accessExpiresAt.isAfter(_clock().toUtc());
    final jwt = await ensureFreshJwt();
    if (jwt == null) return;
    AppLog.i(
      'fa_network',
      wasFresh
          ? 'account restored from wallet (access token fresh)'
          : account.isAdopted
          ? 'account restored via the host bridge (gh-2719)'
          : 'account restored via refresh',
    );
    notifyListeners();
    await syncAccountNetworks();
  }

  /// Adopts an externally-sourced account as this manager's own (gh-2657):
  /// a host-only product's boot seeds the wallet with the HOST app's
  /// persisted session (see `boot/host_session_adoption.dart`) — there is
  /// no reachable in-app sign-in on host-only channels. A no-op when a
  /// wallet account already exists: a real sign-in always wins.
  ///
  /// gh-2719 (single-refresher contract): the adopted account carries the
  /// access token only. Its freshness is NOT rotated here — an expired or
  /// rejected adopted token pulls a fresh one from the host bridge
  /// ([_freshHostToken]), and the harness issues ZERO
  /// `POST {authBaseUrl}/api/auth/refresh` calls for it (the host is the
  /// only refresh-token owner) and never writes host storage keys.
  Future<void> adoptAccount(WalletAccount account) async {
    if (_wallet.account != null) return;
    await _wallet.saveAccount(account);
    _jwt = account.accessToken;
    _accountLogin = null;
    _refreshRejectedAccount = null;
    _sessionExpired = false;
    _authFailureReason = null;
    notifyListeners();
  }

  /// Returns a management client only when an account JWT is usable.
  ///
  /// Dev/injected JWTs work without a wallet account. A wallet access token
  /// is checked on every call and refreshed through the configured auth
  /// service when expired. Signed-out users and failed/expired refreshes
  /// return null, never a client carrying a stale or anonymous credential.
  /// This performs no membership sync, joins, WebSockets, or other network
  /// side effects beyond the refresh itself.
  Future<FaNetworkClient?> accountClient() async {
    final jwt = await ensureFreshJwt();
    if (jwt == null || jwt.isEmpty) return null;
    return _newClient()..jwt = jwt;
  }

  /// Ensures the current account JWT is fresh, returning null when no such
  /// credential is available. Concurrent expired-token callers share one
  /// refresh. Refresh failures retain the wallet account for the UI, clear
  /// any stale in-memory JWT, and set [sessionExpired].
  Future<String?> ensureFreshJwt() {
    // Dev sign-in is an in-memory credential, not the stored wallet
    // account's refresh cycle. A previous rejected/expired wallet must not
    // keep the freshly minted dev JWT unusable.
    if (_accountLogin != null && hasJwt) return Future.value(_jwt);
    final account = _wallet.account;
    if (account == null) return Future.value(hasJwt ? _jwt : null);
    if (_refreshRejected(account)) return Future.value(null);

    final now = _clock().toUtc();
    if (account.accessExpiresAt.isAfter(now)) {
      final changed = _jwt != account.accessToken || _sessionExpired;
      _jwt = account.accessToken;
      _sessionExpired = false;
      if (changed) notifyListeners();
      return Future.value(_jwt);
    }

    return _refreshAccount(account);
  }

  /// Forces one shared refresh even when the wallet's declared access-token
  /// expiry is still in the future. A 401 is the server's authoritative
  /// signal that rotation/revocation made that cached token unusable.
  Future<String?> refreshAccountJwt() {
    final account = _wallet.account;
    if (account == null) return Future.value(null);
    return _refreshAccount(account);
  }

  Future<String?> _refreshAccount(WalletAccount account) {
    // gh-2719 single-refresher contract: an ADOPTED account is never
    // rotated by the harness — its freshness is pulled from the host
    // bridge, sharing the same single-flight guard.
    if (account.isAdopted) return _refreshAdoptedAccount(account);
    if (_refreshRejected(account)) return Future.value(null);
    final inFlight = _jwtRefreshInFlight;
    if (inFlight != null) return inFlight;
    final refresh = _refreshExpiredAccount(account);
    _jwtRefreshInFlight = refresh;
    refresh.whenComplete(() {
      if (identical(_jwtRefreshInFlight, refresh)) {
        _jwtRefreshInFlight = null;
      }
    }).ignore();
    return refresh;
  }

  Future<String?> _refreshExpiredAccount(WalletAccount account) async {
    // An expired access token must never leak onto a request while its
    // replacement is being obtained (or after that attempt fails).
    _jwt = null;
    final now = _clock().toUtc();
    final refreshExpiry = account.refreshExpiresAt;
    if (refreshExpiry != null && !refreshExpiry.isAfter(now)) {
      _refreshRejectedAccount = account;
      _sessionExpired = true;
      _authFailureReason = AuthFailureReason.rejected;
      notifyListeners();
      return null;
    }
    try {
      final tokens = await _newClient().refreshTokens(
        account.refreshToken,
        now: _clock(),
      );
      // Apply the single-use rotated pair BEFORE any await: a slow or
      // failing wallet persist must not leave the live request path on the
      // already-consumed refresh token.
      _jwt = tokens.accessToken;
      _refreshRejectedAccount = null;
      _sessionExpired = false;
      _authFailureReason = null;
      notifyListeners();
      try {
        await _wallet.saveAccount(account.withTokens(tokens));
      } on Object catch (e) {
        AppLog.i('fa_network', 'wallet persist after refresh failed: $e');
      }
      return _jwt;
    } on Object catch (e) {
      _jwt = null;
      final terminal = _terminalRefreshFailure(e);
      if (terminal) _refreshRejectedAccount = account;
      _sessionExpired = true;
      _authFailureReason = terminal
          ? AuthFailureReason.rejected
          : AuthFailureReason.expired;
      AppLog.i('fa_network', 'account refresh FAILED: $e');
      notifyListeners();
      return null;
    }
  }

  /// gh-2719: the ADOPTED-account freshness path — pulls a usable access
  /// token from the host bridge instead of rotating a copied credential.
  /// Invariants (each test-asserted, not by convention):
  /// - I1: zero `POST /api/auth/refresh` calls for an adopted account.
  /// - I3: one bridge call per expiry/401 (single-flight coalesced), no
  ///   wallet mutation of the host's keys.
  /// - I4: bridge null/throw/expired-answer leaves host storage untouched
  ///   and lands in `sessionExpired` + `bridgeMissing`/`bridgeDenied` —
  ///   transient, never `_refreshRejectedAccount`, no logout storm.
  Future<String?> _refreshAdoptedAccount(WalletAccount account) {
    final inFlight = _jwtRefreshInFlight;
    if (inFlight != null) return inFlight;
    final refresh = _pullAdoptedAccessToken(account);
    _jwtRefreshInFlight = refresh;
    refresh.whenComplete(() {
      if (identical(_jwtRefreshInFlight, refresh)) {
        _jwtRefreshInFlight = null;
      }
    }).ignore();
    return refresh;
  }

  Future<String?> _pullAdoptedAccessToken(WalletAccount account) async {
    // An expired access token must never leak onto a request while its
    // replacement is being obtained (or after that attempt fails).
    _jwt = null;
    final provider = _freshHostToken;
    if (provider == null) {
      _sessionExpired = true;
      _authFailureReason = AuthFailureReason.bridgeMissing;
      notifyListeners();
      return null;
    }
    HostAccessToken? token;
    var bridgeThrew = false;
    try {
      token = await provider();
    } on Object catch (e) {
      AppLog.i('fa_network', 'host bridge freshAccessToken failed: $e');
      bridgeThrew = true;
    }
    final expiresAt = token?.expiresAt;
    final usable = token != null &&
        token.access.isNotEmpty &&
        (expiresAt == null || expiresAt.isAfter(_clock().toUtc()));
    if (!usable) {
      // A miss (null) or an unusable answer: transient — the next request
      // pulls again. The host storage stays untouched; nothing terminal.
      _sessionExpired = true;
      _authFailureReason = bridgeThrew
          ? AuthFailureReason.bridgeDenied
          : AuthFailureReason.bridgeMissing;
      notifyListeners();
      return null;
    }
    _jwt = token.access;
    _refreshRejectedAccount = null;
    _sessionExpired = false;
    _authFailureReason = null;
    notifyListeners();
    try {
      // Wallet hygiene (I2/AC6): the adopted account persists the access
      // token + expiry ONLY — the refresh token field stays empty on
      // every backend.
      await _wallet.saveAccount(
        account.withAccess(
          token.access,
          expiresAt: expiresAt ?? _clock(),
        ),
      );
    } on Object catch (e) {
      AppLog.i('fa_network', 'wallet persist after bridge pull failed: $e');
    }
    return _jwt;
  }

  bool _refreshRejected(WalletAccount account) =>
      _refreshRejectedAccount?.refreshToken == account.refreshToken;

  static bool _terminalRefreshFailure(Object error) =>
      error is FaNetworkException &&
      const {400, 401, 403}.contains(error.statusCode);

  /// Syncs the signed-in account's fa_network memberships
  /// (`GET /api/networks/mine`) into the wallet — networks created via
  /// curl/API outside the app surface as memberships after sign-in.
  /// Public for tests and a manual refresh. Requires a JWT (a guest call
  /// is a silent no-op). Best-effort by design: ANY failure — notably the
  /// 404 of an older backend without the route — logs via [AppLog] and
  /// leaves the wallet and UI untouched; a merge that changed something
  /// persists (once, inside [KeyWallet.syncAccountNetworks]) and notifies
  /// listeners.
  Future<void> syncAccountNetworks() async {
    // A host-only build has no relay plane at all: the route 404s on every
    // start (the owner watched it in devtools), so the boot does not even
    // ask for it.
    if (!_accountNetworkSync) return;
    final jwt = _jwt;
    if (jwt == null || jwt.isEmpty) return;
    // A backend without the route will not grow one mid-session: after the
    // first 404 there is nothing to retry, and the owner saw the dead
    // `/api/networks/mine` call in devtools on every start.
    if (_accountNetworksUnsupported) return;
    try {
      final items = await _newClient().listAccountNetworks();
      final changed = await _wallet.syncAccountNetworks(items);
      AppLog.i(
        'fa_network',
        changed
            ? 'account networks synced: ${items.length} membership(s)'
            : 'account networks already in sync (${items.length})',
      );
      if (changed) notifyListeners();
    } on Object catch (e) {
      if (e is FaNetworkException && e.statusCode == 404) {
        _accountNetworksUnsupported = true;
      }
      AppLog.i('fa_network', 'account network sync skipped: $e');
    }
  }

  /// True once the backend answered 404 for `/api/networks/mine`: the route
  /// does not exist for this deployment, so the sync stops asking.
  bool _accountNetworksUnsupported = false;

  /// Whether this build talks to the account-membership route at all.
  final bool _accountNetworkSync;

  /// Signs in with the network account: `POST /api/dev/login` (the dev
  /// mock while the OAuth flow is pending) and holds the returned JWT in
  /// memory. Throws [FaNetworkException] with the server's message on
  /// failure; the JWT is left untouched.
  Future<void> signIn({required String login, required String password}) async {
    final token = await FaNetworkClient(
      baseUrl: _baseUrl,
      authBaseUrl: _authBaseUrl,
      httpClient: _http,
    ).devLogin(login: login, password: password);
    _jwt = token;
    _accountLogin = login;
    _refreshRejectedAccount = null;
    _sessionExpired = false;
    _authFailureReason = null;
    notifyListeners();
    await syncAccountNetworks();
  }

  /// Drops the JWT and the stored wallet account (live member sessions
  /// keep their own session tokens — this only loses the management
  /// affordances).
  Future<void> signOut() async {
    _jwt = null;
    _accountLogin = null;
    _refreshRejectedAccount = null;
    _sessionExpired = false;
    _authFailureReason = null;
    await _wallet.clearAccount();
    notifyListeners();
  }

  /// The public-networks directory (`GET /api/networks/public`); null
  /// when the endpoint errors/rate-limits — the sidebar hides the
  /// section then.
  Future<ItemsNextCursor?> listPublicNetworks({int? limit, String? cursor}) =>
      _newClient().listPublicNetworks(limit: limit, cursor: cursor);

  /// Re-reads wallet-driven UI after an out-of-band wallet mutation
  /// (e.g. a wallet import replacing the contents in place).
  void walletExternallyUpdated() {
    _refreshRejectedAccount = null;
    notifyListeners();
  }

  /// Ensures the wallet identity exists (the join sheet pre-creates it
  /// with the human's chosen display name; [join] itself also creates it
  /// lazily from the join display name, and a send on an identity-less
  /// wallet creates it silently — there is no onboarding gate).
  Future<void> ensureIdentity({String displayName = ''}) =>
      _wallet.createIfMissing(displayName: displayName);

  /// Joins [networkId] with [password] (guest join when no JWT is set,
  /// authed join otherwise — the server locks the display name then),
  /// records the membership + password in the wallet, and starts the
  /// session. Returns the live session. Concurrent joins of the same
  /// network coalesce into one in-flight call.
  Future<NetworkSession> join({
    required String networkId,
    required String password,
    String? displayName,
  }) {
    final inFlight = _joinsInFlight[networkId];
    if (inFlight != null) return inFlight;
    final future = _join(
      networkId: networkId,
      password: password,
      displayName: displayName,
    );
    _joinsInFlight[networkId] = future;
    future.whenComplete(() => _joinsInFlight.remove(networkId)).ignore();
    return future;
  }

  Future<NetworkSession> _join({
    required String networkId,
    required String password,
    String? displayName,
  }) async {
    // Identity is lazy (no onboarding gate): the join's display name
    // seeds the device identity when the wallet has none yet.
    if (!_wallet.hasIdentity) {
      await _wallet.createIfMissing(displayName: displayName ?? '');
    }
    final client = _newClient();
    AppLog.i(
      'fa_network',
      'join $networkId (jwt=${_jwt != null}, displayName=${displayName ?? "-"})',
    );
    final result = await client.joinNetwork(
      networkId,
      password: password,
      displayName: displayName,
    );
    // The id field accepts a network id OR name (the join route resolves
    // both) — key the wallet membership and the session by the server's
    // canonical id so member routes and later syncs match.
    final canonicalId = (result.network?.id.isNotEmpty ?? false)
        ? result.network!.id
        : networkId;
    // The join input may have been a network name while the wallet still
    // holds the pre-contract name-keyed row — migrate it (password +
    // channel keys) to the canonical id before recording the membership.
    // The name==key check keeps an unrelated id-keyed membership whose id
    // happens to equal this network's name from being swallowed.
    final legacy = _wallet.networks[networkId];
    if (legacy != null && legacy.name == networkId) {
      await _wallet.rekeyNetwork(from: networkId, to: canonicalId);
    }
    await _wallet.addNetwork(
      networkId: canonicalId,
      name: result.network?.name ?? canonicalId,
      memberClass: result.identity.memberClass.name,
      displayName: result.identity.displayName,
      password: password,
    );
    AppLog.i(
      'fa_network',
      'join $canonicalId OK as ${result.identity.memberClass.name} '
          '"${result.identity.displayName}"',
    );
    return _startSession(canonicalId, result, client);
  }

  /// Silently re-joins a known membership using the password stored in
  /// the wallet (the contract's sessionToken is memory-only, E7). Throws
  /// [StateError] when the wallet has no credentials for [networkId].
  Future<NetworkSession> resume(String networkId) async {
    final entry = _wallet.networks[networkId];
    final password = entry?.password;
    if (entry == null || password == null) {
      throw StateError(
        'no stored credentials for network $networkId — join again',
      );
    }
    return join(networkId: networkId, password: password);
  }

  /// An anonymous showcase viewer for a public network — shares the base
  /// URL + http client, carries no tokens (anonymous reads only).
  ShowcaseViewer newShowcaseViewer(String networkId) => ShowcaseViewer(
    networkId: networkId,
    client: FaNetworkClient(
      baseUrl: _baseUrl,
      authBaseUrl: _authBaseUrl,
      httpClient: _http,
    ),
  );

  /// An already-known live session, or null.
  NetworkSession? operator [](String networkId) => sessions[networkId];

  /// Leaves the network: the session closes and every key + membership
  /// for it is removed from the wallet.
  Future<void> leave(String networkId) async {
    final session = sessions.remove(networkId);
    if (session != null) await session.close();
    await _wallet.removeNetwork(networkId);
    notifyListeners();
  }

  /// Closes every live session but keeps all keys (mode switch to local).
  Future<void> disconnectAll() async {
    for (final session in sessions.values) {
      await session.close();
    }
    sessions.clear();
    notifyListeners();
  }

  FaNetworkClient _newClient() => FaNetworkClient(
    baseUrl: _baseUrl,
    authBaseUrl: _authBaseUrl,
    httpClient: _http,
    jwtToken: _jwt,
  );

  /// Enrolls a pure-DAP agent into [networkId] under [name] (management
  /// route — the ai-native JWT is required; throws [StateError] when not
  /// signed in). The returned [AgentEnrollment.clientSecret] is shown
  /// exactly once; re-enrolling the same name silently rotates it.
  Future<AgentEnrollment> enrollAgent(String networkId, String name) {
    final jwt = _jwt;
    if (jwt == null || jwt.isEmpty) throw StateError('not signed in');
    return _newClient().enrollAgent(networkId, name: name);
  }

  /// Creates an additional independent credential for a pure-DAP agent in
  /// [networkId] under [name] (owner/admin JWT required). Existing credentials
  /// for the same display name remain valid; the new secret is shown once.
  Future<AgentEnrollment> createAgentCredential(String networkId, String name) {
    final jwt = _jwt;
    if (jwt == null || jwt.isEmpty) throw StateError('not signed in');
    return _newClient().createAgentCredential(networkId, name: name);
  }

  /// Creates a network (management route — requires a JWT); the caller
  /// becomes owner and is joined immediately with the one-time join
  /// credentials. When [isPublic] the network is then listed in the
  /// public directory (PATCH, owner privilege). Returns the live session.
  Future<NetworkSession> createNetwork({
    required String name,
    required String password,
    bool isPublic = false,
  }) async {
    final client = _newClient()..session = _sessionToken;
    final result = await client.createNetwork(name: name, password: password);
    final networkId = result.network.id;
    if (isPublic) {
      await client.updateNetwork(networkId, isPublic: true);
    }
    return join(
      networkId: networkId,
      password: result.joinCredentials?.password ?? password,
    );
  }

  /// Deletes the network (management route — owner JWT required; the
  /// server's 403 surfaces for non-owners), then drops the local session,
  /// wallet membership and channel keys.
  Future<void> deleteNetwork(String networkId) async {
    await _newClient().deleteNetwork(networkId);
    final session = sessions.remove(networkId);
    if (session != null) await session.close();
    await _wallet.removeNetwork(networkId);
    notifyListeners();
  }

  /// Creates a channel inside [networkId] (management route — public
  /// channels require owner/admin) and reflects it into the live session's
  /// channel list when one is running.
  Future<Channel> createChannel(
    String networkId, {
    required String name,
    bool isPublic = false,
  }) async {
    final client = _newClient()..session = _sessionToken;
    final channel = await client.createChannel(
      networkId,
      name: name,
      isPublic: isPublic,
    );
    sessions[networkId]?.addChannel(channel);
    return channel;
  }

  NetworkSession _startSession(
    String networkId,
    JoinResult result,
    FaNetworkClient client,
  ) {
    _sessionToken = result.sessionToken;
    client.session = result.sessionToken;
    final ws = FaNetworkWs(
      baseUrl: _baseUrl,
      connector: _connector,
      sessionToken: () => _sessionToken ?? '',
    );
    final session = NetworkSession(
      networkId: networkId,
      identity: result.identity,
      client: client,
      ws: ws,
      wallet: _wallet,
      freshAccountToken: ensureFreshJwt,
      refreshAccountToken: refreshAccountJwt,
    );
    sessions[networkId] = session;
    notifyListeners();
    // Fire and forget: the UI binds to the session and watches it fill in.
    session.start();
    return session;
  }
}
