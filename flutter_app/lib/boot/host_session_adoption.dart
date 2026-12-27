// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart'
    show jwtClaims;

import 'host_session_bridge.dart';
import '../network/key_wallet.dart';
import '../network/network_session_manager.dart';

/// The gh-2657 host-session adoption: a host-only product (`channels:
/// "host-only"`, `faNetwork` enabled) has no reachable in-app sign-in —
/// every entry to the network sign-in dialog is gated behind
/// `networksVisible`, which is false on host-only channels. The host app
/// (e.g. the AIN Flutter client served beside the agent shell) owns
/// authentication, so when its profile declares
/// `hostConnection.sessionAdopt`, boot adopts the host app's persisted
/// session as the network account instead of waiting for a sign-in that
/// can never happen.
///
/// Contract:
/// - Adoption runs ONLY when the profile declares the section; absent →
///   stock behavior, byte-identical (no bridge read, no wallet write).
/// - The wallet is seeded only when the manager has no identity at all
///   (no account, no JWT) — an existing sign-in always wins.
/// - The access token must decode with a drive-usable `sub` and a numeric
///   `exp` (gh-2683: the `exp` may be PAST — the adopted account carries
///   its past `accessExpiresAt` and the ordinary refresh cycle owns it
///   from there). The refresh token must decode AND be unexpired —
///   garbage or expired pairs adopt nothing.
/// - gh-2719 (single-refresher contract): the harness NEVER touches the
///   refresh token — it is not validated, not stored, not rotated. The
///   host app is the only refresh-token owner; the harness pulls a fresh
///   access token from the host bridge
///   (`HostSessionBridge.freshAccessToken`) whenever its copy expires or
///   is rejected, and issues zero `POST /api/auth/refresh` calls for an
///   adopted account. `HostSessionBridge` stays read-only in the storage
///   sense (the gh-2683 write-back is removed).
///
/// Parses the adopted host session into a [WalletAccount]. Null unless
/// the access token decodes as a JWT carrying a drive-usable `sub` and a
/// numeric `exp` claim (fresh or expired — gh-2683). The refresh token is
/// the host's credential and is neither validated nor stored (gh-2719).
/// Tolerates the JSON quoting shared_preferences applies on web
/// (`"eyJ…"` stored raw).
WalletAccount? adoptedHostAccount({
  required String? access,
  DateTime Function()? clock,
}) {
  final accessToken = storedHostValue(access);
  if (accessToken == null) return null;
  final claims = jwtClaims(accessToken);
  if (claims == null) return null;
  if (!_adoptableAccessClaims(claims)) return null;
  return _accountFromClaims(claims, accessToken);
}

/// The access token's claims must carry a drive-usable `sub` and a
/// numeric `exp` — freshness is NOT required here (gh-2683): the past
/// expiry seeds the wallet and `restoreAccount()` takes the ordinary
/// refresh path immediately. Small single-purpose helpers - a CC-17
/// monolith fails the app CRAP ratchet even at 100% coverage
/// (CRAP = CC there).
bool _adoptableAccessClaims(Map<String, Object?> claims) =>
    _driveUsableSubject(claims) && _hasNumericExp(claims);

/// The `exp` claim must be a numeric epoch-seconds stamp (past or
/// future) — its value seeds the adopted account's `accessExpiresAt`.
bool _hasNumericExp(Map<String, Object?> claims) => claims['exp'] is num;

/// The `sub` claim must be a non-empty opaque string with no control
/// characters (gh-2657 R1: email-shaped subs are valid — Auth0/Firebase/
/// AIN sign `sub = <email>`, and the platform drive API keys tenancy on the
/// raw subject).
bool _driveUsableSubject(Map<String, Object?> claims) {
  final subject = claims['sub'];
  return subject is String &&
      subject.isNotEmpty &&
      !RegExp(r'[\x00-\x1f\x7f]').hasMatch(subject);
}

/// Builds the wallet account from already-validated claims: login prefers
/// the email claim, display name the name claim.
WalletAccount _accountFromClaims(
  Map<String, Object?> claims,
  String accessToken,
) {
  final login = switch (claims['email']) {
    final String email when email.isNotEmpty => email,
    _ => claims['sub'] as String,
  };
  final displayName = switch (claims['name']) {
    final String name when name.isNotEmpty => name,
    _ => '',
  };
  return WalletAccount(
    provider: 'host',
    login: login,
    displayName: displayName,
    accessToken: accessToken,
    // gh-2719: the host owns the refresh token — the harness stores none.
    refreshToken: '',
    source: WalletAccountSource.adopted,
    accessExpiresAt: _expiresAtOf(claims),
  );
}

/// The already-validated numeric `exp` claim as a UTC timestamp.
DateTime _expiresAtOf(Map<String, Object?> claims) =>
    DateTime.fromMillisecondsSinceEpoch(
      ((claims['exp'] as num) * 1000).round(),
      isUtc: true,
    );

/// The boot adoption gate: returns the host session to adopt, or null
/// when ANY gate is closed — a stock product, non-host-only channels, no
/// `faNetwork` flag, no declared `sessionAdopt` section, a manager that
/// already has an identity, or no usable stored session. Null means
/// "carry on stock" — never an error.
Future<WalletAccount?> maybeAdoptHostNetworkSession({
  required FaProductConfig productConfig,
  required NetworkSessionManager sessions,
  HostSessionBridge? bridge,
  DateTime Function()? clock,
}) async {
  if (productConfig.isStock) return null;
  if (!productConfig.hostOnlyChannels) return null;
  if (!productConfig.featureFlags.contains('faNetwork')) return null;
  final adopt = productConfig.hostConnection?.sessionAdopt;
  if (adopt == null) return null;
  // An existing identity always wins — adoption only fills the void.
  if (sessions.hasAccount) return null;
  final storage = bridge ?? platformHostSessionBridge;
  final account = adoptedHostAccount(
    access: storage.read(adopt.accessKey),
    clock: clock,
  );
  if (account == null) return null;
  return account;
}

/// Self-heal for the dead end gh-2657/gh-2683 left behind: the wallet holds
/// a pair the auth server has TERMINALLY rejected (the pre-write-back
/// split-brain consumed it) while the host app has since signed in again
/// and persisted a DIFFERENT, live pair. Adoption alone never helps — "an
/// existing identity always wins" — so the agent replayed the consumed
/// token on every boot, kept every cloud surface dark (drive sync, and with
/// it cross-device sessions) and had no reachable in-app sign-in to escape
/// on host-only channels.
///
/// Returns the host pair to adopt, or null when nothing should change:
/// stock product, non-host-only channels, no `faNetwork`, no declared
/// `sessionAdopt`, no wallet account, an account whose rejection was NOT
/// terminal (an offline blip must keep the account), a host pair identical
/// to the wallet pair (the host is dead too — a real sign-in there is
/// needed), or an unusable host pair.
Future<WalletAccount?> maybeRepairHostNetworkSession({
  required FaProductConfig productConfig,
  required NetworkSessionManager sessions,
  HostSessionBridge? bridge,
  DateTime Function()? clock,
}) async {
  if (productConfig.isStock) return null;
  if (!productConfig.hostOnlyChannels) return null;
  if (!productConfig.featureFlags.contains('faNetwork')) return null;
  final adopt = productConfig.hostConnection?.sessionAdopt;
  if (adopt == null) return null;
  final current = sessions.wallet.account;
  if (current == null) return null;
  if (!sessions.sessionTerminallyRejected) return null;
  final storage = bridge ?? platformHostSessionBridge;
  final storedAccess = storedHostValue(storage.read(adopt.accessKey));
  final storedRefresh = storedHostValue(storage.read(adopt.refreshKey));
  if (storedAccess == current.accessToken &&
      storedRefresh == current.refreshToken) {
    return null;
  }
  return adoptedHostAccount(access: storedAccess, clock: clock);
}

/// The adopted access token exposed to product-bundled JSR apps through
/// the permission-gated `jsr.fa.keys` bridge. The profile names the storage
/// key, never the credential; stock products have no value to expose.
String? adoptedHostAccessSecret({
  required FaProductConfig productConfig,
  HostSessionBridge? bridge,
}) {
  final adopt = productConfig.hostConnection?.sessionAdopt;
  if (adopt == null) return null;
  return storedHostValue(
    (bridge ?? platformHostSessionBridge).read(adopt.accessKey),
  );
}

/// Adds the adopted host session to requests inside its configured API
/// prefix. A JSR app only opts in with `keys: true`; the token stays in
/// Dart instead of crossing into app JavaScript. Existing Authorization
/// headers, other origins, other path prefixes, and stock profiles are
/// left untouched.
Map<String, String> withAdoptedHostSessionAuth({
  required FaProductConfig productConfig,
  required Uri requestUrl,
  required Map<String, String> headers,
  required bool allowed,
  HostSessionBridge? bridge,
}) {
  if (!allowed ||
      headers.keys.any((key) => key.toLowerCase() == 'authorization')) {
    return headers;
  }
  final base = productConfig.hostConnection?.baseUrl;
  if (base == null || requestUrl.origin != base.origin) return headers;
  final basePath = base.path.replaceFirst(RegExp(r'/+$'), '');
  if (basePath.isNotEmpty &&
      basePath != '/' &&
      requestUrl.path != basePath &&
      !requestUrl.path.startsWith('$basePath/')) {
    return headers;
  }
  final token = adoptedHostAccessSecret(
    productConfig: productConfig,
    bridge: bridge,
  );
  if (token == null) return headers;
  return {...headers, 'Authorization': 'Bearer $token'};
}

