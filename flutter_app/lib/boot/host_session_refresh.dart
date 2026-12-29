// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// The host-session refresh the web bridge performs when the host's access
/// token expired (gh-2719 follow-up, AIN incident 2026-12-29).
///
/// gh-2719 made the host app the single refresh-token owner and the
/// harness a pure reader (`HostSessionBridge.freshAccessToken`). On the
/// web the "host app" is the product cabinet page (`/app/`), which is NOT
/// loaded while the agent shell (`/agent/`) is open — so nobody rotated
/// the single-use refresh pair and the 24h access token expired into a
/// dead end (401 on every call, no sign-in dialog on host-only channels).
///
/// This refresher runs the host's own refresh on its behalf, with the
/// same recovery rules the host's AuthService uses:
/// - it reads the host's pair from the host's storage keys on EVERY
///   attempt — no copy is kept in the harness wallet (the gh-2683 failure
///   was a stale wallet copy that got replayed);
/// - it writes the rotated pair back under the same keys (shared_preferences
///   on web persists `jsonEncode(value)`, a quoted string); the old refresh
///   token is single-use, so not writing the new one back would kill the
///   host session;
/// - a failed attempt is followed by ONE re-read + retry: another tab (the
///   real cabinet, or a second shell) may have rotated the pair in between.
/// Every failure is a null answer (blocked storage, no refresh token,
/// network error) — a miss, never a throw; the caller surfaces
/// `sessionExpired` and the host sign-in gate.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'host_session_bridge.dart';

/// One host-session refresh cycle over a storage read/write pair.
final class HostSessionRefresher {
  HostSessionRefresher({
    required this.accessKey,
    required this.refreshKey,
    required this.authBaseUrl,
    required this.read,
    required this.write,
    http.Client? client,
    DateTime Function()? clock,
  }) : _client = client ?? http.Client(),
       _clock = clock ?? DateTime.now;

  /// The host's stored access-token key (`sessionAdopt.accessKey`).
  final String accessKey;

  /// The host's stored refresh-token key (`sessionAdopt.refreshKey`).
  final String refreshKey;

  /// The auth deployment that issued the pair (`authEndpoint`); the refresh
  /// is `POST {authBaseUrl}/api/auth/refresh`.
  final Uri authBaseUrl;

  /// Reads one raw stored value (null when absent/blocked).
  final String? Function(String key) read;

  /// Writes one value back in the host's own storage format.
  final void Function(String key, String value) write;

  final http.Client _client;
  final DateTime Function() _clock;

  /// A usable access token: the stored one when it is still fresh,
  /// otherwise one obtained by refreshing the stored refresh token (with
  /// one re-read retry after a failed attempt). Null = the host has no
  /// usable session right now.
  Future<HostAccessToken?> freshAccessToken() async {
    final stored = parseHostAccessToken(read(accessKey), now: _clock());
    if (stored != null) return stored;
    final first = storedHostValue(read(refreshKey));
    if (first == null) return null;
    final refreshed = await refreshWith(first);
    if (refreshed != null) return refreshed;
    return _retryWithRotated(first);
  }

  /// One refresh POST for [refreshToken]: on 200 the rotated pair is
  /// written back (access first, then the refresh the server issued) and
  /// the usable [HostAccessToken] returned. Null on any failure.
  Future<HostAccessToken?> refreshWith(String refreshToken) async {
    final response = await _postRefresh(refreshToken);
    if (response == null || response.statusCode != 200) return null;
    final pair = _parsePair(response.body);
    if (pair == null) return null;
    write(accessKey, pair.access);
    write(refreshKey, pair.refresh);
    return HostAccessToken(
      access: pair.access,
      expiresAt: parseHostAccessToken(pair.access, now: _clock())?.expiresAt,
    );
  }

  /// After a failed attempt: the stored refresh token changed (another
  /// tab rotated it) → retry once with the fresh one. Same token → null.
  Future<HostAccessToken?> _retryWithRotated(String attempted) async {
    final current = storedHostValue(read(refreshKey));
    if (current == null || current == attempted) return null;
    return refreshWith(current);
  }

  Future<http.Response?> _postRefresh(String refreshToken) async {
    try {
      return await _client
          .post(
            refreshUri,
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'refreshToken': refreshToken}),
          )
          .timeout(const Duration(seconds: 15));
    } on Object {
      return null;
    }
  }

  /// `{authBaseUrl}/api/auth/refresh` — an absolute path, so a profile that
  /// declares a path on `authEndpoint` still reaches the auth service root.
  Uri get refreshUri => authBaseUrl.resolve('/api/auth/refresh');

  _TokenPair? _parsePair(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final access = decoded['accessToken'] ?? decoded['access_token'];
    final refresh = decoded['refreshToken'] ?? decoded['refresh_token'];
    if (access is! String || access.isEmpty) return null;
    if (refresh is! String || refresh.isEmpty) return null;
    return _TokenPair(access: access, refresh: refresh);
  }
}

/// The rotated access/refresh pair answered by the refresh endpoint.
final class _TokenPair {
  const _TokenPair({required this.access, required this.refresh});

  final String access;
  final String refresh;
}
