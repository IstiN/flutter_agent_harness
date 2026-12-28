// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The same-origin storage the host page publishes the scoped session key
/// to (issue #2391). Web reads browser `localStorage`; every other host has
/// no bridge (the product shell is a web surface) and resolves to no
/// session. Tests inject a fake through [HostConnectionResolver].
///
/// The conditional export below provides `platformHostSessionBridge`.
library;

import 'dart:convert';

import 'package:flutter_agent_harness/src/network/network_account.dart'
    show jwtClaims;

export 'host_session_bridge_stub.dart'
    if (dart.library.html) 'host_session_bridge_web.dart';

/// The gh-2719 A1 credential-acquisition answer: an access token the HOST
/// currently holds, plus its expiry when the host can declare one. The
/// harness never refreshes an adopted credential — this is the only way a
/// fresh access token reaches it (`freshAccessToken`), so the host app
/// stays the single owner and rotator of the refresh token.
final class HostAccessToken {
  /// Creates an answer carrying [access] and, when known, [expiresAt].
  const HostAccessToken({required this.access, this.expiresAt});

  /// The bearer access token (the ai-native JWT).
  final String access;

  /// When [access] expires (UTC); null = the host did not declare an
  /// expiry, and the manager treats the answer as immediately stale (the
  /// next freshness check asks the bridge again — the host's own
  /// single-flight makes that cheap).
  final DateTime? expiresAt;
}

/// One same-origin storage access: the raw value stored under [key], or
/// null when the storage is unavailable, the key is absent, or the value
/// is empty (E7/E12 — a missing bridge is "no session", never an error).
///
/// gh-2719: the bridge is READ-ONLY in the storage sense. The harness never
/// writes host keys — the host is the single owner and rotator of the
/// refresh token (the gh-2683 `write` member is gone with the write-back).
abstract interface class HostSessionBridge {
  /// Reads [key]; never throws, never logs the value.
  String? read(String key);

  /// gh-2719 A1: asks the host for a usable access token for the adopted
  /// session stored under [accessKey]. The host decides whether to refresh,
  /// share an in-flight refresh, or re-authenticate — the harness only
  /// pulls. Null = the host currently has no usable session (sign-out,
  /// blocked storage, expired token): a transient miss that surfaces as
  /// `sessionExpired` + `AuthFailureReason.bridgeMissing`, never a
  /// rotation and never a storage mutation. Must not throw for expected
  /// misses; implementations should let real errors propagate (the caller
  /// maps them to `bridgeDenied`).
  ///
  Future<HostAccessToken?> freshAccessToken(String accessKey);
}

/// Decodes a stored value: shared_preferences on web persists each key
/// as `jsonEncode(value)`, so a string token arrives quoted. Accepts the
/// quoted form and the raw form; null/empty/garbage → null.
String? storedHostValue(String? raw) {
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

/// Parses the stored access-token value under a `sessionAdopt.accessKey`
/// into a [HostAccessToken]: the value must decode as a JWT with a numeric
/// `exp`, and the token must still be unexpired — an expired stored token
/// means the host has not (yet) rotated, and the harness must not adopt a
/// credential it would immediately have to reject. Null = no usable answer.
HostAccessToken? parseHostAccessToken(String? raw, {DateTime? now}) {
  final access = storedHostValue(raw);
  if (access == null) return null;
  final claims = jwtClaims(access);
  final exp = claims?['exp'];
  if (exp is! num) return null;
  final expiresAt = DateTime.fromMillisecondsSinceEpoch(
    (exp * 1000).round(),
    isUtc: true,
  );
  if (!expiresAt.isAfter((now ?? DateTime.now()).toUtc())) return null;
  return HostAccessToken(access: access, expiresAt: expiresAt);
}
