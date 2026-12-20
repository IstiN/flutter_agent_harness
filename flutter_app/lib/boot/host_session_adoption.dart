// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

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
/// - Every adopted-account refresh writes the rotated pair back to the
///   host session keys (`HostSessionBridge.write`), so the host and the
///   agent never split-brain on refresh-token rotation. The sink is
///   re-attached at boot for an already-persisted adopted account (see
///   [reattachAdoptedHostSessionWriter]) — a restart alone must never
///   silently drop the host-side persistence.
/// - The refresh cycle itself works unchanged (`POST
///   {authEndpoint}/api/auth/refresh` returns the same `TokenBundle`
///   shape the OAuth sign-in persists).
///
/// Parses the adopted host session into a [WalletAccount]. Null unless
/// BOTH tokens decode as JWTs, the access token carries a drive-usable
/// `sub` and a numeric `exp` claim (fresh or expired — gh-2683) and the
/// refresh token is still unexpired. Tolerates the JSON quoting
/// shared_preferences applies on web (`"eyJ…"` stored raw).
WalletAccount? adoptedHostAccount({
  required String? access,
  required String? refresh,
  DateTime Function()? clock,
}) {
  final accessToken = _storedValue(access);
  final refreshToken = _storedValue(refresh);
  if (accessToken == null || refreshToken == null) return null;
  final claims = jwtClaims(accessToken);
  if (claims == null) return null;
  if (!_adoptableAccessClaims(claims)) return null;
  // The refresh token must decode AND still be unexpired: an expired or
  // corrupt refresh would die terminally at the first rotation (the
  // dead-end unauthenticated banner), so the pair adopts nothing.
  final refreshClaims = jwtClaims(refreshToken);
  if (refreshClaims == null || !_unexpired(refreshClaims, clock)) {
    return null;
  }
  return _accountFromClaims(claims, accessToken, refreshToken);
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

/// The `exp` claim must be a numeric epoch-seconds stamp still in the
/// future.
bool _unexpired(Map<String, Object?> claims, DateTime Function()? clock) {
  final exp = claims['exp'];
  if (exp is! num) return false;
  final expiresAt = DateTime.fromMillisecondsSinceEpoch(
    (exp * 1000).round(),
    isUtc: true,
  );
  return expiresAt.isAfter((clock ?? DateTime.now)().toUtc());
}

/// Builds the wallet account from already-validated claims: login prefers
/// the email claim, display name the name claim.
WalletAccount _accountFromClaims(
  Map<String, Object?> claims,
  String accessToken,
  String refreshToken,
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
    refreshToken: refreshToken,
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
    refresh: storage.read(adopt.refreshKey),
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
  final storedAccess = _storedValue(storage.read(adopt.accessKey));
  final storedRefresh = _storedValue(storage.read(adopt.refreshKey));
  if (storedAccess == current.accessToken &&
      storedRefresh == current.refreshToken) {
    return null;
  }
  return adoptedHostAccount(
    access: storedAccess,
    refresh: storedRefresh,
    clock: clock,
  );
}

/// gh-2683 rework: re-attaches the rotation write-back sink for an adopted
/// account that a PREVIOUS run persisted to the wallet. Adoption runs only
/// when the manager has no identity, so every restart after the first
/// successful adoption hits the "existing account wins" gate and skips
/// `adoptAccount` — without this, `_adoptedSessionWriter` stays unset and
/// the first post-restart refresh rotates the wallet only, leaving the
/// host's persisted pair stale (the exact split-brain the write-back
/// exists to prevent).
///
/// The sink is re-attached ONLY when the stored bridge pair IS the
/// persisted account (both tokens match exactly, JSON-quoted forms
/// tolerated) — a mismatched pair means the bridge holds a stale or
/// foreign session, and overwriting it from the wallet would clobber a
/// session the host still owns. No-op for stock products, non-host-only
/// channels, a missing `sessionAdopt` section, or no persisted account.
///
/// Call BEFORE the boot wallet restore: `restoreAccount()` may rotate a
/// persisted expired pair, and that rotation must already write back.
void reattachAdoptedHostSessionWriter({
  required FaProductConfig productConfig,
  required NetworkSessionManager sessions,
  required void Function(String access, String refresh) onRotated,
  HostSessionBridge? bridge,
}) {
  if (productConfig.isStock) return;
  if (!productConfig.hostOnlyChannels) return;
  if (!productConfig.featureFlags.contains('faNetwork')) return;
  final adopt = productConfig.hostConnection?.sessionAdopt;
  if (adopt == null) return;
  final account = sessions.wallet.account;
  if (account == null) return;
  final storage = bridge ?? platformHostSessionBridge;
  final storedAccess = _storedValue(storage.read(adopt.accessKey));
  final storedRefresh = _storedValue(storage.read(adopt.refreshKey));
  if (storedAccess == account.accessToken &&
      storedRefresh == account.refreshToken) {
    sessions.attachAdoptedSessionWriter(onRotated);
  }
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
  return _storedValue(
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

/// Decodes a stored value: shared_preferences on web persists each key
/// as `jsonEncode(value)`, so a string token arrives quoted. Accepts the
/// quoted form and the raw form; null/empty/garbage → null.
String? _storedValue(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('"')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is String) {
        final value = decoded.trim();
        return value.isEmpty ? null : value;
      }
    } on FormatException {
      // Fall through: a token cannot start with a quote legitimately.
    }
  }
  return trimmed;
}
